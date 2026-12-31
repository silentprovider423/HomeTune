import AVFoundation
#if os(macOS)
import CoreAudio
#endif
import os

/// Wohin der Zubringer spielt: die Signalkette der App oder (Mac) direkt die Soundkarte.
/// Alles außer `sampleTime` wird nur auf der Warteschlange des Zubringers aufgerufen.
protocol AudioSink: AnyObject, Sendable {
    var format: AVAudioFormat { get }
    /// `done`, sobald der Puffer ausgespielt ist (beliebiger Thread)
    func schedule(_ buffer: AVAudioPCMBuffer, done: @escaping @Sendable () -> Void)
    func start() -> Bool
    func pause()
    /// Alles Eingeplante verwerfen; die Zeit beginnt wieder bei 0
    func reset()
    /// Gespielte Frames seit `reset` (nil = gerade keine Angabe)
    var sampleTime: Int64? { get }
}

/// Über AVAudioEngine mit Tempo, Stimmung, Equalizer und Mixer
final class NodeSink: AudioSink, @unchecked Sendable {
    let engine: AVAudioEngine
    let player: AVAudioPlayerNode
    let format: AVAudioFormat

    init(engine: AVAudioEngine, player: AVAudioPlayerNode, format: AVAudioFormat) {
        self.engine = engine
        self.player = player
        self.format = format
    }

    func schedule(_ buffer: AVAudioPCMBuffer, done: @escaping @Sendable () -> Void) {
        player.scheduleBuffer(buffer, completionCallbackType: .dataPlayedBack) { _ in done() }
    }

    func start() -> Bool {
        if !engine.isRunning {
            do { try engine.start() } catch { return false }
        }
        player.play()
        return true
    }

    func pause() { player.pause() }
    func reset() { player.stop() }

    var sampleTime: Int64? {
        guard let t = player.lastRenderTime, let p = player.playerTime(forNodeTime: t) else { return nil }
        return p.sampleTime
    }
}

#if os(macOS)
/// Direkt an die Soundkarte (siehe HTExclusiveOutput): reicht die Puffer in den Ring des Audio-Threads.
final class DirectSink: AudioSink, @unchecked Sendable {
    let output: HTExclusiveOutput
    let format: AVAudioFormat
    /// Gerät weg oder von etwas anderem übernommen
    var onLost: (() -> Void)?

    private struct Job { let buffer: AVAudioPCMBuffer; var written = 0; let end: Int64; let done: @Sendable () -> Void }
    private var jobs: [Job] = []
    private var queued: Int64 = 0
    private var timer: DispatchSourceTimer?
    private let base = OSAllocatedUnfairLock<Int64>(initialState: 0)
    private var lost = false

    init(output: HTExclusiveOutput, queue: DispatchQueue) {
        self.output = output
        format = AVAudioFormat(standardFormatWithSampleRate: output.rate, channels: 2)!
        base.withLock { $0 = output.playedFrames }
        let t = DispatchSource.makeTimerSource(queue: queue)
        t.schedule(deadline: .now(), repeating: .milliseconds(40), leeway: .milliseconds(10))
        t.setEventHandler { [weak self] in self?.tick() }
        t.resume()
        timer = t
    }

    deinit { timer?.cancel(); output.close() }

    func schedule(_ buffer: AVAudioPCMBuffer, done: @escaping @Sendable () -> Void) {
        queued += Int64(buffer.frameLength)
        jobs.append(Job(buffer: buffer, end: queued, done: done))
        fill()
    }

    private func fill() {
        for i in jobs.indices where jobs[i].written < Int(jobs[i].buffer.frameLength) {
            jobs[i].written += output.write(jobs[i].buffer, from: jobs[i].written)
            if jobs[i].written < Int(jobs[i].buffer.frameLength) { return }
        }
    }

    private func tick() {
        guard !lost else { return }
        if !output.alive { lost = true; onLost?(); return }
        let played = sampleTime ?? 0
        while let j = jobs.first, j.end <= played { jobs.removeFirst(); j.done() }
        fill()
    }

    func start() -> Bool { fill(); return output.start() }
    func pause() { output.pause() }

    func reset() {
        output.pause()
        output.flush()
        jobs.removeAll()
        queued = 0
        base.withLock { $0 = output.playedFrames }
    }

    func close() {
        timer?.cancel()
        timer = nil
        jobs.removeAll()
        output.close()
    }

    var sampleTime: Int64? { output.playedFrames - base.withLock { $0 } }
}
#endif

#if os(macOS)
/// Ausgabegeräte für die direkte Ausgabe
enum SoundCard {
    /// Standardgerät des Systems. Ist es nur ein Programm (Boom, eqMac, BlackHole …), das den Ton verändert weiterreicht,
    /// stattdessen eine echte Soundkarte: USB, Kopfhörerbuchse, sonst die eingebauten Lautsprecher.
    static func preferred() -> AudioObjectID? {
        let system = value(AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyDefaultOutputDevice)
        if let system, system != 0, !isSoftware(system) { return system }
        let real = devices().filter { !isSoftware($0) && HTExclusiveOutput.rate(ofDevice: $0, forRate: 44100) > 0 }
        func rank(_ id: AudioObjectID) -> Int {
            switch value(id, kAudioDevicePropertyTransportType) {
            case kAudioDeviceTransportTypeUSB, kAudioDeviceTransportTypeThunderbolt: 0
            case kAudioDeviceTransportTypeBuiltIn: isHeadphones(id) ? 1 : 2
            default: 3
            }
        }
        return real.min { rank($0) < rank($1) } ?? system
    }

    /// Kein Gerät, sondern ein Programm (virtuell oder zusammengesetzt)
    static func isSoftware(_ id: AudioObjectID) -> Bool {
        guard let t = value(id, kAudioDevicePropertyTransportType) else { return false }
        return t == kAudioDeviceTransportTypeVirtual || t == kAudioDeviceTransportTypeAggregate || t == kAudioDeviceTransportTypeAutoAggregate
    }

    static func name(_ id: AudioObjectID) -> String {
        var addr = address(kAudioObjectPropertyName)
        var name: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        guard AudioObjectGetPropertyData(id, &addr, 0, nil, &size, &name) == noErr, let name else { return "" }
        return name.takeRetainedValue() as String
    }

    private static func isHeadphones(_ id: AudioObjectID) -> Bool {
        list(id, kAudioDevicePropertyStreams, kAudioObjectPropertyScopeOutput)
            .contains { value($0, kAudioStreamPropertyTerminalType) == kAudioStreamTerminalTypeHeadphones }
    }

    private static func devices() -> [AudioObjectID] { list(AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyDevices) }

    private static func address(_ s: AudioObjectPropertySelector, _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: s, mScope: scope, mElement: kAudioObjectPropertyElementMain)
    }

    private static func value(_ id: AudioObjectID, _ s: AudioObjectPropertySelector) -> UInt32? {
        var addr = address(s), v: UInt32 = 0, size = UInt32(4)
        return AudioObjectGetPropertyData(id, &addr, 0, nil, &size, &v) == noErr ? v : nil
    }

    private static func list(_ id: AudioObjectID, _ s: AudioObjectPropertySelector, _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) -> [AudioObjectID] {
        var addr = address(s, scope), size = UInt32(0)
        guard AudioObjectGetPropertyDataSize(id, &addr, 0, nil, &size) == noErr, size > 0 else { return [] }
        var ids = [AudioObjectID](repeating: 0, count: Int(size) / 4)
        guard AudioObjectGetPropertyData(id, &addr, 0, nil, &size, &ids) == noErr else { return [] }
        return ids
    }
}
#endif
