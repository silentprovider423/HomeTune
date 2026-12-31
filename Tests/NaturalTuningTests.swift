import XCTest
import AVFoundation
import Accelerate
#if os(iOS)
@testable import HomeTune
#endif

/// Natürliche Stimmung (wie ein Tonband): richtige Tonhöhe, sauber, Tempo im selben Verhältnis, ohne Knacken umschaltbar.
final class NaturalTuningTests: XCTestCase {
    private let h = TuningTests()

    /// Genauer als das Spektrum: Frequenz aus der Phasendrehung, Störabstand gegen den angepassten Sinus.
    private func fit(_ x: ArraySlice<Float>, near f: Double) -> (freq: Double, snr: Double) {
        let y = x.map(Double.init), rate = h.rate
        func phase(_ s: Int, _ n: Int, _ f: Double) -> (re: Double, im: Double) {
            var re = 0.0, im = 0.0
            for i in 0..<n {
                let w = 0.5 - 0.5 * cos(2 * .pi * Double(i) / Double(n)), p = 2 * .pi * f * Double(s + i) / rate
                re += y[s + i] * w * cos(p); im -= y[s + i] * w * sin(p)
            }
            return (re, im)
        }
        var freq = f
        let n = y.count / 2
        for hop in [480, n] {   // erst eindeutig, dann fein
            let a = phase(0, n, freq), b = phase(hop, n, freq)
            var d = atan2(b.im, b.re) - atan2(a.im, a.re)
            d -= 2 * .pi * (d / (2 * .pi)).rounded()
            freq += d / (2 * .pi * Double(hop) / rate)
        }
        // Kleinste Quadrate: a·cos + b·sin
        var cc = 0.0, ss = 0.0, cs = 0.0, yc = 0.0, ys = 0.0
        for i in 0..<y.count {
            let p = 2 * .pi * freq * Double(i) / rate, c = cos(p), s = sin(p)
            cc += c * c; ss += s * s; cs += c * s; yc += y[i] * c; ys += y[i] * s
        }
        let det = cc * ss - cs * cs, a = (yc * ss - ys * cs) / det, b = (ys * cc - yc * cs) / det
        var signal = 0.0, rest = 0.0
        for i in 0..<y.count {
            let p = 2 * .pi * freq * Double(i) / rate, v = a * cos(p) + b * sin(p)
            signal += v * v; rest += (y[i] - v) * (y[i] - v)
        }
        return (freq, 10 * log10(signal / max(rest, 1e-30)))
    }

    func testPitchAndPurity() throws {
        for tuning in [Tuning.hz432, .hz528] {
            for f in [55.0, 440, 1000, 4000, 10000, 15000, 18000] {
                for chunk in f == 440 ? [333, 512, 4096] : [4096] {
                    let chain = PitchChain(tuning: tuning, natural: true)
                    let out = try h.render(h.sine([f], seconds: 3), seconds: 2, chain: chain, chunk: chunk)[0]
                    let want = f * tuning.ratio, m = fit(out[48000..<96000], near: want)
                    print("Natürlich \(tuning.rawValue), Block \(chunk): \(f) Hz → \(String(format: "%.4f", m.freq)) Hz (Soll \(String(format: "%.4f", want))), Störabstand \(h.f1(m.snr)) dB")
                    XCTAssertEqual(m.freq, want, accuracy: 0.01)
                    XCTAssertGreaterThan(m.snr, 80)
                    XCTAssertFalse(chain.shifter.processingActive, "keine Zeitdehnung")
                }
            }
        }
    }

    /// Ein Tonstoß von 2 s wird bei 432 Hz 2,037 s lang; mit „Tempo beibehalten“ bleibt er 2 s.
    func testTempoFollowsPitch() throws {
        for (natural, want) in [(true, 2 * 440.0 / 432), (false, 2)] {
            let input = h.sine([440], seconds: 5)
            for ch in 0..<2 { for i in 0..<Int(input.frameLength) where i < 48000 || i >= 144_000 { input.floatChannelData![ch][i] = 0 } }
            let chain = PitchChain(tuning: .hz432, natural: natural)
            let out = try h.render(input, seconds: 4, chain: chain)[0]
            let on = out.firstIndex { abs($0) > 0.1 }!, off = out.lastIndex { abs($0) > 0.1 }!
            let length = Double(off - on) / h.rate
            print("Länge \(natural ? "natürlich" : "Tempo beibehalten"): 2 s → \(h.f3(length)) s (Soll \(h.f3(want)))")
            XCTAssertEqual(length, want, accuracy: natural ? 0.002 : 0.03)
            XCTAssertEqual(chain.rate, natural ? 432.0 / 440 : 1, accuracy: 1e-12)
        }
    }

