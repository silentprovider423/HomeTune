import AVFoundation
import os

/// Wiedergabe-Motor: AVAudioEngine mit Signalkette (Tempo, Stimmung, Equalizer – live umschaltbar), lückenlosem Übergang zum
/// vorgeladenen Folgetitel, geplanten Übergängen (Überblenden, AutoMix) und eigenem Puffer-Zubringer
/// (wie Apples „AssetSlidingQueue“).
///
/// Jeder Titel bekommt eine Marke (`token`). Der Zubringer hält immer ~10 s dekodierte Musik im Spieler eingeplant;
/// endet die Datei, geht es ohne Pause mit dem vorgeladenen Folgetitel weiter. Wird eine Datei noch geladen,
/// startet die Wiedergabe erst, wenn einige Sekunden da sind; fehlen unterwegs Daten, hält der Spieler sauber an
/// („Puffern“), statt zu stottern, und läuft weiter, sobald wieder genug da ist. Rückmeldungen kommen auf dem Hauptthread.
final class PlaybackEngine: @unchecked Sendable {
    /// Ein Titel für die Wiedergabe
    struct Item: Sendable {
        let source: TrackSource
        let token: Int
        /// Eigener Anfang (Sekunden)
        var start = 0.0
        /// Eigenes Ende
        var end: Double?
        /// Lautstärke (Faktor; 1 = Samples unverändert)
        var gain: Float = 1
    }

    /// Fertig gerechneter Übergang von einem Titel in den nächsten
    struct Transition: @unchecked Sendable {
        let from: Int
        let to: Int
        let plan: HTMixPlan
        /// Beide Titel gemischt, im Format der Engine
        let buffer: AVAudioPCMBuffer
        /// Frame des nächsten Titels, mit dem es danach weitergeht
        let nextFrame: Int64
    }

    let engine = AVAudioEngine()
    private let player = AVAudioPlayerNode()
    let chain = PitchChain()
    /// Format der Signalkette (für Übergänge)
    let format: AVAudioFormat

    /// Neuer Titel hat hörbar begonnen (am lückenlosen Übergang).
    var onTrackStarted: (@MainActor (Int) -> Void)?
    /// Letzter eingeplanter Titel ist zu Ende, kein Folgetitel da.
    var onQueueEnded: (@MainActor (Int) -> Void)?
    /// Datei ließ sich nicht öffnen bzw. nicht fertig laden.
    var onError: (@MainActor (Int, Error) -> Void)?
    /// Wartet auf Daten (true) bzw. spielt wieder (false) – für die Ladeanzeige.
    var onBuffering: (@MainActor (Int, Bool) -> Void)?

    // Puffer-Einstellungen
    /// So viel Musik ist immer dekodiert im Spieler eingeplant
    var aheadSeconds = 10.0
    /// Datei wird noch geladen: erst starten, wenn so viel dekodiert bereitliegt
    var startSeconds = 4.0
    /// Nach einem Aussetzer erst weiter, wenn wieder so viel da ist
    var resumeSeconds = 6.0
    /// Vollständige Datei: sofort starten, sobald so viel eingeplant ist
    private let quickStartSeconds = 0.5
    /// Fehlen Daten und ist weniger als das eingeplant: anhalten statt leerlaufen
    private let lowWaterSeconds = 0.6
    /// Neue Lautstärke gleitet höchstens so schnell (dB je Sekunde)
    private let glide = 2.0
    /// Einstiege liegen auf diesem Raster (s): dort beginnt die Umrechnung der Abtastrate immer gleich
    static let grid = 0.02

    private let q = DispatchQueue(label: "hometune.audio.feeder", qos: .userInitiated)
    private let chunkFrames: AVAudioFrameCount = 16384
    /// Höchstens so viele Stücke je Durchgang dekodieren (Steuerbefehle bleiben flott, Start kommt früh)
    private let chunksPerPass = 4

    /// Ein Titel im Zubringer: Datei (evtl. noch ladend), Decoder sobald lesbar.
    private struct Slot {
        var item: Item
        let startAt: Double
        var decoder: TrackDecoder?
        /// So viele dekodierte Frames werden verworfen (Einstieg mitten im Titel nach einem Übergang)
        var skip: Int64 = 0
        /// Nächster Frame des Titels
        var frame: Int64 = 0
        /// Hier ist Schluss (eigenes Ende)
        var stop: Int64?
        var gain: Float
        /// Der nächste Puffer beginnt einen neuen Abschnitt der Zeitrechnung
        var opens = true
    }

