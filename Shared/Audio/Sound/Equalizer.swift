import Foundation

/// Ein Filter des Equalizers
struct EqPoint: Codable, Hashable, Identifiable, Sendable {
    enum Kind: String, Codable, CaseIterable, Sendable {
        case peak, lowShelf, highShelf, lowPass, highPass, notch
        /// Hebt oder senkt um einen eigenen Betrag
        var hasGain: Bool { self == .peak || self == .lowShelf || self == .highShelf }
        var native: HTFilterKind {
            switch self {
            case .peak: .peak
            case .lowShelf: .lowShelf
            case .highShelf: .highShelf
            case .lowPass: .lowPass
            case .highPass: .highPass
            case .notch: .notch
            }
        }
    }

    var id = UUID()
    var on = true
    var kind = Kind.peak
    var frequency: Float = 1000
    var gain: Float = 0
    var q: Float = 1

    static let frequencies: ClosedRange<Float> = 20...20000
    static let gains: ClosedRange<Float> = -24...24
    static let qs: ClosedRange<Float> = 0.1...20
    static let most = 24

    private enum CodingKeys: CodingKey { case on, kind, frequency, gain, q }

    /// Innerhalb dessen, was hörbar und berechenbar ist
    var sane: EqPoint {
        var p = self
        p.frequency = Self.within(frequency, Self.frequencies, 1000)
        p.gain = Self.within(gain, Self.gains, 0)
        p.q = Self.within(q, Self.qs, 1)
        return p
    }

    static func within(_ v: Float, _ range: ClosedRange<Float>, _ usual: Float) -> Float {
        v.isFinite ? min(max(v, range.lowerBound), range.upperBound) : usual
    }

    var native: HTFilterPoint {
        let p = sane
        return HTFilterPoint(on: ObjCBool(p.on), kind: p.kind.native, frequency: p.frequency, gain: p.gain, q: p.q)
    }

    /// Gleich bis auf die Kennung
    func same(as o: EqPoint) -> Bool { on == o.on && kind == o.kind && frequency == o.frequency && gain == o.gain && q == o.q }
}

/// Filterliste mit Namen, z. B. aus AutoEq, Equalizer APO, Peace oder Room EQ Wizard
struct EqProfile: Codable, Hashable, Identifiable, Sendable {
    var id = UUID()
    var name = ""
    /// Vorverstärkung in dB
    var preamp: Float = 0
    var points: [EqPoint] = []

    /// Liest `Preamp: -6 dB` und `Filter 1: ON PK Fc 105 Hz Gain 5.5 dB Q 0.71`. nil = kein Equalizer-Text.
    /// `skipped` = Zeilen mit etwas, das es hier nicht gibt.
    static func read(_ text: String, name: String = "") -> (profile: EqProfile, skipped: Int)? {
        var profile = EqProfile(name: name)
        var skipped = 0, known = false
        for raw in text.split(whereSeparator: \.isNewline) {
            let line = raw.trimmingCharacters(in: CharacterSet(charactersIn: "\u{feff}").union(.whitespaces))
            if line.isEmpty || line.hasPrefix("#") { continue }
            guard let colon = line.firstIndex(of: ":") else { continue }
            let key = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
            let words = line[line.index(after: colon)...].split(whereSeparator: \.isWhitespace).map(String.init)
            if key == "preamp" {
                if let g = words.first.flatMap(number) { profile.preamp += g; known = true } else { skipped += 1 }
            } else if key.hasPrefix("filter") {
                if words.contains("None") { continue }
                if let p = point(words), profile.points.count < EqPoint.most { profile.points.append(p); known = true } else { skipped += 1 }
            } else {
                skipped += 1
            }
        }
        profile.preamp = EqPoint.within(profile.preamp, EqPoint.gains, 0)
        return known ? (profile, skipped) : nil
    }

