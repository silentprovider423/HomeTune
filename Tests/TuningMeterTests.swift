import XCTest
import AVFoundation
#if os(iOS)
@testable import HomeTune
#endif

/// Stimmung einer Aufnahme messen und jeden Titel genau auf 432/528 bringen.
final class TuningMeterTests: XCTestCase {
    /// Akkordfolge mit Obertönen, `cents` neben 440 Hz
    static func music(cents: Double, seconds: Double = 24, rate: Double = 48000) -> [Float] {
        let a = 440 * pow(2, cents / 1200), chords = [[-12, 0, 4, 7], [-7, 0, 5, 9], [-5, -1, 2, 7], [-12, -3, 0, 4]]
        return (0..<Int(seconds * rate)).map { i in
            let t = Double(i) / rate, c = chords[Int(t) % 4], fade = min(1, min(t.truncatingRemainder(dividingBy: 1), 1 - t.truncatingRemainder(dividingBy: 1)) * 30)
            var v = 0.0
            for s in c { for h in 1...4 { v += sin(2 * .pi * a * pow(2, Double(s) / 12) * Double(h) * t) / Double(h * h) } }
            return Float(v * 0.08 * fade)
        }
    }

    private func write(_ x: [Float], rate: Double = 48000) throws -> URL {
        let url = FileManager.default.temporaryDirectory.appending(path: "stimmung-\(UUID().uuidString).wav")
        let f = AVAudioFormat(standardFormatWithSampleRate: rate, channels: 2)!
        let b = AVAudioPCMBuffer(pcmFormat: f, frameCapacity: AVAudioFrameCount(x.count))!
        b.frameLength = b.frameCapacity
        for ch in 0..<2 { for i in x.indices { b.floatChannelData![ch][i] = x[i] } }
        try AVAudioFile(forWriting: url, settings: f.settings).write(from: b)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }

    func testShift() {
        XCTAssertEqual(Tuning.hz432.shift(offset: 0), Tuning.hz432.cents)
        XCTAssertEqual(Tuning.hz440.shift(offset: 20), 0, "440 Hz bleibt das Original")
        XCTAssertEqual(Tuning.hz432.shift(offset: Tuning.hz432.cents), 0, accuracy: 1e-9, "liegt schon auf 432")
        XCTAssertEqual(Tuning.hz432.shift(offset: 20), Tuning.hz432.cents - 20, accuracy: 1e-9)
        XCTAssertEqual(Tuning.hz432.shift(offset: 45), Tuning.hz432.cents - 45 + 100, accuracy: 1e-9, "kürzerer Weg")
        for o in stride(from: -50.0, through: 50, by: 1) {
            XCTAssertLessThan(abs(Tuning.hz432.shift(offset: o)), 62)
            XCTAssertEqual(TuningMeter.wrap(o + Tuning.hz432.shift(offset: o) - Tuning.hz432.cents), 0, accuracy: 1e-9)
        }
    }

    func testReadsTuning() throws {
        for (c, rate) in [(0.0, 48000.0), (-31.77, 44100), (12, 96000), (7.85, 48000), (-20, 48000)] {
            let r = try XCTUnwrap(TuningMeter.measure(try write(Self.music(cents: c, rate: rate), rate: rate)))
            print("Aufnahme \(c) Cent, \(Int(rate)) Hz → gemessen \(r.cents ?? .nan)")
            XCTAssertEqual(try XCTUnwrap(r.cents), c, accuracy: 0.6)
        }
    }

    func testUnclearStaysUnclear() throws {
        // Rauschen und Vierteltöne haben keine eindeutige Stimmung
        XCTAssertNil(TuningMeter.measure(try write(SoundTests.noise(48000 * 24, seed: 9).map { $0 * 0.3 }))?.cents)
        let mix = zip(Self.music(cents: 0), Self.music(cents: 50)).map { $0 + $1 }
        XCTAssertNil(TuningMeter.measure(try write(mix))?.cents)
    }

