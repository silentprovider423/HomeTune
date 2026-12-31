import AVFoundation
import SwiftUI
#if os(macOS)
import AppKit
import CoreAudio
#endif

/// Klang-Einstellungen in der Wiedergabe: Equalizer/Effekte je Titel, gleiche Lautstärke, Übergänge,
/// automatisch weiterspielen, direkte Ausgabe.
extension PlayerController {
    /// Direkte Ausgabe an die Soundkarte: Klang, Effekte und Übergänge ruhen dann
    var isDirect: Bool {
        #if os(macOS)
        sound.settings.exclusive
        #else
        false
        #endif
    }

    /// Tempo, das gerade zu hören ist
    var playbackSpeed: Double { isDirect ? 1 : engine.tempoRate }

    // MARK: Sofort wirksam

    func applySound() {
        let s = sound.settings
        let id = queue.current?.song.id
        let effect = s.effect(for: id)
        let curve = s.curve(for: id, rate: engine.format.sampleRate)
        engine.chain.apply(speed: effect.speed, keepPitch: s.keepPitch)
        // Begrenzer nur, wenn etwas über die Vollaussteuerung hinauskommen kann
        engine.chain.apply(curve, reverb: effect.reverb,
                           limit: !curve.points.isEmpty || curve.gain > 0 || effect.reverb > 0 || s.rule(for: id).volume > 0)
    }

    func soundChanged(from old: SoundSettings, to new: SoundSettings) {
        applySound()
        let id = queue.current?.song.id
        if old.effect(for: id).speed != new.effect(for: id).speed { updateNowPlaying() }
        #if os(macOS)
        if old.exclusive != new.exclusive { syncDirectOutput() }
        #endif
        if old.autoplay != new.autoplay { continueIfNeeded() }
        let a = old.rule(for: id), b = new.rule(for: id)
        let next = queue.peekNext()?.song.id
        let c = old.rule(for: next), d = new.rule(for: next)
        let current = old.level != new.level || a.volume != b.volume || a.start != b.start || a.end != b.end
        if current { reloadCurrentItem() }
        if current || old.transition != new.transition || old.crossfadeSeconds != new.crossfadeSeconds || old.mixLength != new.mixLength
            || old.exclusive != new.exclusive || c.volume != d.volume || c.start != d.start || c.end != d.end { replan() }
    }

