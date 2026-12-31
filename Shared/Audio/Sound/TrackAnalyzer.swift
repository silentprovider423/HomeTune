import AVFoundation

/// Misst Titel für „Gleiche Lautstärke“ (Lautheit, Spitze) und für Übergänge (Anfang, Ende, Takt, Teile).
/// Jede Datei wird einmal gelesen; die Lautheit bleibt gemerkt, der Aufbau nur für die letzten Titel.
actor TrackAnalyzer {
    static let shared = TrackAnalyzer()

    struct Loudness: Codable, Equatable, Sendable {
        /// LUFS nach ITU-R BS.1770-4
        var lufs: Float
        /// Höchster Sample-Betrag
        var peak: Float

        /// Gemeinsamer Pegel aller Titel
        static let target: Float = -16

        /// Lautstärke (dB), die den Titel auf den gemeinsamen Pegel bringt; leise Titel nur so weit, wie es ohne Übersteuern passt
        var decibels: Float {
            guard lufs > -60 else { return 0 } // (fast) nur Stille
            let room = peak > 0 ? max(0, -20 * log10(peak)) : 0
            return min(max(min(Self.target - lufs, room), -24), 12)
        }

        /// Aus den Angaben des Servers (ReplayGain: Weg bis −18 LUFS). 0 = keine Angabe.
        init?(replayGain g: Song.ReplayGain?) {
            guard let g, let gain = g.trackGain, gain != 0, gain.isFinite else { return nil }
            lufs = Float(-18 - gain)
            peak = Float(g.trackPeak.flatMap { $0 > 0 && $0.isFinite ? $0 : nil } ?? 1)
        }
        init(lufs: Float, peak: Float) { self.lufs = lufs; self.peak = peak }
    }

    struct Facts: Sendable {
        let loudness: Loudness
        let shape: HTSongShape
    }

    /// Längere Titel (DJ-Mixe, Hörspiele) werden für Übergänge nicht zerlegt
    static let longest = 20.0 * 60

    private let file: URL
    private var known: [String: Loudness]?
    private var recent: [(id: String, facts: Facts)] = []
    private var running: [String: Task<Facts?, Never>] = [:]
    private var saving: Task<Void, Never>?

    init(file: URL = AppPaths.applicationSupport.appending(path: "loudness.json")) { self.file = file }

    private func load() -> [String: Loudness] {
        if let known { return known }
        let k = (try? Data(contentsOf: file)).flatMap { try? JSONDecoder().decode([String: Loudness].self, from: $0) } ?? [:]
        known = k
        return k
    }

    func loudness(_ id: String) -> Loudness? { load()[id] }

    /// Vollständige Datei messen (nil = unlesbar oder still)
    func facts(_ id: String, url: URL) async -> Facts? {
        if let i = recent.firstIndex(where: { $0.id == id }) {
            let hit = recent.remove(at: i)
            recent.append(hit)
            return hit.facts
        }
        if let t = running[id] { return await t.value }
        let t = Task.detached(priority: .utility) { Self.measure(url) }
        running[id] = t
        let facts = await t.value
        running[id] = nil
        guard let facts else { return nil }
        recent.append((id, facts))
        if recent.count > 6 { recent.removeFirst() }
        remember(id, facts.loudness)
        return facts
    }

    private func remember(_ id: String, _ l: Loudness) {
        guard l.lufs.isFinite, load()[id] != l else { return }
        known?[id] = l
        saving?.cancel()
        saving = Task {
            try? await Task.sleep(for: .seconds(2))
            if !Task.isCancelled { write() }
        }
    }

    private func write() {
        guard let known, let d = try? JSONEncoder().encode(known) else { return }
        try? FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? d.write(to: file, options: .atomic)
    }

    nonisolated static func measure(_ url: URL) -> Facts? {
        guard let f = try? AVAudioFile(forReading: url, commonFormat: .pcmFormatFloat32, interleaved: false),
              let buf = AVAudioPCMBuffer(pcmFormat: f.processingFormat, frameCapacity: 32768) else { return nil }
        let rate = f.processingFormat.sampleRate, channels = Int(min(f.processingFormat.channelCount, 2))
        let length = Double(f.length) / rate
        let meter = HTLoudnessMeter(sampleRate: rate, channels: channels)
        let analyzer = length <= longest ? HTSongAnalyzer(sampleRate: rate, channels: channels) : nil
        while f.framePosition < f.length {
            if Task.isCancelled { return nil }
            buf.frameLength = 0
            guard (try? f.read(into: buf)) != nil, buf.frameLength > 0 else { break }
            meter.push(buf)
            analyzer?.push(buf)
        }
        let lufs = Float(meter.loudness), peak = Float(meter.peak)
        return Facts(loudness: Loudness(lufs: lufs.isFinite ? lufs : -200, peak: peak),
                     shape: analyzer?.finish() ?? HTSongShape.plain(withLength: length, start: 0, end: length))
    }
}

extension TrackDecoder {
    /// Ausschnitt eines Titels im Format der Engine; `start` = Frame des Titels, mit dem der Puffer beginnt
    static func window(_ url: URL, from: Double, to: Double, format: AVAudioFormat) -> (buffer: AVAudioPCMBuffer, start: Int64)? {
        // Ab ganzer Sekunde mit Vorlauf: trifft genau die Samples, die der Zubringer liefert
        let start = max(0, from.rounded(.down) - 1)
        let count = Int(((to - start) * format.sampleRate).rounded(.up)) + 4096
        guard count > 0, let d = try? TrackDecoder(url: url, outFormat: format, startAt: start),
              let out = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(count)) else { return nil }
        while Int(out.frameLength) < count, let b = d.read(frames: AVAudioFrameCount(min(16384, count - Int(out.frameLength)))) {
            let at = Int(out.frameLength), n = min(Int(b.frameLength), count - at)
            for ch in 0..<Int(format.channelCount) { (out.floatChannelData![ch] + at).update(from: b.floatChannelData![ch], count: n) }
            out.frameLength += AVAudioFrameCount(n)
        }
        return (out, Int64((start * format.sampleRate).rounded()))
    }
}