    /// Als Text, den die anderen Programme lesen
    var text: String {
        func f(_ v: Float, _ digits: Int) -> String { String(format: "%.\(digits)f", locale: Locale(identifier: "en_US_POSIX"), v) }
        var t = "Preamp: \(f(preamp, 1)) dB\n"
        for (i, p) in points.enumerated() {
            let kind = switch p.kind {
            case .peak: "PK"
            case .lowShelf: "LSC"
            case .highShelf: "HSC"
            case .lowPass: "LPQ"
            case .highPass: "HPQ"
            case .notch: "NO"
            }
            t += "Filter \(i + 1): \(p.on ? "ON" : "OFF") \(kind) Fc \(f(p.frequency, 0)) Hz\(p.kind.hasGain ? " Gain \(f(p.gain, 1)) dB" : "") Q \(f(p.q, 3))\n"
        }
        return t
    }

    /// Mit Komma oder Punkt
    private static func number(_ word: String) -> Float? {
        Float(word.replacingOccurrences(of: ",", with: ".")).flatMap { $0.isFinite ? $0 : nil }
    }

    private static func point(_ words: [String]) -> EqPoint? {
        guard words.count > 1 else { return nil }
        let on: Bool
        switch words[0].lowercased() {
        case "on": on = true
        case "off": on = false
        default: return nil
        }
        let kind: EqPoint.Kind
        switch words[1].uppercased() {
        case "PK", "PEQ", "MODAL": kind = .peak
        case "LS", "LSC", "LSQ": kind = .lowShelf
        case "HS", "HSC", "HSQ": kind = .highShelf
        case "LP", "LPQ": kind = .lowPass
        case "HP", "HPQ": kind = .highPass
        case "NO": kind = .notch
        default: return nil
        }
        func after(_ name: String) -> Float? {
            guard let i = words.firstIndex(where: { $0.caseInsensitiveCompare(name) == .orderedSame }), i + 1 < words.count else { return nil }
            return number(words[i + 1])
        }
        // Breite in Oktaven: „BW Oct 1.0“
        let octaves = after("Oct").flatMap { $0 > 0 ? 1 / (2 * sinh(Float(M_LN2) / 2 * $0)) : nil }
        let usual: Float = switch kind { case .notch: 30; case .peak: 1; default: Float(0.5).squareRoot() }
        guard let frequency = after("Fc") else { return nil }
        var gain: Float = 0
        if kind.hasGain { guard let g = after("Gain") else { return nil }; gain = g }
        return EqPoint(on: on, kind: kind, frequency: frequency, gain: gain, q: after("Q") ?? octaves ?? usual).sane
    }
}

/// Voreinstellungen der zehn Regler (32 Hz … 16 kHz)
struct EqPreset: Identifiable, Hashable, Sendable {
    let id: String
    let name: LocalizedStringResource
    let bands: [Float]

    static func == (a: EqPreset, b: EqPreset) -> Bool { a.id == b.id }
    func hash(into h: inout Hasher) { h.combine(id) }

    static let labels = ["32", "64", "125", "250", "500", "1K", "2K", "4K", "8K", "16K"]
    static let flat = [Float](repeating: 0, count: 10)
    /// So weit reichen die Regler (dB)
    static let range: ClosedRange<Float> = -12...12

    static func named(_ id: String) -> EqPreset? { all.first { $0.id == id } }