    /// Folgetitel neu ansetzen – beim Ziehen an Reglern erst, wenn Ruhe ist
    private func replan() {
        replanTask?.cancel()
        replanTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(400))
            guard !Task.isCancelled, let self, self.currentToken >= 0 else { return }
            self.schedulePreload(force: true)
        }
    }

    private func reloadCurrentItem() {
        guard let song = queue.current?.song, let src = currentSource, currentToken >= 0 else { return }
        let token = currentToken
        reloadTask?.cancel()
        reloadTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(150))
            guard !Task.isCancelled, let self else { return }
            let item = await self.item(for: song, source: src, token: token, after: nil)
            guard !Task.isCancelled, token == self.currentToken else { return }
            self.engine.update(token: token, start: item.start, end: item.end, gain: item.gain)
        }
    }

    // MARK: Titel mit seinen eigenen Einstellungen

    /// `after`: Marke des vorigen Titels (Alben behalten ihre Lautstärke von Titel zu Titel)
    func item(for song: Song, source: TrackSource, token: Int, after: Int?) async -> PlaybackEngine.Item {
        let rule = sound.settings.rule(for: song.id)
        let level = await level(for: song, source: source, token: token, after: after)
        levels[token] = level
        let gain = level * rule.gain
        gains[token] = gain
        for old in gains.keys where old != currentToken && old != token { gains[old] = nil; levels[old] = nil }
        return PlaybackEngine.Item(source: source, token: token, start: rule.start ?? 0, end: rule.end, gain: gain)
    }

    static func factor(_ decibels: Float) -> Float { decibels == 0 ? 1 : pow(10, decibels / 20) }

    private func level(for song: Song, source: TrackSource, token: Int, after: Int?) async -> Float {
        guard sound.settings.level, !isDirect else { return 1 }
        let known: TrackAnalyzer.Loudness?
        if let l = TrackAnalyzer.Loudness(replayGain: song.replayGain) { known = l }
        else if let l = await TrackAnalyzer.shared.loudness(song.id) { known = l }
        else if source.isComplete {
            // Fertige Datei: kurz messen, der Titel beginnt dann gleich richtig
            let url = source.url
            Task { _ = await TrackAnalyzer.shared.facts(song.id, url: url) }
            var found: TrackAnalyzer.Loudness?
            for _ in 0..<30 {
                try? await Task.sleep(for: .milliseconds(40))
                found = await TrackAnalyzer.shared.loudness(song.id)
                if found != nil || Task.isCancelled { break }
            }
            known = found
        } else { known = nil }
        guard let known else {
            refineLevel(song: song, source: source, token: token, after: after)
            return Self.factor(-6)
        }
        return joined(Self.factor(known.decibels), peak: known.peak, song: song, after: after)
    }

    /// Nächster Titel desselben Albums: Lautstärke des vorigen behalten (soweit es nicht übersteuert)
    private func joined(_ own: Float, peak: Float, song: Song, after: Int?) -> Float {
        guard let after, after == currentToken, let previous = queue.current?.song, Self.continues(previous, song), let g = levels[after] else { return own }
        return peak > 0 ? min(g, max(own, 1 / peak)) : g
    }

    /// Erst messen, wenn die Datei ganz da ist, dann unauffällig angleichen
    private func refineLevel(song: Song, source: TrackSource, token: Int, after: Int?) {
        Task { [weak self] in
            guard let url = try? await source.waitUntilComplete(),
                  let facts = await TrackAnalyzer.shared.facts(song.id, url: url),
                  let self, self.sound.settings.level, !self.isDirect, self.gains[token] != nil else { return }
            let level = self.joined(Self.factor(facts.loudness.decibels), peak: facts.loudness.peak, song: song, after: after)
            let gain = level * self.sound.settings.rule(for: song.id).gain
            self.levels[token] = level
            self.gains[token] = gain
            self.engine.setGain(gain, token: token, glide: true)
        }
    }

    /// Aufeinanderfolgende Titel desselben Albums (gehören lückenlos zusammen)
    nonisolated static func continues(_ a: Song, _ b: Song) -> Bool {
        guard let album = a.albumId, album == b.albumId, let x = a.track, let y = b.track else { return false }
        let d = a.discNumber ?? 1, e = b.discNumber ?? 1
        return d == e ? y == x + 1 : e == d + 1 && y == 1
    }

    // MARK: Stimmung je Titel

    private var wantsReadings: Bool { tunesExactly && !tuning.isOriginal && !isDirect }

    /// Titel messen, sobald seine Datei ganz da ist
    func tune(_ song: Song, source: TrackSource) {
        guard wantsReadings, readings[song.id] == nil, tuningTasks[song.id] == nil else { return }
        tuningTasks[song.id] = Task { [weak self] in
            var r = await TuningMeter.shared.reading(song.id)
            if r == nil, let url = try? await source.waitUntilComplete() { r = await TuningMeter.shared.measure(song.id, url: url) }
            guard let self else { return }
            self.tuningTasks[song.id] = nil
            guard let r else { return }
            self.readings[song.id] = r
            // Läuft er schon, unauffällig hinziehen
            if self.queue.current?.song.id == song.id, self.engine.currentToken == self.currentToken { self.applyTuning(slowly: self.isPlaying) }
        }
    }

    /// Fertige Datei: kurz messen, damit der Titel gleich richtig beginnt
    func tuneBeforeStart(_ song: Song, source: TrackSource) async {
        tune(song, source: source)
        guard source.isComplete else { return }
        for _ in 0..<30 where tuningTasks[song.id] != nil && !Task.isCancelled { try? await Task.sleep(for: .milliseconds(20)) }
    }

    /// Einstellung geändert: laufenden und nächsten Titel messen
    func tuneSongs() {
        guard wantsReadings else { return }
        if let song = queue.current?.song, let src = currentSource {
            if readings[song.id] != nil { applyTuning() } else { tune(song, source: src) }
        }
        if currentToken >= 0 { schedulePreload(force: true) }
    }

    /// Ausgleich für den laufenden Titel setzen; `slowly`: mit 2 Cent je Sekunde hinziehen statt springen,
    /// `glide`: in so vielen Sekunden
    func applyTuning(slowly: Bool = false, glide: Double? = nil) {
        tuningGlide?.cancel()
        guard let song = queue.current?.song else { return }
        var want = tunesExactly ? readings[song.id]?.cents ?? 0 : 0
        // Lückenlose Alben behalten ihre Stimmung, solange der Unterschied nur Messtoleranz ist
        if let t = tuned, t.song.id != song.id, Self.continues(t.song, song), tunesExactly, abs(t.offset - want) < 4 { want = t.offset }
        tuned = (song, want)
        let from = engine.chain.offset
        // Nur bei gleicher Richtung gleiten: jenseits von 30 Cent wechselt der Weg
        guard slowly || glide != nil, !tuning.isOriginal, abs(tuning.shift(offset: want) - tuning.shift(offset: from)) > 0.5, abs(want) <= 30, abs(from) <= 30 else {
            engine.chain.apply(offset: want)
            updateNowPlaying()
            return
        }
        let step = glide.map { abs(want - from) / ($0 / 0.05) } ?? 0.1
        tuningGlide = Task { [weak self] in
            var now = from
            while !Task.isCancelled, let self, now != want {
                now = want > now ? min(want, now + step) : max(want, now - step)
                self.engine.chain.apply(offset: now)
                try? await Task.sleep(for: .milliseconds(50))
            }
            if !Task.isCancelled { self?.updateNowPlaying() }
        }
    }

    // MARK: Übergänge

    /// Übergang vom laufenden zum vorgemerkten Titel rechnen und nachreichen
    func planTransition(to next: PlayQueue.Entry, source: TrackSource, item: PlaybackEngine.Item, from token: Int) async {
        let s = sound.settings
        guard s.transition != .off, !isDirect, sleepTimer != .endOfTrack, queue.repeatMode != .one,
              let song = queue.current?.song, let current = currentSource, song.id != next.song.id,
              !Self.continues(song, next.song) else { return }
        guard let a = try? await current.waitUntilComplete(), let b = try? await source.waitUntilComplete(), !Task.isCancelled,
              let first = await TrackAnalyzer.shared.facts(song.id, url: a), !Task.isCancelled,
              let second = await TrackAnalyzer.shared.facts(next.song.id, url: b), !Task.isCancelled else { return }
        var words: ([NSNumber]?, [NSNumber]?) = (nil, nil)
        if s.transition == .autoMix, let client {
            async let x = Self.words(song, client: client, end: first.shape.end)
            async let y = Self.words(next.song, client: client, end: second.shape.end)
            words = await (x, y)
        }
        let one = s.rule(for: song.id), two = s.rule(for: next.song.id)
        // Zeit zum Rechnen und das, was schon eingeplant ist
        let earliest = max(engine.currentTime, position) + engine.aheadSeconds + 3 * max(1, playbackSpeed)
        let job = MixJob(a: a, b: b, format: engine.format, from: token, to: item.token,
                         first: Self.limited(first.shape, one), second: Self.limited(second.shape, two), words: words,
                         gainA: gains[token] ?? 1, gainB: gains[item.token] ?? item.gain, earliest: earliest,
                         autoMix: s.transition == .autoMix, seconds: s.crossfadeSeconds, length: s.mixLength.native, last: lastMixStyle)
        let made = await Task.detached(priority: .userInitiated) { job.run() }.value
        guard let made, !Task.isCancelled, token == currentToken else { return }
        engine.setTransition(made) { [weak self] ok in
            guard let self, self.currentToken == token else { return }
            self.plannedMix = ok ? made.plan : nil
            self.plannedLeave = ok ? made.plan.leaves : nil
        }
    }

    nonisolated static func limited(_ shape: HTSongShape, _ rule: SongRule) -> HTSongShape {
        rule.start == nil && rule.end == nil ? shape : shape.limited(from: rule.start ?? 0, to: rule.end ?? shape.length)
    }

    /// Gesungenes aus dem zeitsynchronen Liedtext: [Anfang, Ende, …]; nil = unbekannt
    nonisolated static func words(_ song: Song, client: SubsonicClient, end: Double) async -> [NSNumber]? {
        guard !song.isLocal, let all = try? await client.lyrics(songId: song.id), let l = all.first(where: { $0.synced == true }) else { return nil }
        return words(l, end: end)
    }

    nonisolated static func words(_ l: StructuredLyrics, end: Double) -> [NSNumber]? {
        guard let lines = l.line, !lines.isEmpty else { return nil }
        let offset = Double(l.offset ?? 0) / 1000
        var out: [NSNumber] = []
        for (i, line) in lines.enumerated() where !line.value.trimmingCharacters(in: .whitespaces.union(CharacterSet(charactersIn: "♪"))).isEmpty {
            let start = Double(line.start ?? 0) / 1000 - offset
            let next = i + 1 < lines.count ? Double(lines[i + 1].start ?? 0) / 1000 - offset : end
            let stop = min(next, start + 5)
            if stop > start { out += [start as NSNumber, stop as NSNumber] }
        }
        return out
    }

    // MARK: Automatisch weiterspielen

    /// Kommt nichts mehr, ähnliche Titel anhängen
    func continueIfNeeded() {
        guard sound.settings.autoplay, queue.repeatMode == .off, let song = queue.current?.song, queue.peekNext() == nil,
              autoplayTask == nil else { return }
        autoplayTask = Task { [weak self] in
            let found = await self?.similar(to: song) ?? []
            guard let self else { return }
            self.autoplayTask = nil
            guard !found.isEmpty, self.sound.settings.autoplay, self.queue.repeatMode == .off, self.queue.current != nil else { return }
            if self.queue.peekNext() == nil {
                self.queue.continueWith(found, name: String(localized: "Ähnliche Titel"))
                self.queueChanged()
            }
        }
    }

    /// Ähnliche Titel: Vorschläge des Servers, sonst Künstler:in, Genre, zuletzt Zufall aus der Mediathek
    func similar(to song: Song, count: Int = 20) async -> [Song] {
        let known = Set(queue.history.suffix(100).map(\.song.id) + queue.songs.map(\.id) + [song.id])
        var found: [Song] = []
        func add(_ songs: [Song]) {
            var ids = Set(found.map(\.id))
            for s in songs where found.count < count && !known.contains(s.id) && ids.insert(s.id).inserted { found.append(s) }
        }
        if !song.isLocal, let client { add((try? await client.similarSongs(id: song.id, count: count * 2)) ?? []) }
        guard found.count < 5, let library = app?.library else { return found }
        let all = library.songs.filter { $0.isLocal == song.isLocal }
        if let artist = song.artistId { add(Array(all.filter { $0.artistId == artist }.shuffled().prefix(5))) }
        if let genre = song.genre { add(all.filter { $0.genre == genre }.shuffled()) }
        if found.isEmpty { add(all.shuffled()) }
        return found
    }

    // MARK: Direkte Ausgabe (Mac)

    #if os(macOS)
    func setupDirectOutput() {
        engine.onOutput = { [weak self] in self?.directOutput = $0 }
        engine.onDirectFailed = { [weak self] lost, message in
            guard let self else { return }
            if lost { self.pause() }
            self.sound.settings.exclusive = false
            self.lastError = message
            self.app?.notice.show(lost ? String(localized: "Ausgabegerät getrennt") : String(localized: "Direkte Ausgabe nicht möglich"),
                                  icon: "exclamationmark.triangle")
        }
        NotificationCenter.default.addObserver(forName: NSApplication.willTerminateNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.engine.closeForTermination() }
        }
        syncDirectOutput()
    }

    func syncDirectOutput() {
        // Tests belegen nie die echte Soundkarte
        guard !AppPaths.isTesting else { return }
        engine.setDirect(sound.settings.exclusive ? outputDevice ?? SoundCard.preferred() : nil)
    }

    #endif
}