    // Zustand des Zubringers – nur auf `q`
    private var generation = 0
    private var current: Slot?
    private var pending: Slot?
    /// Zuletzt gesetzter Folgetitel und Übergang; gelten, bis dieser Titel läuft (auch nach dem Springen)
    private var upcoming: Item?
    private var transition: Transition?
    private var fifo: [(token: Int, frames: Int64)] = []
    /// Eingeplant, aber noch nicht gespielt
    private var aheadFrames: Int64 = 0
    private var scheduledFrames: Int64 = 0
    private var active: [Int: Item] = [:]
    /// Wiedergabe gewünscht (Play gedrückt)
    private var wantPlay = false
    /// Wartet auf genug Daten (Start bzw. nach Aussetzer)
    private var buffering = false
    /// Schwelle für das Weiterspielen aus dem Puffern
    private var bufferTarget = 0.0
    private var passScheduled = false
    private var retryScheduled = false

    private let node: AudioSink
    private let sinkLock: OSAllocatedUnfairLock<AudioSink>
    private var sink: AudioSink {
        get { sinkLock.withLock { $0 } }
        set { sinkLock.withLock { $0 = newValue } }
    }
    private var rate: Double { sink.format.sampleRate }

    // Für die Positionsabfrage vom Hauptthread
    /// Abschnitt der eingeplanten Musik: ab `base` (Frames des Spielers) gilt diese Zeitrechnung
    private struct Span: @unchecked Sendable {
        let token: Int
        let base: Int64
        /// Titelzeit bei `base` bzw. Zeit im Übergang
        let offset: Double
        let duration: Double
        var plan: HTMixPlan?
        var next = false

        func time(_ sample: Int64, rate: Double) -> Double {
            let t = offset + Double(max(0, sample - base)) / rate
            guard let plan else { return t }
            return next ? plan.next(at: t) : plan.current(at: t)
        }
    }
    private struct Position { var token = -1; var offset = 0.0; var duration = 0.0; var rate = 48000.0; var spans: [Span] = [] }
    private let pos = OSAllocatedUnfairLock(initialState: Position())
    private let playing = OSAllocatedUnfairLock(initialState: false)

    /// Messwerte (Tests, Diagnose)
    struct Stats: Sendable {
        /// Aussetzer nach dem Start (Spieler musste auf Daten warten)
        var rebuffers = 0
        /// Zeit vom Laden bis zum ersten Ton des aktuellen Titels
        var startDelay: Double?
        var loadedAt: Date?
    }
    private let statsLock = OSAllocatedUnfairLock(initialState: Stats())
    var stats: Stats { statsLock.withLock { $0 } }