    /// Zusammen mit „Tempo und Hall“: Beides multipliziert sich, „Tonhöhe beibehalten“ gilt nur fürs Tempo.
    func testTogetherWithSpeed() throws {
        for (speed, keep, want) in [(0.8, false, 345.6), (1.25, true, 432)] {
            let chain = PitchChain(tuning: .hz432, natural: true)
            chain.apply(speed: speed, keepPitch: keep)
            XCTAssertEqual(chain.rate, speed * 432 / 440, accuracy: 1e-12)
            let m = fit(try h.render(h.sine([440], seconds: 4), seconds: 2.5, chain: chain)[0][60000..<108_000], near: want)
            print("Natürlich 432 mit Tempo \(speed), Tonhöhe halten \(keep): \(h.f3(m.freq)) Hz (Soll \(want))")
            XCTAssertEqual(m.freq, want, accuracy: 0.1)
        }
    }

    /// Alle Wechsel mitten im Ton: kein Loch, kein Knacken, danach die richtige Frequenz; zurück bei 440 wieder bit-genau.
    func testLiveSwitch() throws {
        let plan: [(tuning: Tuning, natural: Bool, want: Double)] = [
            (.hz440, true, 440), (.hz432, true, 432), (.hz528, true, 444), (.hz440, true, 440),
            (.hz432, true, 432), (.hz432, false, 432), (.hz432, true, 432), (.hz440, true, 440)]
        let seg = 1.2, input = h.sine([440], seconds: 11, amp: 0.4)
        let chain = PitchChain(tuning: .hz440, natural: true)
        var at = 0
        let out = try h.render(input, seconds: seg * Double(plan.count), chain: chain, chunk: 480) { t in
            let k = Int((t + 1e-6) / seg)
            guard k != at, k < plan.count else { return }
            at = k
            chain.apply(natural: plan[k].natural); chain.apply(plan[k].tuning)
        }[0]
        let step: Float = 0.4 * 2 * .pi * 444 / 48000
        var worst: Float = 0, low = [Float](repeating: .infinity, count: plan.count), high: Float = 0
        for i in 9600..<out.count { worst = max(worst, abs(out[i] - out[i - 1])) }
        for i in stride(from: 9600, to: out.count - 480, by: 240) {
            let r = vDSP.rootMeanSquare(out[i..<i + 480]) / (0.4 / Float(2).squareRoot()); high = max(high, r)
            let k = min(plan.count - 1, Int(Double(i) / h.rate / seg)); low[k] = min(low[k], r)
        }
        print("Umschalten natürlich: Pegel \(low)…\(high), größter Sprung \(worst / step) × normal")
        for (k, p) in plan.enumerated() {
            let end = Int(seg * Double(k + 1) * h.rate)
            let m = fit(out[end - 24000..<end], near: p.want)
            print("  \(k + 1): \(p.tuning.rawValue) \(p.natural ? "natürlich" : "Zeitdehnung") → \(h.f3(m.freq)) Hz")
            XCTAssertEqual(m.freq, p.want, accuracy: 0.05)
        }
        XCTAssertLessThan(worst / step, 1.3, "kein Knacken")
        for (k, l) in low.enumerated() {
            // Von und zur Zeitdehnung wird überblendet; ein reiner Ton löscht sich dabei teils aus (Musik nicht)
            let stretch = (max(0, k - 1)...k).contains { !plan[$0].natural }
            XCTAssertGreaterThan(l, stretch ? 0.4 : 0.98, "keine Lücke (\(k + 1))")
        }
        XCTAssertLessThan(high, 1.4)
    }

    #if os(macOS)
    /// Echte Musik (nur mit TUNING_IN/TUNING_OUT, rohe Stereo-Samples 48 kHz): durch die Kette der App für den Vergleich außen.
    func testRenderFiles() throws {
        let env = ProcessInfo.processInfo.environment
        guard let source = env["TUNING_IN"], let target = env["TUNING_OUT"] else { throw XCTSkip("nur für den Vergleich mit echter Musik") }
        for name in try FileManager.default.contentsOfDirectory(atPath: source) where name.hasSuffix(".f32") {
            let raw = try Data(contentsOf: URL(fileURLWithPath: source + "/" + name))
            let input = h.sine([], seconds: Double(raw.count / 8) / h.rate)
            raw.withUnsafeBytes { p in
                let f = p.bindMemory(to: Float.self)
                for i in 0..<Int(input.frameLength) { input.floatChannelData![0][i] = f[i * 2]; input.floatChannelData![1][i] = f[i * 2 + 1] }
            }
            for natural in [true, false] {
                let out = try h.render(input, seconds: Double(input.frameLength) / h.rate, chain: PitchChain(tuning: .hz432, natural: natural))[0]
                try out.withUnsafeBytes { Data($0) }.write(to: URL(fileURLWithPath: "\(target)/\(name).\(natural ? "natural" : "stretch")"))
            }
        }
    }
    #endif
}
