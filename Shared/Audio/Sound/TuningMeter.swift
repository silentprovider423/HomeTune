import AVFoundation
import Accelerate

/// Misst, wie eine Aufnahme gestimmt ist: Abweichung von A4 = 440 Hz in Cent. Damit landet jeder Titel genau auf der
/// gewählten Stimmung, auch wenn er nicht bei 440 Hz aufgenommen wurde.
///
/// Zwei Ausschnitte zu 25 s werden getrennt gemessen: Töne aus dem Spektrum, Abstand zum nächsten Halbton, häufigster
/// Wert. Nur wenn beide übereinstimmen und der Wert deutlich herausragt, gilt er – sonst (Sprache, Schlagzeug,
/// Vierteltöne) bleibt es bei der Annahme 440 Hz.
actor TuningMeter {
    static let shared = TuningMeter()

    struct Reading: Codable, Equatable, Sendable {
        /// Abweichung von 440 Hz in Cent (−50 … 50); nil = nicht sicher messbar
        var cents: Double?
        var a4: Double? { cents.map { 440 * pow(2, $0 / 1200) } }
    }

    private let file: URL
    private var known: [String: Reading]?
    private var running: [String: Task<Reading?, Never>] = [:]
    private var saving: Task<Void, Never>?

    init(file: URL = AppPaths.applicationSupport.appending(path: "tuning.json")) { self.file = file }

    private func load() -> [String: Reading] {
        if let known { return known }
        let k = (try? Data(contentsOf: file)).flatMap { try? JSONDecoder().decode([String: Reading].self, from: $0) } ?? [:]
        known = k
        return k
    }

    func reading(_ id: String) -> Reading? { load()[id] }

    /// Vollständige Datei messen (nil = unlesbar)
    func measure(_ id: String, url: URL) async -> Reading? {
        if let r = load()[id] { return r }
        if let t = running[id] { return await t.value }
        let t = Task.detached(priority: .utility) { Self.measure(url) }
        running[id] = t
        let r = await t.value
        running[id] = nil
        guard let r else { return nil }
        known?[id] = r
        saving?.cancel()
        saving = Task {
            try? await Task.sleep(for: .seconds(2))
            if !Task.isCancelled { write() }
        }
        return r
    }

    private func write() {
        guard let known, let d = try? JSONEncoder().encode(known) else { return }
        try? FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? d.write(to: file, options: .atomic)
    }

    // MARK: Messung

    static let rate = 48000.0
    private static let size = 32768

    /// Töne eines Ausschnitts, aufgeteilt nach Abstand zum nächsten Halbton (400 Fächer zu 0,25 Cent)
    struct Histogram {
        var bins = [Double](repeating: 0, count: 400)
        var count = 0
        static func + (a: Histogram, b: Histogram) -> Histogram {
            Histogram(bins: zip(a.bins, b.bins).map(+), count: a.count + b.count)
        }

        /// Häufigster Wert, wie weit er herausragt (1 = gar nicht) und der stärkste andere im Verhältnis dazu
        var peak: (cents: Double, clarity: Double, rival: Double)? {
            guard count >= 100 else { return nil }
            var s = [Double](repeating: 0, count: 400)
            for d in -80...80 {
                let x = Double(d) * 0.25 / 5
                let weight: Double = exp(-0.5 * x * x)
                for i in 0..<400 { s[i] += bins[(i + d + 400) % 400] * weight }
            }
            var k = 0
            for i in 1..<400 where s[i] > s[k] { k = i }
            let mean: Double = s.reduce(0, +) / 400
            guard mean > 0 else { return nil }
            let l: Double = s[(k + 399) % 400], c: Double = s[k], r: Double = s[(k + 1) % 400]
            let bend: Double = l - 2 * c + r
            var rival = 0.0
            for i in 0..<400 where s[i] >= s[(i + 399) % 400] && s[i] > s[(i + 1) % 400] {
                let d = min((i - k + 400) % 400, (k - i + 400) % 400)
                if d >= 48 { rival = max(rival, s[i] / c) }
            }
            let fine: Double = bend == 0 ? 0 : 0.5 * (l - r) / bend
            let cents: Double = (Double(k) + fine + 0.5) * 0.25 - 50
            return (TuningMeter.wrap(cents), c / mean, rival)
        }
    }

    /// Auf −50 … 50 Cent (ein Halbton weiter ist dieselbe Stimmung)
    static func wrap(_ c: Double) -> Double { c - 100 * (c / 100).rounded() }

    static func measure(_ url: URL) -> Reading? {
        guard let format = AVAudioFormat(standardFormatWithSampleRate: rate, channels: 2),
              let length = (try? TrackDecoder(url: url, outFormat: format))?.duration, length > 0 else { return nil }
        let part = min(25, length / 2)
        let starts = length < 60 ? [0, length / 2] : [length * 0.25, length * 0.6]
        var halves: [Histogram] = []
        for s in starts {
            guard let h = histogram(url, from: s, seconds: part, format: format) else { return nil }
            halves.append(h)
        }
        return judge(halves[0], halves[1])
    }

    static func judge(_ a: Histogram, _ b: Histogram) -> Reading {
        guard let x = a.peak, let y = b.peak, let all = (a + b).peak,
              abs(wrap(x.cents - y.cents)) < 4, all.clarity >= 2.5, all.rival < 0.8 else { return Reading(cents: nil) }
        return Reading(cents: all.cents)
    }

    private static func histogram(_ url: URL, from: Double, seconds: Double, format: AVAudioFormat) -> Histogram? {
        guard let d = try? TrackDecoder(url: url, outFormat: format, startAt: from) else { return nil }
        let want = Int(seconds * rate)
        var x: [Float] = []
        x.reserveCapacity(want + 16384)
        while x.count < want, !Task.isCancelled, let b = d.read(frames: 16384), b.frameLength > 0 {
            let n = Int(b.frameLength), p = b.floatChannelData!
            x.append(contentsOf: vDSP.multiply(0.5, vDSP.add(UnsafeBufferPointer(start: p[0], count: n), UnsafeBufferPointer(start: p[1], count: n))))
        }
        return Task.isCancelled ? nil : histogram(x)
    }

    static func histogram(_ x: [Float]) -> Histogram {
        var out = Histogram()
        let n = size, hz = rate / Double(n), lo = Int(110 / hz), hi = Int(2000 / hz), near = 30
        guard x.count >= n, let dft = vDSP.DFT(count: n, direction: .forward, transformType: .complexComplex, ofType: Float.self) else { return out }
        let window = vDSP.window(ofType: Float.self, usingSequence: .hanningDenormalized, count: n, isHalfWindow: false)
        let zeros = [Float](repeating: 0, count: n)
        var re = zeros, im = zeros
        for start in stride(from: 0, through: x.count - n, by: n / 2) {
            dft.transform(inputReal: vDSP.multiply(x[start..<start + n], window), inputImaginary: zeros, outputReal: &re, outputImaginary: &im)
            let m = (lo - near - 1...hi + near + 1).map { Double((re[$0] * re[$0] + im[$0] * im[$0]).squareRoot()) }
            let first = near + 1, last = m.count - near - 2
            let top = m[first...last].max()!
            guard top > 2e-3 else { continue }
            // Laufender Mittelwert der Umgebung: nur deutliche Töne zählen
            var sum = m[0...2 * near].reduce(0, +)
            var found: [(cents: Double, weight: Double)] = []
            for i in first...last {
                sum += m[i + near] - m[i - near - 1]
                let c = m[i]
                guard c > m[i - 1], c >= m[i + 1], c > top * 0.03, c > 4 * sum / Double(2 * near + 1) else { continue }
                let l = log(m[i - 1] + 1e-12), k = log(c), r = log(m[i + 1] + 1e-12)
                let f = (Double(i + lo - near - 1) + 0.5 * (l - r) / (l - 2 * k + r)) * hz
                found.append((1200 * log2(f / 440), c.squareRoot()))
            }
            guard !found.isEmpty else { continue }
            let scale = Double(min(found.count, 6)) / found.reduce(0) { $0 + $1.weight }
            for p in found {
                out.bins[min(399, max(0, Int((wrap(p.cents) + 50) * 4)))] += p.weight * scale
            }
            out.count += found.count
        }
        return out
    }
}

extension Tuning {
    static let exactKey = "tuning.exact"
    /// „Jeden Titel genau stimmen“ (Standard: an; wirkt nur bei 432 und 528 Hz)
    static var exact: Bool {
        get { UserDefaults.standard.object(forKey: exactKey) as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: exactKey) }
    }

    /// Verschiebung in Cent für eine Aufnahme, die `offset` Cent neben 440 Hz liegt. Übliche Abweichungen (bis 30 Cent)
    /// werden direkt ausgeglichen; darüber zählt der kürzere Weg, denn einen Halbton weiter liegt dasselbe Raster.
    func shift(offset: Double) -> Double {
        guard !isOriginal else { return 0 }
        let direct = cents - offset
        return abs(offset) <= 30 ? direct : TuningMeter.wrap(direct)
    }
}
