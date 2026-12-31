import Foundation

/// Hält die Klang-Einstellungen, merkt sie sich und meldet Änderungen an den Player.
@MainActor @Observable
final class SoundStore {
    static let key = "sound"
    var settings: SoundSettings {
        didSet {
            guard settings != oldValue else { return }
            save()
            onChange?(oldValue, settings)
        }
    }
    @ObservationIgnored var onChange: ((SoundSettings, SoundSettings) -> Void)?
    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private var saving: Task<Void, Never>?

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        if let d = defaults.data(forKey: Self.key), let s = try? JSONDecoder().decode(SoundSettings.self, from: d) {
            settings = s
        } else {
            settings = SoundSettings()
            // „Automatisch weiterspielen“ gab es am Mac schon vorher
            if defaults.object(forKey: "mac.autoplay") != nil { settings.autoplay = defaults.bool(forKey: "mac.autoplay") }
        }
    }

    /// Beim Ziehen an Reglern kommen viele Änderungen – gebündelt schreiben
    private func save() {
        saving?.cancel()
        saving = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(300))
            if !Task.isCancelled { self?.flush() }
        }
    }

    func flush() {
        if let d = try? JSONEncoder().encode(settings) { defaults.set(d, forKey: Self.key) }
    }

    func setRule(_ rule: SongRule, for id: String) { settings.rules[id] = rule.isPlain ? nil : rule }

    func saveEffect(name: String) {
        let name = name.trimmingCharacters(in: .whitespaces)
        guard !name.isEmpty else { return }
        settings.effects.removeAll { $0.name == name }
        settings.effects.insert(SavedEffect(name: name, effect: settings.effect), at: 0)
        settings.effects = Array(settings.effects.prefix(SavedEffect.most))
    }

    /// Profil übernehmen: merken und als Equalizer einschalten
    func add(_ profile: EqProfile) {
        settings.profiles.removeAll { $0.name == profile.name }
        settings.profiles.insert(profile, at: 0)
        use(profile)
    }

    func use(_ profile: EqProfile) {
        var s = settings
        s.mode = .points
        s.points = profile.points.map { var p = $0; p.id = UUID(); return p }
        s.preamp = profile.preamp
        // Fertige Profile bringen ihre Absenkung mit
        s.fit = profile.preamp == 0
        s.profileName = profile.name
        s.eqOn = true
        settings = s
    }
}