    /// Gesamter Weg: Aufnahme bei 443 Hz → gemessen → durch die Kette → A4 liegt bei 432 bzw. 444 Hz
    func testEveryRecordingLandsOnTarget() throws {
        let h = TuningTests()
        for (tuning, natural) in [(Tuning.hz432, true), (.hz432, false), (.hz528, true)] {
            let x = Self.music(cents: 1200 * log2(443.0 / 440)), read = try XCTUnwrap(TuningMeter.measure(try write(x))?.cents)
            let input = h.sine([], seconds: 24)
            for ch in 0..<2 { for i in x.indices { input.floatChannelData![ch][i] = x[i] } }
            let chain = PitchChain(tuning: tuning, natural: natural)
            chain.apply(offset: read)
            let out = try h.render(input, seconds: 22, chain: chain)[0]
            let after = try XCTUnwrap(TuningMeter.measure(try write(out))?.a4)
            let want = TuningMeter.Reading(cents: tuning.cents).a4!
            print("443 Hz → \(tuning.rawValue) \(natural ? "natürlich" : "Zeitdehnung"): A = \(after) Hz (Soll \(want))")
            XCTAssertEqual(after, want, accuracy: 0.15)
        }
    }

    func testRemembers() async throws {
        let file = FileManager.default.temporaryDirectory.appending(path: "tuning-\(UUID().uuidString).json")
        addTeardownBlock { try? FileManager.default.removeItem(at: file) }
        let url = try write(Self.music(cents: 10))
        let first = await TuningMeter(file: file).measure("x", url: url)
        XCTAssertEqual(try XCTUnwrap(first?.cents), 10, accuracy: 0.6)
        let meter = TuningMeter(file: file)
        _ = await meter.measure("y", url: url)
        try await Task.sleep(for: .seconds(2.5))
        let again = await TuningMeter(file: file).reading("y")
        XCTAssertEqual(again, first)
    }

    #if os(macOS)
    /// Nur mit TUNING_LIST (JSON-Liste von Pfaden) und TUNING_OUT: Messwerte der App für den Vergleich außen
    func testMeasureFiles() throws {
        let env = ProcessInfo.processInfo.environment
        guard let list = env["TUNING_LIST"], let target = env["TUNING_OUT"] else { throw XCTSkip("nur für den Vergleich mit echter Musik") }
        let paths = try JSONDecoder().decode([String].self, from: Data(contentsOf: URL(fileURLWithPath: list)))
        let t = Date()
        let out = paths.map { TuningMeter.measure(URL(fileURLWithPath: $0)) ?? TuningMeter.Reading(cents: nil) }
        print("Messzeit je Titel \(Date().timeIntervalSince(t) / Double(paths.count)) s")
        try JSONEncoder().encode(out).write(to: URL(fileURLWithPath: target))
    }

    /// Echte Aufnahmen durch die Kette: vorher gemessen, ausgeglichen, nachher wieder gemessen (Cent neben dem Ziel)
    func testRealSongsLandOnTarget() throws {
        let env = ProcessInfo.processInfo.environment
        guard let list = env["TUNING_CHAIN"] else { throw XCTSkip("nur mit echter Musik") }
        let paths = try JSONDecoder().decode([String].self, from: Data(contentsOf: URL(fileURLWithPath: list)))
        let h = TuningTests(), format = AVAudioFormat(standardFormatWithSampleRate: 48000, channels: 2)!
        for (n, path) in paths.enumerated() {
            let url = URL(fileURLWithPath: path)
            guard let read = TuningMeter.measure(url)?.cents else { continue }
            let length = try TrackDecoder(url: url, outFormat: format).duration
            let decoder = try TrackDecoder(url: url, outFormat: format, startAt: length * 0.25)
            let input = h.sine([], seconds: 26)
            var at = 0
            while at < Int(input.frameLength), let b = decoder.read(frames: 16384), b.frameLength > 0 {
                let c = min(Int(b.frameLength), Int(input.frameLength) - at)
                for ch in 0..<2 { for i in 0..<c { input.floatChannelData![ch][at + i] = b.floatChannelData![ch][i] } }
                at += c
            }
            var off: [Double] = []
            for exact in [false, true] {
                let chain = PitchChain(tuning: .hz432, natural: true)
                if exact { chain.apply(offset: read) }
                let out = try h.render(input, seconds: 24, chain: chain)[0]
                off.append(TuningMeter.histogram(out).peak.map { TuningMeter.wrap($0.cents - Tuning.hz432.cents) } ?? .nan)
            }
            print("ECHT \(n): Aufnahme \(read) → neben 432 vorher \(off[0]), genau \(off[1])")
        }
    }
    #endif
}
