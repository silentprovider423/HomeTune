import AVFoundation

/// Stimmung der Wiedergabe (Einstellungen → Stimmung). Musik ist (fast immer) auf A4 = 440 Hz gestimmt.
/// - 440 Hz (Standard): Original, keine Bearbeitung (bit-genau durchgereicht)
/// - 432 Hz: A4 = 432 Hz, 12·log2(432/440) ≈ −0,3177 Halbtöne (−31,77 Cent)
/// - 528 Hz: konventionell die Stimmung A4 = 444 Hz (dann liegt C5 bei 528 Hz), +15,67 Cent –
///   NICHT A4 = 528 Hz (das wären +3,15 Halbtöne). Wie die Frequenz-App: toA4Tuning(528) = 444.
///
/// Zwei Wege zur anderen Stimmung:
/// - natürlich (ab Werk): wie ein Tonband, das etwas langsamer bzw. schneller läuft. Nur umgetastet, nichts wird zerlegt,
///   Stimmen klingen echt; das Tempo ändert sich im selben Verhältnis (432 Hz: 1,82 % langsamer).
/// - Tempo beibehalten: Zeitdehnung, das Tempo bleibt exakt gleich.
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

    static let keepTempoKey = "tuning.keepTempo"
    /// „Tempo beibehalten“ (Standard: aus = natürlich)
    static var keepsTempo: Bool {
        get { UserDefaults.standard.bool(forKey: keepTempoKey) }
        set { UserDefaults.standard.set(newValue, forKey: keepTempoKey) }
    }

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
    /// Stimmung wie ein Tonband (Tonhöhe und Tempo gemeinsam) statt mit Zeitdehnung
    private(set) var natural = false
    /// Wie weit die Aufnahme des laufenden Titels neben 440 Hz liegt (Cent, siehe TuningMeter)
    private(set) var offset = 0.0
    private(set) var speed = 1.0
    private(set) var keepPitch = false

    init(tuning: Tuning = .saved, natural: Bool = false) {
        HTPitchShiftUnit.registerOnce()
        HTSoundUnit.registerOnce()
        effect = AVAudioUnitEffect(audioComponentDescription: HTPitchShiftUnit.componentDescription())
        soundEffect = AVAudioUnitEffect(audioComponentDescription: HTSoundUnit.componentDescription())
        // Die Registrierung im Prozess liefert immer unsere Klasse
        shifter = effect.auAudioUnit as! HTPitchShiftUnit
        sound = soundEffect.auAudioUnit as! HTSoundUnit
        varispeed.bypass = true
        // Beste Umtast-Qualität (Mastering-Filter)
        AudioUnitSetProperty(varispeed.audioUnit, kAudioUnitProperty_RenderQuality, kAudioUnitScope_Global, 0, [UInt32(kRenderQuality_Max)], 4)
        self.natural = natural
        apply(tuning)
    }

    /// Wirkt sofort, auch mitten im Titel (Überblendung bzw. spektraler Übergang im Audio-Thread).
    func apply(_ tuning: Tuning) {
        self.tuning = tuning
        applyPitch()
    }

    func apply(natural: Bool) {
        self.natural = natural
        applyPitch()
    }

    /// Musikzeit je Sekunde: Tempo mal Stimmung, wenn sie natürlich ist
    var rate: Double { speed * (natural ? pitchRatio : 1) }
    /// Tatsächliche Verschiebung der Tonhöhe
    var shiftCents: Double { tuning.shift(offset: offset) }
    var pitchRatio: Double { offset == 0 ? tuning.ratio : pow(2, shiftCents / 1200) }

    func apply(offset: Double) {
        guard offset != self.offset else { return }
        self.offset = offset
        applyPitch()
    }

    /// Tempo 0,5…1,5 wie beim Plattenspieler; `keepPitch` gleicht die Tonhöhe wieder aus.
    func apply(speed: Double, keepPitch: Bool) {
        self.speed = speed
        self.keepPitch = keepPitch
        applyPitch()
    }

    private func applyPitch() {
        varispeed.rate = Float(rate)
        varispeed.bypass = rate == 1
        let semitones = (natural ? 0 : shiftCents / 100) - (keepPitch ? 12 * log2(speed) : 0)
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
