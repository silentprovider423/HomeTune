import AVFoundation

/// Stimmung der Wiedergabe (Einstellungen → Stimmung). Musik ist (fast immer) auf A4 = 440 Hz gestimmt.
/// - 440 Hz (Standard): Original, keine Bearbeitung (bit-genau durchgereicht)
/// - 432 Hz: A4 = 432 Hz, 12·log2(432/440) ≈ −0,3177 Halbtöne (−31,77 Cent)
/// - 528 Hz: konventionell die Stimmung A4 = 444 Hz (dann liegt C5 bei 528 Hz), +15,67 Cent –
///   NICHT A4 = 528 Hz (das wären +3,15 Halbtöne). Wie die Frequenz-App: toA4Tuning(528) = 444.
/// Das Tempo bleibt immer exakt gleich (rate = 1).
enum Tuning: String, CaseIterable, Identifiable, Sendable {
    case hz440 = "440"
    case hz432 = "432"
    case hz528 = "528"

    static let storageKey = "tuning"
    static let standard = Tuning.hz440
    /// Kammerton der Aufnahmen
    static let sourceA4 = 440.0

    var id: String { rawValue }

    /// Angezeigte Frequenz (440, 432, 528)
    var hz: Int { Int(rawValue)! }

    /// Kammerton A4 der Zielstimmung
    var a4: Double {
        switch self {
        case .hz432: 432
        case .hz440: 440
        case .hz528: 444
        }
    }

    /// Frequenzverhältnis zum Original (432/440 ≈ 0,98182, 444/440 ≈ 1,00909)
    var ratio: Double { a4 / Self.sourceA4 }
    var semitones: Double { 12 * log2(ratio) }
    var cents: Double { 100 * semitones }
    var isOriginal: Bool { self == .hz440 }

    /// Gespeicherte Auswahl (Standard 440 Hz = Original)
    static var saved: Tuning {
        get { UserDefaults.standard.string(forKey: storageKey).flatMap(Tuning.init(rawValue:)) ?? standard }
        set { UserDefaults.standard.set(newValue.rawValue, forKey: storageKey) }
    }
}

/// Signalkette Player → Tempo → Stimmung (signalsmith-stretch + Begrenzer, siehe HTPitchShiftUnit) → Klang (Equalizer,
/// Hall, Begrenzer, siehe HTSoundUnit) → Mixer. Was nicht eingeschaltet ist, reicht die Samples unverändert durch.
/// Wird von der Live-Wiedergabe und vom Offline-Messtest identisch benutzt.
final class PitchChain: @unchecked Sendable {
    let varispeed = AVAudioUnitVarispeed()
    let effect: AVAudioUnitEffect
    let shifter: HTPitchShiftUnit
    let soundEffect: AVAudioUnitEffect
    let sound: HTSoundUnit

    private(set) var tuning = Tuning.standard
    private(set) var speed = 1.0
    private(set) var keepPitch = false

    init(tuning: Tuning = .saved) {
        HTPitchShiftUnit.registerOnce()
        HTSoundUnit.registerOnce()
        effect = AVAudioUnitEffect(audioComponentDescription: HTPitchShiftUnit.componentDescription())
        soundEffect = AVAudioUnitEffect(audioComponentDescription: HTSoundUnit.componentDescription())
        // Die Registrierung im Prozess liefert immer unsere Klasse
        shifter = effect.auAudioUnit as! HTPitchShiftUnit
        sound = soundEffect.auAudioUnit as! HTSoundUnit
        varispeed.bypass = true
        apply(tuning)
    }

    /// Wirkt sofort, auch mitten im Titel (Überblendung bzw. spektraler Übergang im Audio-Thread).
    func apply(_ tuning: Tuning) {
        self.tuning = tuning
        applyPitch()
    }

    /// Tempo 0,5…1,5 wie beim Plattenspieler; `keepPitch` gleicht die Tonhöhe wieder aus.
    func apply(speed: Double, keepPitch: Bool) {
        self.speed = speed
        self.keepPitch = keepPitch
        varispeed.rate = Float(speed)
        varispeed.bypass = speed == 1
        applyPitch()
    }

    private func applyPitch() {
        let semitones = tuning.semitones - (keepPitch ? 12 * log2(speed) : 0)
        let original = abs(semitones) < 1e-6
        shifter.semitones = original ? 0 : Float(semitones)
        shifter.original = original
    }

    func apply(_ curve: EqCurve, reverb: Double, limit: Bool) {
        sound.setPoints(curve.points, count: curve.points.count, gain: curve.gain)
        sound.reverb = Float(reverb)
        sound.limit = limit
    }

    /// Apples Varispeed verschiebt um so viele Frames, auch wenn es nur durchreicht (gemessen; die Samples bleiben gleich)
    static let varispeedFrames = 47
    /// Feste Verzögerung der Kette (≈ 0,12 s, gleich in allen Stimmungen)
    var latencyFrames: Int { shifter.latencyFrames + Self.varispeedFrames }

    func attach(to engine: AVAudioEngine, player: AVAudioPlayerNode, format: AVAudioFormat) {
        for n in [player, varispeed, effect, soundEffect] { engine.attach(n) }
        engine.connect(player, to: varispeed, format: format)
        engine.connect(varispeed, to: effect, format: format)
        engine.connect(effect, to: soundEffect, format: format)
        engine.connect(soundEffect, to: engine.mainMixerNode, format: format)
    }
}