    /// `sink`: andere Ausgabe (Tests)
    init(sink other: AudioSink? = nil) {
        #if os(macOS)
        // Mac: keine Audio-Sitzung – Abtastrate des aktuellen Ausgabegeräts
        let rate = other?.format.sampleRate ?? engine.outputNode.outputFormat(forBus: 0).sampleRate
        #else
        let rate = other?.format.sampleRate ?? AVAudioSession.sharedInstance().sampleRate
        #endif
        format = AVAudioFormat(standardFormatWithSampleRate: rate > 0 ? rate : 48000, channels: 2)!
        node = other ?? NodeSink(engine: engine, player: player, format: format)
        sinkLock = OSAllocatedUnfairLock(initialState: node)
        guard other == nil else { return }
        chain.attach(to: engine, player: player, format: format)
        #if os(macOS)
        // Unit-Tests auf dem Mac spielen echt ab – dabei nichts aus den Lautsprechern
        if AppPaths.isTesting { engine.mainMixerNode.outputVolume = 0 }
        #endif
        engine.prepare()
        NotificationCenter.default.addObserver(forName: .AVAudioEngineConfigurationChange, object: engine, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.handleConfigurationChange() }
        }
    }

    var isPlaying: Bool { playing.withLock { $0 } }
    var currentToken: Int { pos.withLock { $0.token } }
    /// Stimmung – Umschalten wirkt sofort, auch mitten im Titel
    var tuning: Tuning {
        get { chain.tuning }
        set { chain.apply(newValue) }
    }
    /// Stimmung wie ein Tonband statt mit Zeitdehnung
    var naturalTuning: Bool {
        get { chain.natural }
        set { chain.apply(natural: newValue) }
    }
    /// Tonhöhe der Zeitdehnung in Cent (0 = sie ruht)
    var pitchCents: Double { chain.shifter.original ? 0 : Double(chain.shifter.semitones) * 100 }
    /// Tempo (1 = wie aufgenommen)
    var tempoRate: Double { chain.rate }

    /// Lautstärke der App 0…1
    var volume: Float = 1 {
        didSet {
            #if os(macOS)
            let v = volume
            if !AppPaths.isTesting { engine.mainMixerNode.outputVolume = v }
            q.async { [self] in directVolume = v; (sink as? DirectSink)?.output.volume = v; reportOutput() }
            #else
            engine.mainMixerNode.outputVolume = volume
            #endif
        }
    }

    /// Aktuelle Position im laufenden Titel (Sekunden). Läuft der Spieler, zählt seine Zeit; direkt nach dem
    /// (Wieder-)Start hat er noch keine – dann die zuletzt bekannte Position statt des Titelanfangs.
    var currentTime: Double {
        let p = pos.withLock { $0 }
        guard p.token >= 0 else { return 0 }
        guard isPlaying, let sample = sink.sampleTime, let span = p.spans.last(where: { $0.token == p.token && $0.base <= max(0, sample) })
                ?? p.spans.first(where: { $0.token == p.token }) else {
            return pausedTime ?? p.offset
        }
        let t = span.time(sample, rate: p.rate)
        return span.duration > 0 ? min(t, span.duration) : t
    }
    private let pausedLock = OSAllocatedUnfairLock<Double?>(initialState: nil)
    private var pausedTime: Double? {
        get { pausedLock.withLock { $0 } }
        set { pausedLock.withLock { $0 = newValue } }
    }

    // MARK: Steuerung (vom Hauptthread)

    /// Fertige Datei laden (alles Eingeplante wird verworfen) und ab `seconds` spielen.
    func load(url: URL, token: Int, at seconds: Double = 0, autoplay: Bool) {
        load(source: .file(url), token: token, at: seconds, autoplay: autoplay)
    }

    func load(source: TrackSource, token: Int, at seconds: Double = 0, autoplay: Bool, durationHint: Double = 0) {
        load(Item(source: source, token: token), at: seconds, autoplay: autoplay, durationHint: durationHint)
    }

    /// Titel laden – die Datei darf noch im Laden sein (Start, sobald genug da ist). `seconds` 0 = ab seinem Anfang.
    func load(_ item: Item, at seconds: Double = 0, autoplay: Bool, durationHint: Double = 0) {
        let seconds = seconds > 0 ? seconds : item.start
        pausedTime = seconds
        statsLock.withLock { $0 = Stats(loadedAt: Date()) }
        q.async { [self] in
            reset()
            upcoming = nil
            transition = nil
            begin(item, at: seconds, duration: durationHint, play: autoplay)
        }
    }

    /// Folgetitel für den lückenlosen Übergang (nil = keiner). Ersetzt einen bisherigen Folgetitel.
    func setNext(url: URL?, token: Int) {
        setNext(source: url.map(TrackSource.file), token: token)
    }

    func setNext(source: TrackSource?, token: Int) { setNext(source.map { Item(source: $0, token: token) }) }

    func setNext(_ item: Item?) {
        q.async { [self] in
            upcoming = item
            if transition?.to != item?.token { transition = nil }
            let token = pos.withLock { $0.token }
            // Der bisherige Folgetitel ist schon eingeplant: ab hier neu füllen
            if token >= 0, current.map({ $0.item.token != token }) ?? false || fifo.contains(where: { $0.token != token }) {
                refill()
            } else {
                pending = item.map(slot)
                pass()
            }
        }
    }

    /// Übergang zum Folgetitel nachreichen (nil = lückenlos). `done(false)`: kam zu spät oder passt nicht mehr.
    func setTransition(_ t: Transition?, done: (@MainActor (Bool) -> Void)? = nil) {
        q.async { [self] in
            guard let t else {
                let token = pos.withLock { $0.token }
                let mixed = transition != nil && fifo.contains { $0.token != token }
                transition = nil
                if mixed { refill() }
                return
            }
            let start = frames(t.plan.leaves)
            let ok = current?.item.token == t.from && pending?.item.token == t.to && sink === node
                && (current?.frame ?? .max) <= start && t.buffer.format == format
            if ok { transition = t }
            if let done { DispatchQueue.main.async { MainActor.assumeIsolated { done(ok) } } }
        }
    }

    /// Lautstärke eines geladenen Titels ändern: `glide` = unauffällig angleichen, sonst sofort (neu einplanen).
    func setGain(_ gain: Float, token: Int, glide: Bool) {
        q.async { [self] in
            if upcoming?.token == token { upcoming?.gain = gain }
            if pending?.item.token == token { pending?.item.gain = gain; pending?.gain = gain }
            guard let old = active[token], old.gain != gain else { return }
            active[token]?.gain = gain
            if current?.item.token == token { current?.item.gain = gain }
            if !glide { refill() }
        }
    }

    /// Anfang, Ende und Lautstärke des laufenden Titels neu setzen
    func update(token: Int, start: Double, end: Double?, gain: Float) {
        q.async { [self] in
            guard var item = active[token], pos.withLock({ $0.token }) == token else { return }
            item.start = start; item.end = end; item.gain = gain
            active[token] = item
            transition = nil
            refill()
        }
    }

    func play() {
        q.async { [self] in
            wantPlay = true
            guard current != nil || !fifo.isEmpty else { return }
            if isPlaying { return }
            // Genug eingeplant → sofort, sonst erst puffern
            let complete = current?.item.source.isComplete ?? true
            let need = complete ? quickStartSeconds : startSeconds
            if aheadFrames >= frames(need) || (current?.decoder != nil && complete && !fifo.isEmpty) || current == nil {
                startPlayer()
            } else {
                beginBuffering(token: pos.withLock { $0.token }, target: need)
            }
            pass()
        }
    }

    func pause() {
        pausedTime = currentTime
        // Sofort als angehalten melden: ein direkt folgendes seek() (Stoppen, Schlaf-Timer) darf nicht wieder anlaufen
        playing.withLock { $0 = false }
        q.async { [self] in
            wantPlay = false
            if buffering { endBuffering(token: pos.withLock { $0.token }) }
            sink.pause()
            playing.withLock { $0 = false }
            #if os(macOS)
            releaseDeviceLater()
            #endif
        }
    }

    func seek(to seconds: Double) {
        let p = pos.withLock { $0 }
        guard p.token >= 0 else { return }
        let wasPlaying = isPlaying
        pausedTime = seconds
        q.async { [self] in
            guard let item = active[p.token] else { return }
            restart(item, at: seconds, play: wasPlaying || wantPlay)
        }
    }

    func stop() {
        pausedTime = nil
        q.async { [self] in
            if buffering { endBuffering(token: pos.withLock { $0.token }) }
            reset()
            upcoming = nil
            transition = nil
            wantPlay = false
            pos.withLock { $0 = Position() }
            #if os(macOS)
            closeDirect()
            #endif
        }
    }

    // MARK: Zubringer (auf q)

    private func frames(_ seconds: Double) -> Int64 { Int64((seconds * rate).rounded()) }

    private func slot(_ item: Item) -> Slot { slot(item, at: item.start) }

    private func slot(_ item: Item, at seconds: Double) -> Slot {
        let at = (max(0, seconds) / Self.grid).rounded() * Self.grid
        var s = Slot(item: item, startAt: at, gain: item.gain)
        // Hinter das eigene Ende gesprungen: dann gilt es nicht
        if let end = item.end, end > at + 0.05 { s.stop = frames(end) }
        s.frame = frames(at)
        return s
    }

    private func begin(_ item: Item, at seconds: Double, duration: Double, play: Bool) {
        current = slot(item, at: seconds)
        active[item.token] = item
        pos.withLock { $0 = Position(token: item.token, offset: seconds, duration: duration, rate: rate) }
        wantPlay = play
        if play { beginBuffering(token: item.token, target: item.source.isComplete ? quickStartSeconds : startSeconds) }
        pass()
    }

    /// Ab einer anderen Stelle desselben Titels; Folgetitel und Übergang bleiben
    private func restart(_ item: Item, at seconds: Double, play: Bool) {
        let duration = pos.withLock { $0.duration }
        reset()
        if let upcoming, upcoming.token != item.token { pending = slot(upcoming) }
        begin(item, at: seconds, duration: duration, play: play)
    }

    /// Eingeplantes verwerfen und an der jetzigen Stelle neu füllen
    private func refill() {
        let token = pos.withLock { $0.token }
        guard let item = active[token] else { return }
        let t = currentTime
        pausedTime = t
        restart(item, at: t, play: wantPlay)
    }

    private func reset() {
        generation += 1
        sink.reset()
        playing.withLock { $0 = false }
        current = nil
        pending = nil
        fifo.removeAll()
        aheadFrames = 0
        scheduledFrames = 0
        active.removeAll()
        buffering = false
    }

    private func startPlayer() {
        guard sink.start() else { return }
        playing.withLock { $0 = true }
        // `pausedTime` bleibt stehen, bis der Spieler eine gültige Zeit meldet (sonst springt die Anzeige kurz zurück)
        statsLock.withLock { s in
            if s.startDelay == nil, let l = s.loadedAt { s.startDelay = Date().timeIntervalSince(l) }
        }
    }

    private func beginBuffering(token: Int, target: Double) {
        bufferTarget = target
        guard !buffering else { return }
        buffering = true
        notify { $0.onBuffering?(token, true) }
    }

    private func endBuffering(token: Int) {
        guard buffering else { return }
        buffering = false
        notify { $0.onBuffering?(token, false) }
    }

    /// Nächsten Durchgang einplanen (statt alles auf einmal zu dekodieren)
    private func pass() {
        guard !passScheduled else { return }
        passScheduled = true
        q.async { [self] in
            passScheduled = false
            pump()
        }
    }

    private enum Fill { case full, starved, done }

    private func pump() {
        var chunks = 0
        var fill = Fill.full
        while aheadFrames < frames(aheadSeconds) {
            if chunks >= chunksPerPass { pass(); fill = .full; break }
            if current == nil {
                guard let p = pending else { fill = .done; break }
                pending = nil
                transition = nil
                current = p
                active[p.item.token] = p.item
            }
            guard var cur = current else { fill = .done; break }
            if cur.decoder == nil {
                do {
                    #if os(macOS)
                    switch prepareOutput(for: cur) {
                    case .ready: break
                    // Erst leerspielen, dann die Soundkarte umstellen
                    case .drain: manageBuffering(.full); return
                    case .wait: fill = .starved
                    }
                    if fill == .starved { break }
                    cur = current!
                    #endif
                    guard let d = try TrackDecoder.open(source: cur.item.source, outFormat: sink.format, startAt: cur.startAt) else {
                        fill = .starved; break
                    }
                    cur.decoder = d
                    current = cur
                    if pos.withLock({ $0.token }) == cur.item.token {
                        pos.withLock { $0.duration = d.duration }
                    }
                } catch {
                    failed(cur.item.token, error)
                    continue
                }
            }
            // Bis zum eigenen Ende bzw. bis der Übergang beginnt
            var limit = cur.stop
            var mix: Transition?
            if let t = transition, t.from == cur.item.token, t.to == pending?.item.token, frames(t.plan.leaves) >= cur.frame {
                mix = t
                limit = frames(t.plan.leaves)
            }
            if let limit, cur.frame >= limit {
                if let mix { schedule(mix) } else { current = nil }
                continue
            }
            switch cur.decoder!.next(frames: chunkFrames) {
            case .data(var buf):
                if cur.skip > 0 {
                    let drop = min(cur.skip, Int64(buf.frameLength))
                    cur.skip -= drop
                    current = cur
                    if drop == Int64(buf.frameLength) { continue }
                    buf = Self.part(of: buf, from: Int(drop), count: Int(buf.frameLength) - Int(drop))
                }
                if let limit, cur.frame + Int64(buf.frameLength) > limit {
                    buf = Self.part(of: buf, from: 0, count: Int(limit - cur.frame))
                }
                chunks += 1
                if sink === node { apply(gain: &cur.gain, target: cur.item.gain, to: buf) }
                let offset = cur.opens ? Double(cur.frame) / rate : nil
                cur.opens = false
                cur.frame += Int64(buf.frameLength)
                current = cur
                schedule(buf, token: cur.item.token,
                         span: offset.map { Span(token: cur.item.token, base: scheduledFrames, offset: $0, duration: cur.decoder!.duration) })
            case .wait:
                fill = .starved
            case .end:
                // Datei vorzeitig zu Ende, weil das Laden scheiterte → Fehler melden
                let s = cur.item.source.snapshot
                if !s.complete, let e = s.error { failed(cur.item.token, e); continue }
                current = nil
                continue
            }
            if fill == .starved { break }
        }
        manageBuffering(fill)
        if fill == .starved && !retryScheduled {
            retryScheduled = true
            q.asyncAfter(deadline: .now() + 0.15) { [self] in
                retryScheduled = false
                pump()
            }
        }
    }

    private func schedule(_ buf: AVAudioPCMBuffer, token: Int, span: Span?) {
        if let span {
            pos.withLock { $0.spans.append(span) }
        }
        let n = Int64(buf.frameLength)
        // Der vorige Titel ist schon ausgespielt (Folgetitel kam erst jetzt): hier beginnt er
        let first = fifo.isEmpty && pos.withLock({ $0.token }) != token
        fifo.append((token, n))
        aheadFrames += n
        scheduledFrames += n
        if first { advance(to: token, from: pos.withLock { $0.token }) }
        let gen = generation
        sink.schedule(buf) { [weak self] in
            guard let self else { return }
            self.q.async { self.bufferDone(generation: gen) }
        }
    }

    /// Fertigen Übergang einplanen und den nächsten Titel dahinter ansetzen
    private func schedule(_ t: Transition) {
        guard let from = current, var next = pending else { return }
        let duration = from.decoder?.duration ?? 0
        let total = Int(t.buffer.frameLength)
        let swap = min(total, max(0, Int(frames(t.plan.swap))))
        let nextDuration = TrackDecoder.length(of: next.item.source) ?? 0
        active[next.item.token] = next.item
        for (range, isNext) in [(0..<swap, false), (swap..<total, true)] {
            var at = range.lowerBound
            while at < range.upperBound {
                let n = min(Int(chunkFrames), range.upperBound - at)
                let token = isNext ? next.item.token : from.item.token
                let span = at == range.lowerBound
                    ? Span(token: token, base: scheduledFrames, offset: Double(at) / rate, duration: isNext ? nextDuration : duration,
                           plan: t.plan, next: isNext) : nil
                schedule(Self.part(of: t.buffer, from: at, count: n), token: token, span: span)
                at += n
            }
        }
        // Mit Vorlauf öffnen: Die Umrechnung der Abtastrate ist dann eingeschwungen und trifft genau die Samples des Übergangs
        let start = max(0, (Double(t.nextFrame) / rate).rounded(.down) - 1)
        next = slot(next.item, at: start)
        next.skip = max(0, t.nextFrame - next.frame)
        next.frame = t.nextFrame
        if let end = next.item.end { next.stop = frames(end) }
        pending = nil
        current = next
    }

    /// Lautstärke anwenden; bei 1 bleiben die Samples unangetastet
    private func apply(gain: inout Float, target: Float, to buf: AVAudioPCMBuffer) {
        guard gain != 1 || target != 1, let data = buf.floatChannelData else { return }
        let n = Int(buf.frameLength)
        let from = gain
        if gain != target {
            let most = Float(pow(10, glide * Double(n) / rate / 20))
            gain = target > gain ? min(target, max(gain, 1e-3) * most) : max(target, gain / most)
        }
        let step = (gain - from) / Float(max(1, n))
        for ch in 0..<Int(buf.format.channelCount) {
            let p = data[ch]
            for i in 0..<n { p[i] *= from + step * Float(i + 1) }
        }
    }

    static func part(of buf: AVAudioPCMBuffer, from: Int, count: Int) -> AVAudioPCMBuffer {
        if from == 0 && count == Int(buf.frameLength) { return buf }
        let out = AVAudioPCMBuffer(pcmFormat: buf.format, frameCapacity: AVAudioFrameCount(max(1, count)))!
        out.frameLength = AVAudioFrameCount(max(0, count))
        for ch in 0..<Int(buf.format.channelCount) {
            out.floatChannelData![ch].update(from: buf.floatChannelData![ch] + from, count: max(0, count))
        }
        return out
    }

    /// Titel ließ sich nicht öffnen/laden: melden und mit dem Folgetitel weitermachen.
    private func failed(_ token: Int, _ error: Error) {
        if current?.item.token == token { current = nil }
        // Laufender Titel kaputt und nichts danach: nicht als „Ende der Warteliste“ melden, nur als Fehler
        if pos.withLock({ $0.token }) == token, pending == nil, fifo.isEmpty {
            wantPlay = false
            endBuffering(token: token)
        }
        notify { $0.onError?(token, error) }
    }

    private func manageBuffering(_ fill: Fill) {
        let token = pos.withLock { $0.token }
        let nothingMore = current == nil && pending == nil
        // Ende der Warteliste
        if fifo.isEmpty, nothingMore, wantPlay {
            if token >= 0, buffering || isPlaying { endBuffering(token: token); finish(token: token) }
            return
        }
        guard wantPlay else { return }
        if buffering {
            // Weiter, wenn genug da ist – oder nichts mehr kommen kann (Titelende ist eingeplant)
            if aheadFrames >= frames(bufferTarget) || fill == .full && aheadFrames >= frames(aheadSeconds) || fill == .done && !fifo.isEmpty {
                endBuffering(token: token)
                startPlayer()
            }
        } else if fill == .starved, isPlaying, aheadFrames < frames(lowWaterSeconds) {
            // Daten fehlen: anhalten, bevor der Spieler leerläuft (sonst Stottern), und Position festhalten
            pausedTime = currentTime
            sink.pause()
            playing.withLock { $0 = false }
            statsLock.withLock { $0.rebuffers += 1 }
            beginBuffering(token: token, target: resumeSeconds)
        }
    }

    private func bufferDone(generation gen: Int) {
        guard gen == generation, !fifo.isEmpty else { return }
        let finished = fifo.removeFirst()
        aheadFrames -= finished.frames
        if let next = fifo.first {
            if next.token != finished.token { advance(to: next.token, from: finished.token) }
        } else if current == nil && pending == nil {
            finish(token: finished.token)
            return
        }
        pump()
    }

    /// Der nächste Titel ist jetzt zu hören
    private func advance(to token: Int, from old: Int) {
        pos.withLock { p in
            p.spans.removeAll { $0.token != token && $0.token == old }
            p.token = token
            p.offset = p.spans.first { $0.token == token }.map { $0.time($0.base, rate: p.rate) } ?? 0
            p.duration = p.spans.first { $0.token == token }?.duration ?? 0
        }
        pausedTime = nil
        active[old] = nil
        if upcoming?.token == token { upcoming = nil; transition = nil }
        notify { $0.onTrackStarted?(token) }
    }

    private func finish(token: Int) {
        sink.reset()
        playing.withLock { $0 = false }
        wantPlay = false
        generation += 1
        fifo.removeAll()
        aheadFrames = 0
        scheduledFrames = 0
        let d = pos.withLock { p in p.spans.removeAll(); return p.duration }
        pausedTime = d
        notify { $0.onQueueEnded?(token) }
    }

    private func notify(_ body: @escaping @MainActor (PlaybackEngine) -> Void) {
        DispatchQueue.main.async { [self] in
            MainActor.assumeIsolated { body(self) }
        }
    }

    // MARK: Direkte Ausgabe (Mac)

    #if os(macOS)
    /// Was gerade an der Soundkarte ankommt
    struct Output: Equatable, Sendable {
        var rate: Double
        var bits: Int
        var sourceRate: Double
        var sourceBits: Int
        var volume: Float
        var device = ""
        /// Boom, eqMac …: gibt den Ton über ein anderes Programm weiter
        var software = false
        /// Kommen die Samples der Datei unverändert an?
        var exact: Bool { rate == sourceRate && bits >= min(sourceBits, 24) && sourceBits <= 24 && volume == 1 && !software }
    }
    /// nil = normale Ausgabe
    var onOutput: (@MainActor (Output?) -> Void)?
    /// Direkte Ausgabe geht nicht (mehr); es läuft normal weiter bzw. hält an, wenn `lost`
    var onDirectFailed: (@MainActor (_ lost: Bool, _ message: String) -> Void)?
    /// Öffnet die Soundkarte (in Tests ersetzt)
    var openDirect: @Sendable (AudioObjectID, Double, Int) throws -> HTExclusiveOutput = { device, rate, bits in
        try HTExclusiveOutput(device: device, rate: rate, bits: bits)
    }
    var directRate: @Sendable (AudioObjectID, Double) -> Double = { HTExclusiveOutput.rate(ofDevice: $0, forRate: $1) }

    // nur auf q
    private var directDevice: AudioObjectID?
    private var directVolume: Float = 1
    private var directInfo: (rate: Double, bits: Int) = (0, 0)
    private var reported: Output?
    /// So lange bleibt die Soundkarte nach dem Anhalten belegt
    private let holdSeconds = 15.0

    /// Direkt an dieses Gerät ausgeben (nil = normal). Wirkt sofort an der jetzigen Stelle.
    func setDirect(_ device: AudioObjectID?) {
        q.async { [self] in
            guard device != directDevice else { return }
            let playingToken = pos.withLock { $0.token }
            let t = currentTime
            let item = active[playingToken]
            if playingToken >= 0 { pausedTime = t }
            directDevice = device
            if item != nil { reset() }
            closeDirect()
            if device != nil { engine.stop() }
            if let item {
                if let upcoming, upcoming.token != item.token { pending = slot(upcoming) }
                if device != nil { transition = nil }
                begin(item, at: t, duration: pos.withLock { $0.duration }, play: wantPlay)
            }
        }
    }

    private enum Prepared { case ready, drain, wait }

    /// Vor dem Öffnen eines Titels: Ausgabe in seiner Abtastrate bereitstellen
    private func prepareOutput(for cur: Slot) -> Prepared {
        guard let device = directDevice else { return .ready }
        guard wantPlay || sink !== node else { return .drain } // erst beim Abspielen belegen
        guard let info = TrackDecoder.info(of: cur.item.source) else {
            // Datei unlesbar: der Decoder meldet den Fehler
            return cur.item.source.isComplete || cur.item.source.snapshot.error != nil ? .ready : .wait
        }
        let want = directRate(device, info.rate)
        if let direct = sink as? DirectSink, direct.format.sampleRate == want, direct.output.bits >= min(info.bits, 24) || info.bits == directInfo.bits {
            directInfo = info
            reportOutput()
            return .ready
        }
        guard fifo.isEmpty else { return .drain }
        let wasPlaying = isPlaying
        if sink !== node { closeDirect() }
        do {
            guard want > 0 else { throw URLError(.unsupportedURL) }
            engine.stop()
            let out = try openDirect(device, want, info.bits)
            out.volume = directVolume
            let direct = DirectSink(output: out, queue: q)
            direct.onLost = { [weak self] in self?.directLost() }
            sink = direct
            directInfo = info
        } catch {
            directDevice = nil
            let message = want > 0 ? error.localizedDescription : ""
            notify { $0.onDirectFailed?(false, message) }
        }
        // Neue Ausgabe zählt wieder ab 0, in ihrer Abtastrate
        scheduledFrames = 0
        pos.withLock { $0.rate = rate; $0.spans.removeAll() }
        if let c = current {
            var s = slot(c.item, at: c.startAt)
            s.gain = c.gain
            current = s
        }
        if let p = pending { pending = slot(p.item) }
        if wasPlaying || wantPlay {
            playing.withLock { $0 = false }
            beginBuffering(token: cur.item.token, target: quickStartSeconds)
        }
        reportOutput()
        return .ready
    }

    private func closeDirect() {
        guard let direct = sink as? DirectSink else { return }
        direct.close()
        sink = node
        node.reset()
        pos.withLock { $0.rate = rate }
        reportOutput()
    }

    /// Angehalten: Soundkarte nach kurzer Zeit wieder für andere Programme freigeben
    private func releaseDeviceLater() {
        guard sink !== node else { return }
        let gen = generation
        q.asyncAfter(deadline: .now() + holdSeconds) { [self] in
            guard gen == generation, !wantPlay, sink !== node else { return }
            release()
        }
    }

    private func release() {
        let token = pos.withLock { $0.token }
        guard let item = active[token] else { closeDirect(); return }
        let t = pausedTime ?? currentTime
        reset()
        closeDirect()
        restart(item, at: t, play: false)
    }

    private func directLost() {
        directDevice = nil
        let t = currentTime
        wantPlay = false
        pausedTime = t
        playing.withLock { $0 = false }
        release()
        notify { $0.onDirectFailed?(true, "") }
    }

    private func reportOutput() {
        let now = (sink as? DirectSink).map {
            Output(rate: $0.output.rate, bits: $0.output.bits, sourceRate: directInfo.rate, sourceBits: directInfo.bits, volume: directVolume,
                   device: SoundCard.name($0.output.device), software: SoundCard.isSoftware($0.output.device))
        }
        guard now != reported else { return }
        reported = now
        notify { $0.onOutput?(now) }
    }

    /// Beim Beenden: Soundkarte sicher zurückgeben
    func closeForTermination() {
        q.sync { closeDirect() }
    }
    #endif

    // MARK: Gerätewechsel (Kopfhörer, AirPlay …)

    @MainActor private func handleConfigurationChange() {
        #if os(macOS)
        // Direkte Ausgabe: Die Signalkette ruht
        if sink !== node { return }
        #endif
        let wasPlaying = isPlaying
        let t = currentTime
        engine.connect(engine.mainMixerNode, to: engine.outputNode, format: nil)
        if wasPlaying {
            try? engine.start()
            seek(to: t)
            play()
        }
        #if os(macOS)
        // Mac: anderes Ausgabegerät (Kopfhörer, AirPlay …) auch im angehaltenen Zustand – Position neu einplanen
        if !wasPlaying && currentToken >= 0 {
            seek(to: t)
        }
        #endif
    }
}