/// Alles, was zum Rechnen eines Übergangs gebraucht wird (läuft im Hintergrund)
struct MixJob: @unchecked Sendable {
    let a: URL, b: URL
    let format: AVAudioFormat
    let from: Int, to: Int
    let first: HTSongShape, second: HTSongShape
    var words: ([NSNumber]?, [NSNumber]?) = (nil, nil)
    var gainA: Float = 1, gainB: Float = 1
    let earliest: Double
    let autoMix: Bool
    var seconds = 6.0
    var length = HTMixLength.medium
    var last = -1

    func run() -> PlaybackEngine.Transition? {
        let plan = autoMix
            ? HTMixPlan(from: first, to: second, currentWords: words.0, nextWords: words.1, earliest: earliest, length: length, lastStyle: last)
                ?? HTMixPlan.crossfade(from: first, to: second, seconds: 4, earliest: earliest)
            : HTMixPlan.crossfade(from: first, to: second, seconds: seconds, earliest: earliest)
        guard let plan,
              let x = TrackDecoder.window(a, from: min(plan.currentFrom, plan.leaves), to: max(plan.currentTo, plan.leaves + plan.length), format: format),
              let y = TrackDecoder.window(b, from: plan.nextFrom, to: plan.nextTo, format: format) else { return nil }
        var next: Int64 = 0
        guard let out = plan.renderCurrent(x.buffer, start: x.start, gain: gainA, next: y.buffer, start: y.start, gain: gainB, nextFrame: &next),
              out.frameLength > 0 else { return nil }
        HTLimitBuffer(out)
        return PlaybackEngine.Transition(from: from, to: to, plan: plan, buffer: out, nextFrame: next)
    }
}
