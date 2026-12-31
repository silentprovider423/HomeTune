import XCTest
import AVFoundation
import os
#if os(iOS)
@testable import HomeTune
#endif

/// Nimmt auf, was der Zubringer ausgibt, und „spielt“ es viel schneller als Echtzeit.
final class RecordingSink: AudioSink, @unchecked Sendable {
    let format: AVAudioFormat
    private struct State { var left: [Float] = []; var played: Int64 = 0; var jobs: [(Int64, @Sendable () -> Void)] = []; var running = false; var queued: Int64 = 0 }
    private let state = OSAllocatedUnfairLock(initialState: State())
    private let timer: DispatchSourceTimer
    init(rate: Double, speed: Double = 60) {
        format = AVAudioFormat(standardFormatWithSampleRate: rate, channels: 2)!
        timer = DispatchSource.makeTimerSource(queue: DispatchQueue(label: "sink"))
        timer.schedule(deadline: .now(), repeating: .milliseconds(5))
        timer.setEventHandler { [weak self] in self?.advance(Int64(rate * speed * 0.005)) }
        timer.resume()
    }
    deinit { timer.cancel() }
    private func advance(_ n: Int64) {
        let done: [@Sendable () -> Void] = state.withLockUnchecked { s in
            guard s.running else { return [] }
            s.played = min(s.queued, s.played + n)
            let d = s.jobs.prefix { $0.0 <= s.played }.map(\.1)
            s.jobs.removeFirst(d.count)
            return d
        }
        done.forEach { $0() }
    }
    func schedule(_ b: AVAudioPCMBuffer, done: @escaping @Sendable () -> Void) {
        state.withLockUnchecked { s in
            s.left += UnsafeBufferPointer(start: b.floatChannelData![0], count: Int(b.frameLength))
            s.queued += Int64(b.frameLength)
            s.jobs.append((s.queued, done))
        }
    }
    func start() -> Bool { state.withLock { $0.running = true }; return true }
    func pause() { state.withLock { $0.running = false } }
    func reset() { state.withLockUnchecked { $0 = State() } }
    var sampleTime: Int64? { state.withLock { $0.played } }
    var samples: [Float] { state.withLock { $0.left } }
}

@MainActor
final class SoundTests: XCTestCase {
    // MARK: Hilfen

    nonisolated static func noise(_ n: Int, seed: UInt64) -> [Float] {
        var s = seed
        return (0..<n).map { _ in
            s = s &* 6364136223846793005 &+ 1442695040888963407
            return Float(Int32(truncatingIfNeeded: Int64(bitPattern: s) >> 40)) / Float(1 << 23) * 0.5
        }
    }