    static let all: [EqPreset] = [
        .init(id: "Flat", name: "Linear", bands: flat),
        .init(id: "Acoustic", name: "Akustisch", bands: [5, 4.9, 3.95, 1.05, 2.15, 1.75, 3.5, 4.1, 3.55, 2.15]),
        .init(id: "Bass Booster", name: "Mehr Bass", bands: [5.5, 4.25, 3.5, 2.5, 1.25, 0, 0, 0, 0, 0]),
        .init(id: "Bass Reducer", name: "Weniger Bass", bands: [-5.5, -4.25, -3.5, -2.5, -1.25, 0, 0, 0, 0, 0]),
        .init(id: "Treble Booster", name: "Mehr Höhen", bands: [0, 0, 0, 0, 0, 1.25, 2.5, 3.5, 4.25, 5.5]),
        .init(id: "Treble Reducer", name: "Weniger Höhen", bands: [0, 0, 0, 0, 0, -1.25, -2.5, -3.5, -4.25, -5.5]),
        .init(id: "Vocal Booster", name: "Mehr Gesang", bands: [-1.5, -3, -3, 1.5, 3.75, 3.75, 3, 1.5, 0, -1.5]),
        .init(id: "Spoken Word", name: "Sprache", bands: [-3.46, -0.47, 0, 0.69, 3.46, 4.61, 4.84, 4.28, 2.54, 0]),
        .init(id: "Small Speakers", name: "Kleine Lautsprecher", bands: [5.5, 4.25, 3.5, 2.5, 1.25, 0, -1.25, -2.5, -3.5, -4.25]),
        .init(id: "Loudness", name: "Loudness", bands: [6, 4, 0, 0, -2, 0, -1, -5, 5, 1]),
        .init(id: "Classical", name: "Klassik", bands: [4.75, 3.75, 3, 2.5, -1.5, -1.5, 0, 2.25, 3.25, 3.75]),
        .init(id: "Dance", name: "Dance", bands: [3.57, 6.55, 4.99, 0, 1.92, 3.65, 5.15, 4.54, 3.59, 0]),
        .init(id: "Deep", name: "Deep", bands: [4.95, 3.55, 1.75, 1, 2.85, 2.5, 1.45, -2.15, -3.55, -4.6]),
        .init(id: "Electronic", name: "Electronic", bands: [4.25, 3.8, 1.2, 0, -2.15, 2.25, 0.85, 1.25, 3.95, 4.8]),
        .init(id: "Hip-Hop", name: "Hip-Hop", bands: [5, 4.25, 1.5, 3, -1, -1, 1.5, -0.5, 2, 3]),
        .init(id: "Jazz", name: "Jazz", bands: [4, 3, 1.5, 2.25, -1.5, -1.5, 0, 1.5, 3, 3.75]),
        .init(id: "Latin", name: "Latin", bands: [4.5, 3, 0, 0, -1.5, -1.5, -1.5, 0, 3, 4.5]),
        .init(id: "Lounge", name: "Lounge", bands: [-3, -1.5, -0.5, 1.5, 4, 2.5, 0, -1.5, 2, 1]),
        .init(id: "Piano", name: "Klavier", bands: [3, 2, 0, 2.5, 3, 1.5, 3.5, 4.5, 3, 3.5]),
        .init(id: "Pop", name: "Pop", bands: [-1.5, -1, 0, 2, 4, 4, 2, 0, -1, -1.5]),
        .init(id: "R&B", name: "R&B", bands: [2.62, 6.92, 5.65, 1.33, -2.19, -1.5, 2.32, 2.65, 3, 3.75]),
        .init(id: "Rock", name: "Rock", bands: [5, 4, 3, 1.5, -0.5, -1, 0.5, 2.5, 3.5, 4.5]),
    ]
}

/// Was der Klang-Baustein anwendet: Filter und Verstärkung davor
struct EqCurve: Sendable {
    var points: [HTFilterPoint] = []
    var gain: Float = 0

    static let plain = EqCurve()

    static func bands(_ bands: [Float], rate: Double) -> [HTFilterPoint] {
        var asked = bands.map { EqPoint.within($0, EqPreset.range, 0) }
        asked += [Float](repeating: 0, count: max(0, 10 - asked.count))
        guard asked.contains(where: { $0 != 0 }) else { return [] }
        var out = [HTFilterPoint](repeating: HTFilterPoint(), count: 10)
        HTBandPoints(asked, rate, &out)
        return out
    }

    /// `fit`: so viel leiser, dass die höchste Anhebung nicht übersteuert
    init(points: [HTFilterPoint] = [], preamp: Float = 0, fit: Bool = false, rate: Double = 48000) {
        self.points = Array(points.prefix(EqPoint.most))
        gain = preamp
        if fit, !points.isEmpty { gain -= HTFilterHighest(self.points, self.points.count, rate) }
    }

    /// Kurve in dB (samt Verstärkung) an diesen Frequenzen
    func response(at frequencies: [Float], rate: Double) -> [Float] {
        var out = [Float](repeating: 0, count: frequencies.count)
        HTFilterResponse(points, points.count, rate, frequencies, &out, frequencies.count)
        return out.map { $0 + gain }
    }
}
