import Foundation

/// Tempo und Hall – für alle Titel oder für einen
struct SoundEffect: Codable, Hashable, Sendable {
    /// 1 = wie aufgenommen; die Tonhöhe geht mit (außer „Tonhöhe beibehalten“)
    var speed: Double = 1
    /// 0 = kein Hall … 1 = Kathedrale
    var reverb: Double = 0

    static let speeds = 0.5...1.5
    static let plain = SoundEffect()
    var isPlain: Bool { self == .plain }
    var sane: SoundEffect {
        SoundEffect(speed: speed.isFinite ? min(max(speed, 0.5), 1.5) : 1, reverb: reverb.isFinite ? min(max(reverb, 0), 1) : 0)
    }
}

struct SavedEffect: Codable, Hashable, Identifiable, Sendable {
    var id = UUID()
    var name: String
    var effect: SoundEffect
    static let most = 12

    /// Mitgelieferte Mischungen
    static let builtIn: [(name: LocalizedStringResource, effect: SoundEffect)] = [
        ("Slowed + Reverb", .init(speed: 0.85, reverb: 0.4)),
        ("Verlangsamt", .init(speed: 0.88)),
        ("Sped up", .init(speed: 1.2)),
        ("Nightcore", .init(speed: 1.3, reverb: 0.1)),
        ("Konzertsaal", .init(reverb: 0.45)),
    ]
}

/// Welcher Equalizer für einen Titel gilt
enum EqChoice: Codable, Hashable, Sendable {
    case off
    case preset(String)
    case profile(UUID)
}

/// Eigene Einstellungen eines Titels
struct SongRule: Codable, Hashable, Sendable {
    /// −100…100 %
    var volume = 0
    var eq: EqChoice?
    var effect: SoundEffect?
    var start: Double?
    var end: Double?

    var isPlain: Bool { self == SongRule() }
    var gain: Float { max(0.001, 1 + Float(min(max(volume, -100), 100)) / 100) }
}

enum SongTransition: String, Codable, CaseIterable, Sendable { case off, crossfade, autoMix }

enum MixLength: String, Codable, CaseIterable, Sendable {
    case short, medium, long
    var native: HTMixLength { switch self { case .short: .short; case .medium: .medium; case .long: .long } }
}

/// Alle Klang-Einstellungen. Ab Werk ist alles aus: Die Musik läuft dann unverändert durch.
struct SoundSettings: Codable, Equatable, Sendable {
    enum Mode: String, Codable, Sendable { case bands, points }

    var eqOn = false
    var mode = Mode.bands
    var bands = EqPreset.flat
    var points: [EqPoint] = []
    /// Name des geladenen Profils (nur Anzeige)
    var profileName: String?
    var preamp: Float = 0
    /// Nicht übersteuern: um die höchste Anhebung leiser
    var fit = true
    var profiles: [EqProfile] = []

    /// Gleiche Lautstärke für alle Titel
    var level = false

    var effect = SoundEffect.plain
    var keepPitch = false
    var effects: [SavedEffect] = []

    var transition = SongTransition.off
    var crossfadeSeconds = 6.0
    var mixLength = MixLength.medium

    var autoplay = false

    /// Eigene Einstellungen je Titel-Kennung
    var rules: [String: SongRule] = [:]

    /// Nur Mac: direkt an die Soundkarte
    var exclusive = false

    static let crossfadeRange = 1.0...12.0

    init() {}

    /// Fehlende oder unlesbare Felder behalten den Werkswert (ältere/neuere Fassungen)
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        func v<T: Decodable>(_ key: CodingKeys, _ usual: T) -> T { (try? c.decodeIfPresent(T.self, forKey: key)) ?? usual }
        eqOn = v(.eqOn, eqOn); mode = v(.mode, mode); bands = v(.bands, bands)
        if bands.count != 10 { bands = EqPreset.flat }
        points = Array(v(.points, points).map(\.sane).prefix(EqPoint.most))
        profileName = v(.profileName, nil as String?)
        preamp = EqPoint.within(v(.preamp, preamp), EqPoint.gains, 0)
        fit = v(.fit, fit); profiles = v(.profiles, profiles)
        level = v(.level, level)
        effect = v(.effect, effect).sane
        keepPitch = v(.keepPitch, keepPitch); effects = v(.effects, effects)
        transition = v(.transition, transition)
        crossfadeSeconds = min(max(v(.crossfadeSeconds, crossfadeSeconds), 1), 12)
        mixLength = v(.mixLength, mixLength)
        autoplay = v(.autoplay, autoplay); rules = v(.rules, rules); exclusive = v(.exclusive, exclusive)
    }

    // MARK: Abgeleitet

    /// Passende Voreinstellung zu den Reglern (nil = eigene Stellung)
    var preset: EqPreset? { EqPreset.all.first { $0.bands == bands } }

    func rule(for id: String?) -> SongRule { id.flatMap { rules[$0] } ?? SongRule() }

    /// Allgemeine Kurve des Equalizers (ohne Rücksicht auf An/Aus)
    func generalCurve(rate: Double) -> EqCurve {
        switch mode {
        case .bands: EqCurve(points: EqCurve.bands(bands, rate: rate), preamp: preamp, fit: fit, rate: rate)
        case .points: EqCurve(points: points.map(\.native), preamp: preamp, fit: fit, rate: rate)
        }
    }

    /// Was für diesen Titel gilt
    func curve(for id: String?, rate: Double) -> EqCurve {
        switch rule(for: id).eq {
        case .off: return .plain
        case .preset(let name):
            guard let p = EqPreset.named(name) else { break }
            return EqCurve(points: EqCurve.bands(p.bands, rate: rate), fit: fit, rate: rate)
        case .profile(let pid):
            guard let p = profiles.first(where: { $0.id == pid }) else { break }
            return EqCurve(points: p.points.map(\.native), preamp: p.preamp, fit: fit && p.preamp == 0, rate: rate)
        case nil: break
        }
        return eqOn ? generalCurve(rate: rate) : .plain
    }

    func effect(for id: String?) -> SoundEffect { (rule(for: id).effect ?? effect).sane }

    /// Alles steht auf „unverändert“ (für die Anzeige „Original“)
    var isPlain: Bool { !eqOn && !level && effect.isPlain && transition == .off }
}