    func write(_ x: [Float], rate: Double, bits: Int = 24, name: String = "s") throws -> URL {
        let url = FileManager.default.temporaryDirectory.appending(path: "\(name)-\(UUID().uuidString.prefix(6)).wav")
        let fmt = AVAudioFormat(standardFormatWithSampleRate: rate, channels: 2)!
        let settings: [String: Any] = [AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: rate, AVNumberOfChannelsKey: 2,
                                       AVLinearPCMBitDepthKey: bits, AVLinearPCMIsFloatKey: false]
        let f = try AVAudioFile(forWriting: url, settings: settings, commonFormat: .pcmFormatFloat32, interleaved: false)
        let b = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: AVAudioFrameCount(x.count))!
        b.frameLength = b.frameCapacity
        for ch in 0..<2 { for i in x.indices { b.floatChannelData![ch][i] = x[i] } }
        try f.write(from: b)
        return url
    }

    func read(_ url: URL, rate: Double) throws -> [Float] {
        let d = try TrackDecoder(url: url, outFormat: AVAudioFormat(standardFormatWithSampleRate: rate, channels: 2)!)
        var out: [Float] = []
        while let b = d.read(frames: 16384) { out += UnsafeBufferPointer(start: b.floatChannelData![0], count: Int(b.frameLength)) }
        return out
    }

    /// Schlagzeug-ähnlicher Takt mit Bass und Akkord – damit AutoMix einen Takt findet
    nonisolated static func song(bpm: Double, seconds: Double, rate: Double, root: Double, seed: UInt64) -> [Float] {
        let n = Int(seconds * rate), beat = 60 / bpm
        let hiss = noise(n, seed: seed)
        return (0..<n).map { i in
            let t = Double(i) / rate
            let p = t.truncatingRemainder(dividingBy: beat), h = (t + beat / 2).truncatingRemainder(dividingBy: beat)
            let bar = Int(t / (beat * 4))
            let tau: Double = 2 * Double.pi
            let phase: Double = 50 * p + 5 * (1 - exp(-p * 30))
            let kick: Double = 0.5 * exp(-p * 18) * sin(tau * phase)
            let hat: Double = 0.24 * exp(-h * 60) * Double(hiss[i])
            let steps: [Double] = [1, 0.75, 0.8, 0.9]
            let f: Double = tau * root * steps[bar % 4] * t
            let chord: Double = 0.05 * (sin(f) + sin(f * 1.25) + sin(f * 1.5))
            let edge: Double = min(1, t * 20) * min(1, (seconds - t) * 20)
            return Float((kick + hat + chord) * edge)
        }
    }

    func run(_ engine: PlaybackEngine, until: String, timeout: Double = 20) async {
        let e = expectation(description: until)
        engine.onQueueEnded = { _ in e.fulfill() }
        await fulfillment(of: [e], timeout: timeout)
    }

    // MARK: Klangkette

    /// Alles aus: Samples kommen bit-genau an, die Kette rechnet nicht. Tempo 1 darf nichts verändern.
    func testChainIsBitExactWhenOff() throws {
        let h = TuningTests()
        let n = Int(h.rate * 2)
        let x = Self.noise(n, seed: 3)
        let input = h.sine([], seconds: 2)
        for ch in 0..<2 { for i in 0..<n { input.floatChannelData![ch][i] = x[i] } }
        let chain = PitchChain(tuning: .hz440)
        chain.apply(speed: 1, keepPitch: true)
        chain.apply(.plain, reverb: 0, limit: false)
        let out = try h.render(input, seconds: 2, chain: chain, chunk: 512)[0]
        let lat = chain.latencyFrames
        var wrong = 0
        for i in 0..<(n - lat) where out[i + lat].bitPattern != x[i].bitPattern { wrong += 1 }
        XCTAssertEqual(wrong, 0)
        XCTAssertFalse(chain.sound.processingActive)
    }

    func testSpeedChangesPitchAndKeepPitchCompensates() throws {
        let h = TuningTests()
        for (speed, keep, tuning, want) in [(1.25, false, Tuning.hz440, 550.0), (0.8, false, .hz440, 352), (0.8, true, .hz440, 440),
                                            (1.25, true, .hz432, 432), (0.8, false, .hz432, 345.6)] {
            let chain = PitchChain(tuning: tuning)
            chain.apply(speed: speed, keepPitch: keep)
            let out = try h.render(h.sine([440], seconds: 8), seconds: 4, chain: chain)[0]
            let m = h.measure(out)
            print("Tempo \(speed) (Tonhöhe halten: \(keep), \(tuning.rawValue)): 440 → \(h.f3(m.freq)) Hz (Soll \(want)), Störabstand \(h.f1(m.snr)) dB")
            XCTAssertEqual(m.freq, want, accuracy: 0.3)
            XCTAssertGreaterThan(m.snr, 30)
        }
    }

    func testEqualizerFollowsCurveAndLimiterHolds() throws {
        let h = TuningTests()
        let curve = EqCurve(points: EqCurve.bands(EqPreset.named("Bass Booster")!.bands, rate: h.rate), fit: true, rate: h.rate)
        XCTAssertLessThan(curve.gain, -5)
        for f in [64.0, 1000] {
            let chain = PitchChain(tuning: .hz440)
            chain.apply(curve, reverb: 0, limit: true)
            let out = try h.render(h.sine([f], seconds: 3, amp: 0.4), seconds: 3, chain: chain)[0]
            let level = 20 * log10(Double(out[Int(h.rate)...].map(abs).max()!) / 0.4)
            let want = Double(curve.response(at: [Float(f)], rate: h.rate)[0])
            print("Mehr Bass: \(f) Hz \(h.f3(level)) dB (Kurve \(h.f3(want)))")
            XCTAssertEqual(level, want, accuracy: 0.1)
            XCTAssertTrue(chain.sound.processingActive)
        }
        let loud = PitchChain(tuning: .hz440)
        loud.apply(EqCurve(points: EqCurve.bands([Float](repeating: 12, count: 10), rate: h.rate)), reverb: 0.5, limit: true)
        let out = try h.render(h.sine([100, 1000], seconds: 3, amp: 0.45), seconds: 3, chain: loud)[0]
        XCTAssertLessThanOrEqual(out.map(abs).max()!, 1)
        XCTAssertGreaterThan(out.map(abs).max()!, 0.8)
    }

    func testReverbRingsOn() throws {
        let h = TuningTests()
        let input = h.sine([440], seconds: 3)
        for ch in 0..<2 { for i in Int(h.rate)..<Int(input.frameLength) { input.floatChannelData![ch][i] = 0 } }
        let chain = PitchChain(tuning: .hz440)
        chain.apply(.plain, reverb: 0.6, limit: false)
        let out = try h.render(input, seconds: 3, chain: chain)[0]
        let tail = out[Int(1.4 * h.rate)..<Int(1.6 * h.rate)].map(abs).max()!
        let late = out[Int(2.8 * h.rate)...].map(abs).max()!
        print("Hall: 0,3 s nach dem Ton \(tail), nach 1,7 s \(late)")
        XCTAssertGreaterThan(tail, 0.003)
        XCTAssertLessThan(late, tail)
    }

    // MARK: Profile, Einstellungen

    func testProfileFilesAreReadAndWritten() throws {
        let text = "\u{feff}# Kopfhörer\r\nPreamp: -6,2 dB\r\nFilter 1: ON LSC Fc 105 Hz Gain 5.5 dB Q 0.70\r\nFilter 2: OFF PK Fc 2134 Hz Gain -3.1 dB Q 1.41\r\nFilter 3: ON None\r\nFilter 4: ON PK Fc 100 Hz Gain 1 dB BW Oct 1.0\r\nFilter  5: ON HPQ Fc 5 Hz Q 0.7\r\nFilter 6: ON IIR Order 2\r\nChannel: L\r\n"
        let (p, skipped) = try XCTUnwrap(EqProfile.read(text))
        XCTAssertEqual(p.preamp, -6.2)
        XCTAssertEqual(skipped, 2)
        XCTAssertEqual(p.points.count, 4)
        XCTAssertEqual(p.points[0].kind, .lowShelf)
        XCTAssertFalse(p.points[1].on)
        XCTAssertEqual(p.points[2].q, 1.414, accuracy: 0.01)
        XCTAssertEqual(p.points[3].frequency, 20)
        let again = try XCTUnwrap(EqProfile.read(p.text)).profile
        XCTAssertTrue(again.points[1].same(as: p.points[1]))
        for t in ["", "ciao", "Title: song\nArtist: x", "Filter 1: ON PK Fc x Hz"] { XCTAssertNil(EqProfile.read(t)) }
        let far = try XCTUnwrap(EqProfile.read("Filter: ON PK Fc 1e9 Hz Gain 900 dB Q 0")).profile.points[0]
        XCTAssertEqual([far.frequency, far.gain, far.q], [20000, 24, 0.1])
    }

    func testSettingsDefaultsAreOffAndSurvive() throws {
        let d = UserDefaults(suiteName: "sound-test-\(UUID())")!
        let store = SoundStore(defaults: d)
        XCTAssertTrue(store.settings.isPlain)
        XCTAssertFalse(store.settings.autoplay || store.settings.exclusive)
        store.settings.level = true
        store.settings.transition = .autoMix
        store.setRule(SongRule(volume: 20, eq: .preset("Rock"), start: 3), for: "a")
        store.setRule(SongRule(), for: "b")
        store.add(EqProfile(name: "K", preamp: -3, points: [EqPoint(gain: 4)]))
        store.flush()
        let again = SoundStore(defaults: d).settings
        XCTAssertEqual(again.rules.count, 1)
        XCTAssertEqual(again.rule(for: "a").start, 3)
        XCTAssertTrue(again.level && again.eqOn && !again.fit)
        XCTAssertEqual(again.curve(for: "x", rate: 48000).gain, -3)
        XCTAssertEqual(again.curve(for: "a", rate: 48000).points.count, 10)
        // Kaputte Felder fallen auf den Werkswert zurück
        let odd = try JSONDecoder().decode(SoundSettings.self, from: Data(#"{"level":true,"bands":[1],"transition":"neu","effect":{"speed":9,"reverb":0}}"#.utf8))
        XCTAssertTrue(odd.level)
        XCTAssertEqual(odd.bands, EqPreset.flat)
        XCTAssertEqual(odd.transition, .off)
        XCTAssertEqual(odd.effect.speed, 1.5)
    }

    func testLoudnessMeasurement() throws {
        // 997-Hz-Sinus mit −20 dBFS Spitze auf beiden Kanälen = −20 LUFS (BS.1770)
        let rate = 48000.0
        let url = try write((0..<Int(rate * 10)).map { 0.1 * Float(sin(2 * .pi * 997 * Double($0) / rate)) }, rate: rate)
        let f = try XCTUnwrap(TrackAnalyzer.measure(url))
        XCTAssertEqual(f.loudness.lufs, -20, accuracy: 0.1)
        XCTAssertEqual(f.loudness.peak, 0.1, accuracy: 0.001)
        XCTAssertEqual(f.loudness.decibels, 4, accuracy: 0.1)
        XCTAssertEqual(TrackAnalyzer.Loudness(lufs: -20, peak: 0.95).decibels, 0.4455, accuracy: 0.01)
        XCTAssertEqual(TrackAnalyzer.Loudness(lufs: -8, peak: 1).decibels, -8)
        XCTAssertNil(TrackAnalyzer.Loudness(replayGain: .init(trackGain: 0, trackPeak: 1)))
        XCTAssertEqual(try XCTUnwrap(TrackAnalyzer.Loudness(replayGain: .init(trackGain: -7, trackPeak: 1))).decibels, -5)
    }

    func testWordsFromSyncedLyrics() throws {
        let l = try JSONDecoder().decode(StructuredLyrics.self, from: Data(#"{"synced":true,"line":[{"start":1000,"value":"a"},{"start":3000,"value":"♪"},{"start":9000,"value":"b"}]}"#.utf8))
        XCTAssertEqual(PlayerController.words(l, end: 30), [1, 3, 9, 14])
    }

    // MARK: Zubringer

    /// Ohne Einstellungen: zwei Titel lückenlos und bit-genau hintereinander
    func testEngineIsGaplessAndBitExact() async throws {
        let a = try write(Self.noise(100_001, seed: 1), rate: 48000), b = try write(Self.noise(70_003, seed: 2), rate: 48000)
        let sink = RecordingSink(rate: 48000)
        let engine = PlaybackEngine(sink: sink)
        engine.load(url: a, token: 1, autoplay: false)
        engine.setNext(url: b, token: 2)
        try await Task.sleep(for: .milliseconds(300))
        let out = sink.samples
        XCTAssertEqual(out.map(\.bitPattern), (try read(a, rate: 48000) + read(b, rate: 48000)).map(\.bitPattern))
    }

    func testOwnStartEndAndGain() async throws {
        let x = Self.noise(48000 * 4, seed: 5)
        let a = try write(x, rate: 48000)
        let ref = try read(a, rate: 48000)
        let sink = RecordingSink(rate: 48000)
        let engine = PlaybackEngine(sink: sink)
        engine.load(.init(source: .file(a), token: 1, start: 1, end: 2.5, gain: 0.5), autoplay: false)
        engine.setNext(.init(source: .file(a), token: 2, start: 3))
        try await Task.sleep(for: .milliseconds(300))
        let want = ref[48000..<120000].map { $0 * 0.5 } + ref[144000...]
        XCTAssertEqual(sink.samples, want)
        // Hinter das eigene Ende springen: spielt bis zum Schluss
        engine.seek(to: 3)
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(sink.samples.count, 96000)
    }

    /// Folgetitel austauschen, obwohl der alte schon eingeplant ist
    func testReplacingScheduledNext() async throws {
        let a = try write(Self.noise(48000 * 3, seed: 1), rate: 48000), b = try write(Self.noise(48000, seed: 2), rate: 48000)
        let c = try write(Self.noise(48000, seed: 9), rate: 48000)
        let sink = RecordingSink(rate: 48000)
        let engine = PlaybackEngine(sink: sink)
        engine.load(url: a, token: 1, autoplay: false)
        engine.setNext(url: b, token: 2)
        try await Task.sleep(for: .milliseconds(200))
        engine.setNext(url: c, token: 3)
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(sink.samples, try read(a, rate: 48000) + read(c, rate: 48000))
        // Springen behält den Folgetitel
        engine.seek(to: 2)
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(sink.samples.count, 96000)
    }

    func testGainGlidesWithoutJump() async throws {
        let a = try write([Float](repeating: 0.25, count: 48000 * 30), rate: 48000)
        let sink = RecordingSink(rate: 48000, speed: 20)
        let engine = PlaybackEngine(sink: sink)
        engine.load(.init(source: .file(a), token: 1, gain: 0.5), autoplay: true)
        try await Task.sleep(for: .milliseconds(100))
        engine.setGain(1, token: 1, glide: true)
        await run(engine, until: "Ende")
        XCTAssertFalse(engine.isPlaying)
    }

    private func transitionCheck(rateA: Double, rateB: Double, autoMix: Bool, format: String = "wav") async throws {
        let rate = 48000.0
        var a = try write(Self.song(bpm: 120, seconds: 60, rate: rateA, root: 220, seed: 11), rate: rateA, bits: 16, name: "A")
        var b = try write(Self.song(bpm: 124, seconds: 60, rate: rateB, root: 246.9, seed: 12), rate: rateB, bits: 16, name: "B")
        #if os(macOS)
        if format != "wav" {
            func encode(_ u: URL) throws -> URL {
                let o = u.deletingPathExtension().appendingPathExtension(format)
                let p = Process()
                p.executableURL = URL(filePath: "/usr/bin/afconvert")
                p.arguments = format == "m4a" ? ["-f", "m4af", "-d", "aac", "-b", "192000", u.path, o.path] : ["-f", "flac", "-d", "flac", u.path, o.path]
                try p.run(); p.waitUntilExit()
                return o
            }
            a = try encode(a); b = try encode(b)
        }
        #endif
        let first = try XCTUnwrap(TrackAnalyzer.measure(a)), second = try XCTUnwrap(TrackAnalyzer.measure(b))
        let sink = RecordingSink(rate: rate, speed: 40)
        let engine = PlaybackEngine(sink: sink)
        let job = MixJob(a: a, b: b, format: engine.format, from: 1, to: 2, first: first.shape, second: second.shape,
                         gainA: 1, gainB: 1, earliest: 15, autoMix: autoMix, seconds: 5)
        let t = try XCTUnwrap(job.run())
        print("Übergang \(rateA)→\(rateB) \(format): Stil \(t.plan.style.rawValue), ab \(t.plan.leaves) s, \(t.plan.length) s, Takt \(first.shape.bpm)/\(second.shape.bpm)")
        engine.load(url: a, token: 1, autoplay: false)
        engine.setNext(url: b, token: 2)
        let accepted = expectation(description: "angenommen")
        engine.setTransition(t) { XCTAssertTrue($0); accepted.fulfill() }
        await fulfillment(of: [accepted], timeout: 5)
        var started: Double?
        engine.onTrackStarted = { XCTAssertEqual($0, 2); started = engine.currentTime }
        engine.play()
        let ended = expectation(description: "Ende")
        var out: [Float] = []
        let poll = Task { while !Task.isCancelled { let s = sink.samples; if s.count >= out.count { out = s }; try? await Task.sleep(for: .milliseconds(20)) } }
        engine.onQueueEnded = { _ in ended.fulfill() }
        await fulfillment(of: [ended], timeout: 20)
        poll.cancel()
        let ra = try read(a, rate: rate), rb = try read(b, rate: rate)
        let leave = Int((t.plan.leaves * rate).rounded())
        // Davor A unverändert, dann der Übergang, dann B ab der vereinbarten Stelle – ohne Lücke
        XCTAssertEqual(Array(out[0..<leave]), Array(ra[0..<leave]))
        let mix = Array(UnsafeBufferPointer(start: t.buffer.floatChannelData![0], count: Int(t.buffer.frameLength)))
        XCTAssertEqual(Array(out[leave..<(leave + mix.count)]), mix)
        let rest = Array(out[(leave + mix.count)...]), wanted = Array(rb[Int(t.nextFrame)...])
        XCTAssertLessThanOrEqual(abs(rest.count - wanted.count), 16)
        let worst = zip(rest, wanted).map { abs($0 - $1) }.max() ?? 1
        print("  B nach dem Übergang: größte Abweichung \(worst); Position beim Wechsel \(started ?? -1) (Soll \(t.plan.next(at: t.plan.swap)))")
        XCTAssertLessThan(worst, 2e-4)
        // Naht: der Übergang endet genau in B
        let end = mix.count - 1
        XCTAssertEqual(mix[end], rb[Int(t.nextFrame) - 1], accuracy: 0.02)
        XCTAssertEqual(try XCTUnwrap(started), t.plan.next(at: t.plan.swap), accuracy: 3)
        XCTAssertLessThanOrEqual(mix.map(abs).max()!, 1)
    }

    func testCrossfadeSameRate() async throws { try await transitionCheck(rateA: 48000, rateB: 48000, autoMix: false) }
    func testAutoMixSameRate() async throws { try await transitionCheck(rateA: 48000, rateB: 48000, autoMix: true) }
    func testAutoMixResampled() async throws { try await transitionCheck(rateA: 44100, rateB: 96000, autoMix: true) }
    func testCrossfadeResampled() async throws { try await transitionCheck(rateA: 44100, rateB: 44100, autoMix: false) }
    #if os(macOS)
    func testAutoMixAAC() async throws { try await transitionCheck(rateA: 44100, rateB: 44100, autoMix: true, format: "m4a") }
    func testAutoMixFLAC() async throws { try await transitionCheck(rateA: 44100, rateB: 48000, autoMix: true, format: "flac") }
    #endif

    /// Tempo über die echte Engine: Position läuft im selben Tempo mit
    func testPositionFollowsSpeed() async throws {
        #if os(iOS)
        try AVAudioSession.sharedInstance().setCategory(.playback)
        try AVAudioSession.sharedInstance().setActive(true)
        #endif
        let a = try write(Self.noise(48000 * 20, seed: 1).map { $0 * 0.01 }, rate: 48000)
        let engine = PlaybackEngine()
        engine.chain.apply(speed: 1.5, keepPitch: false)
        engine.load(url: a, token: 1, autoplay: true)
        try await Task.sleep(for: .milliseconds(700))
        let t0 = engine.currentTime, d0 = Date()
        try await Task.sleep(for: .seconds(2))
        let pace = (engine.currentTime - t0) / Date().timeIntervalSince(d0)
        print("Tempo 1,5: Position läuft mit \(pace)")
        XCTAssertEqual(pace, 1.5, accuracy: 0.08)
        engine.stop()
    }

    // MARK: Warteliste, automatisch weiterspielen

    func testContinuation() {
        func s(_ i: String, _ t: Int, _ a: String = "x") -> Song { Song(id: i, title: i, albumId: a, track: t) }
        XCTAssertTrue(PlayerController.continues(s("1", 1), s("2", 2)))
        XCTAssertFalse(PlayerController.continues(s("1", 1), s("3", 3)))
        XCTAssertFalse(PlayerController.continues(s("1", 1), s("2", 2, "y")))
        var q = PlayQueue()
        q.play([s("1", 1), s("2", 2)], startAt: 1, name: "A")
        XCTAssertNil(q.peekNext())
        q.continueWith([s("7", 7), s("8", 8)], name: "Ähnliche Titel")
        XCTAssertEqual(q.peekNext()?.song.id, "7")
        XCTAssertEqual(q.sourceName, "Ähnliche Titel")
        q.playNext([s("5", 5)])
        XCTAssertEqual(q.songs.map(\.id), ["2", "5", "7", "8"])
    }

    // MARK: Direkte Ausgabe

    #if os(macOS)
    /// Ohne echtes Gerät: 24-Bit-Titel verschiedener Raten kommen bit-genau an, die „Karte“ wird je Rate neu geöffnet
    func testDirectOutputIsBitExactAndSwitchesRate() async throws {
        let a = try write(Self.noise(44100 * 2, seed: 1), rate: 44100), b = try write(Self.noise(96000, seed: 2), rate: 96000)
        final class Card: @unchecked Sendable {
            let lock = NSLock()
            var opened: [Double] = []
            var data: [[Float]] = []
            var timers: [DispatchSourceTimer] = []
            func open(_ rate: Double) -> HTExclusiveOutput {
                let o = HTExclusiveOutput(forTestingWithRate: rate)
                lock.withLock { opened.append(rate); data.append([]) }
                let i = lock.withLock { data.count - 1 }
                let t = DispatchSource.makeTimerSource(queue: DispatchQueue(label: "card"))
                t.schedule(deadline: .now(), repeating: .milliseconds(5))
                t.setEventHandler { [weak o, weak self] in
                    guard let o, let self, o.running else { return }
                    let n = Int(rate * 0.02)
                    let before = o.playedFrames
                    var buf = [Float](repeating: 0, count: n * 2)
                    o.render(into: &buf, frames: n, channels: 2)
                    let got = Int(o.playedFrames - before)
                    self.lock.withLock { self.data[i] += stride(from: 0, to: got * 2, by: 2).map { buf[$0] } }
                }
                t.resume()
                timers.append(t)
                return o
            }
        }
        let card = Card()
        let engine = PlaybackEngine()
        engine.directRate = { _, r in r }
        engine.openDirect = { _, r, _ in card.open(r) }
        var outputs: [PlaybackEngine.Output] = [], started: [Int] = []
        engine.onOutput = { if let o = $0 { outputs.append(o) } }
        engine.onTrackStarted = { started.append($0) }
        engine.setDirect(99)
        engine.load(url: a, token: 1, autoplay: true)
        engine.setNext(url: b, token: 2)
        let ended = expectation(description: "Ende")
        engine.onQueueEnded = { XCTAssertEqual($0, 2); ended.fulfill() }
        await fulfillment(of: [ended], timeout: 10)
        XCTAssertEqual(card.opened, [44100, 96000])
        XCTAssertEqual(started, [2])
        for (i, (u, r)) in [(a, 44100.0), (b, 96000.0)].enumerated() {
            let want = try read(u, rate: r)
            XCTAssertEqual(card.data[i].count, want.count)
            XCTAssertEqual(card.data[i].map(\.bitPattern), want.map(\.bitPattern))
        }
        XCTAssertTrue(outputs.last?.exact ?? false)
        engine.setDirect(nil)
        engine.stop()
    }
    #endif
}
