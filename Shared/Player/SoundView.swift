import SwiftUI
import UniformTypeIdentifiers

/// Klang: Equalizer, gleiche Lautstärke, Tempo und Hall, Übergänge, automatisch weiterspielen, direkte Ausgabe (Mac).
/// Gemeinsam für iPhone (Einstellungen, Player) und Mac (Einstellungen → Klang).
struct SoundView: View {
    let player: PlayerController
    @State private var importing = false
    @State private var pasting = false
    @State private var pasted = ""
    @State private var naming = false
    @State private var newName = ""
    @State private var message: String?

    private var sound: SoundStore { player.sound }

    var body: some View {
        @Bindable var sound = player.sound
        let s = sound.settings
        Form {
            #if os(macOS)
            direct($sound.settings)
            #endif
            Group {
                equalizer($sound.settings)
                Section {
                    Toggle("Gleiche Lautstärke für alle Titel", isOn: $sound.settings.level)
                        .accessibilityIdentifier("sound.level")
                } footer: {
                    Text("Leise Titel werden lauter, laute leiser – ohne zu übersteuern. Aufeinanderfolgende Titel eines Albums behalten ihr Verhältnis.")
                }
                effects($sound.settings)
                transitions($sound.settings)
            }
            .disabled(player.isDirect)
            Section {
                Toggle("Ähnliche Titel weiterspielen", isOn: $sound.settings.autoplay)
                    .accessibilityIdentifier("sound.autoplay")
            } footer: {
                Text("Am Ende der Warteliste geht es mit ähnlicher Musik aus deiner Mediathek weiter.")
            }
            if !s.isPlain {
                Section {
                    Button("Alles auf Original zurücksetzen") {
                        var n = sound.settings
                        n.eqOn = false; n.level = false; n.effect = .plain; n.keepPitch = false; n.transition = .off
                        sound.settings = n
                    }
                    .accessibilityIdentifier("sound.reset")
                }
            }
        }
        .formStyle(.grouped)
        .fileImporter(isPresented: $importing, allowedContentTypes: [.plainText, .text, .data]) { load($0) }
        .alert("Profil einfügen", isPresented: $pasting) {
            TextField("Preamp: …", text: $pasted, axis: .vertical)
            Button("Übernehmen") { add(pasted, name: String(localized: "Eingefügtes Profil")) }
            Button("Abbrechen", role: .cancel) {}
        } message: { Text("Text aus AutoEq, Equalizer APO oder Peace.") }
        .alert("Effekt sichern", isPresented: $naming) {
            TextField("Name", text: $newName)
            Button("Sichern") { sound.saveEffect(name: newName); newName = "" }
            Button("Abbrechen", role: .cancel) {}
        }
        .alert("Profil", isPresented: Binding(get: { message != nil }, set: { if !$0 { message = nil } })) {
            Button("OK") {}
        } message: { Text(message ?? "") }
        #if DEBUG
        .onReceive(NotificationCenter.default.publisher(for: Notification.Name("HomeTune.debugProfile"))) { n in
            add(n.object as? String ?? "", name: "Demo-Kopfhörer")
        }
        #endif
    }

    // MARK: Equalizer

    @ViewBuilder private func equalizer(_ s: Binding<SoundSettings>) -> some View {
        let v = s.wrappedValue
        Section {
            Toggle("Equalizer", isOn: s.eqOn).accessibilityIdentifier("sound.eq")
            Picker("Art", selection: s.mode) {
                Text("10 Regler").tag(SoundSettings.Mode.bands)
                Text("Filter").tag(SoundSettings.Mode.points)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .accessibilityIdentifier("sound.eqMode")
            EqGraph(settings: s, rate: player.engine.format.sampleRate)
                .frame(height: 150)
                .opacity(v.eqOn ? 1 : 0.55)
            if v.mode == .bands {
                BandSliders(bands: s.bands)
                    .frame(height: 170)
                    .opacity(v.eqOn ? 1 : 0.55)
                Picker("Voreinstellung", selection: Binding(get: { v.preset?.id ?? "" }, set: { id in
                    guard let p = EqPreset.named(id) else { return }
                    var n = s.wrappedValue
                    n.bands = p.bands
                    n.eqOn = true
                    s.wrappedValue = n
                })) {
                    if v.preset == nil { Text("Eigene").tag("") }
                    ForEach(EqPreset.all) { Text($0.name).tag($0.id) }
                }
                .accessibilityIdentifier("sound.preset")
            } else {
                points(s)
            }
            ValueSlider(title: "Vorverstärkung", value: s.preamp.double, range: -24...12, step: 0.5) { "\(Fmt.db($0)) dB" }
            Toggle("Übersteuern vermeiden", isOn: s.fit)
        } header: { Text("Equalizer") } footer: {
            Text("Ausgeschaltet läuft die Musik unverändert.")
        }
    }

    @ViewBuilder private func points(_ s: Binding<SoundSettings>) -> some View {
        let v = s.wrappedValue
        if let name = v.profileName { LabeledContent("Profil", value: name) }
        ForEach(s.points) { $p in
            PointRow(point: $p) {
                s.wrappedValue.points.removeAll { $0.id == p.id }
            }
        }
        HStack {
            Button("Filter hinzufügen", systemImage: "plus") {
                s.wrappedValue.points.append(EqPoint())
                s.wrappedValue.profileName = nil
            }
            .disabled(v.points.count >= EqPoint.most)
            .accessibilityIdentifier("sound.addPoint")
            Spacer()
            Text(verbatim: "\(v.points.count)/\(EqPoint.most)").foregroundStyle(.secondary).monospacedDigit()
        }
        Menu("Profile") {
            Button("Aus Datei laden …") { importing = true }
            Button("Text einfügen …") { pasted = ""; pasting = true }
            Button("Als Text kopieren") {
                Self.copy(EqProfile(name: v.profileName ?? "", preamp: v.preamp, points: v.points).text)
            }
            .disabled(v.points.isEmpty)
            if !v.profiles.isEmpty {
                Section("Gesichert") {
                    ForEach(v.profiles) { p in Button(p.name) { sound.use(p) } }
                }
                Menu("Löschen") {
                    ForEach(v.profiles) { p in
                        Button(p.name, role: .destructive) { s.wrappedValue.profiles.removeAll { $0.id == p.id } }
                    }
                }
            }
        }
        .accessibilityIdentifier("sound.profiles")
    }

    private func load(_ result: Result<URL, Error>) {
        guard case .success(let url) = result else { return }
        let open = url.startAccessingSecurityScopedResource()
        defer { if open { url.stopAccessingSecurityScopedResource() } }
        // Profile sind kleine Textdateien – nichts Großes einlesen
        guard let size = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize, size < 200_000,
              let d = try? Data(contentsOf: url) else {
            message = String(localized: "In dieser Datei steht kein Equalizer-Profil.")
            return
        }
        let text = String(data: d, encoding: .utf8) ?? String(data: d, encoding: .utf16) ?? String(data: d, encoding: .isoLatin1) ?? ""
        add(text, name: url.deletingPathExtension().lastPathComponent)
    }

    private func add(_ text: String, name: String) {
        guard let (p, skipped) = EqProfile.read(text, name: name) else {
            message = String(localized: "In diesem Text steht kein Equalizer-Profil.")
            return
        }
        sound.add(p)
        if skipped > 0 { message = String(localized: "\(skipped) Zeilen konnten nicht übernommen werden.") }
    }

    static func copy(_ text: String) {
        #if os(macOS)
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        #else
        UIPasteboard.general.string = text
        #endif
    }

    // MARK: Tempo und Hall

    private func effects(_ s: Binding<SoundSettings>) -> some View {
        let v = s.wrappedValue
        return Section {
            EffectSliders(effect: s.effect)
            Toggle("Tonhöhe beibehalten", isOn: s.keepPitch).accessibilityIdentifier("sound.keepPitch")
            Menu("Mischungen") {
                ForEach(SavedEffect.builtIn, id: \.effect) { b in Button { s.wrappedValue.effect = b.effect } label: { Text(b.name) } }
                if !v.effects.isEmpty {
                    Section("Eigene") {
                        ForEach(v.effects) { e in Button(e.name) { s.wrappedValue.effect = e.effect } }
                    }
                    Menu("Löschen") {
                        ForEach(v.effects) { e in
                            Button(e.name, role: .destructive) { s.wrappedValue.effects.removeAll { $0.id == e.id } }
                        }
                    }
                }
                Divider()
                Button("Aktuelle sichern …") { naming = true }.disabled(v.effect.isPlain)
                Button("Zurücksetzen") { s.wrappedValue.effect = .plain }.disabled(v.effect.isPlain)
            }
            .accessibilityIdentifier("sound.effects")
        } header: { Text("Tempo und Hall") } footer: {
            Text("Wirkt zusammen mit der Stimmung (432 Hz, 528 Hz).")
        }
    }

    // MARK: Übergänge

    private func transitions(_ s: Binding<SoundSettings>) -> some View {
        Section {
            Picker("Übergang", selection: s.transition) {
                Text("Aus").tag(SongTransition.off)
                Text("Überblenden").tag(SongTransition.crossfade)
                Text("AutoMix").tag(SongTransition.autoMix)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .accessibilityIdentifier("sound.transition")
            if s.wrappedValue.transition == .crossfade {
                ValueSlider(title: "Dauer", value: s.crossfadeSeconds, range: SoundSettings.crossfadeRange, step: 1) { "\(Int($0)) s" }
            } else if s.wrappedValue.transition == .autoMix {
                Picker("Länge", selection: s.mixLength) {
                    Text("Kurz").tag(MixLength.short)
                    Text("Mittel").tag(MixLength.medium)
                    Text("Lang").tag(MixLength.long)
                }
                .accessibilityIdentifier("sound.mixLength")
            }
        } header: { Text("Übergänge") } footer: {
            switch s.wrappedValue.transition {
            case .off: Text("Titel folgen lückenlos aufeinander.")
            case .crossfade: Text("Das Ende eines Titels und der Anfang des nächsten blenden ineinander. Alben bleiben lückenlos.")
            case .autoMix: Text("HomeTune mischt wie ein DJ: Takt und Tempo werden angeglichen, der Übergang sitzt an einer passenden Stelle. Alben bleiben lückenlos.")
            }
        }
    }

    // MARK: Direkte Ausgabe

    #if os(macOS)
    private func direct(_ s: Binding<SoundSettings>) -> some View {
        Section {
            Toggle("Direkt an die Soundkarte (unverändert)", isOn: s.exclusive)
                .accessibilityIdentifier("sound.exclusive")
            if s.wrappedValue.exclusive {
                if let o = player.directOutput {
                    Label {
                        Text(verbatim: (o.device.isEmpty ? "" : o.device + " · ") + "\(Fmt.khz(o.rate)) kHz · \(o.bits) Bit")
                        Text(status(o)).font(.caption).foregroundStyle(.secondary)
                    } icon: {
                        Image(systemName: o.exact ? "checkmark.seal.fill" : "exclamationmark.circle")
                            .foregroundStyle(o.exact ? AnyShapeStyle(.green) : AnyShapeStyle(.orange))
                    }
                } else {
                    Text("Wird beim Abspielen aktiv.").foregroundStyle(.secondary)
                }
            }
        } header: { Text("Ausgabe") } footer: {
            Text("Das Ausgabegerät gehört beim Abspielen allein HomeTune und läuft in der Abtastrate des Titels. Andere Programme sind dann nicht zu hören; Klang, Stimmung und Übergänge ruhen.")
        }
    }

    private func status(_ o: PlaybackEngine.Output) -> LocalizedStringKey {
        if o.exact { return "Die Samples kommen unverändert an." }
        if o.software { return "Verändert: Dieses Gerät ist ein Programm, das den Ton weiterreicht. Wähle neben der Lautstärke eine echte Soundkarte." }
        if o.volume < 1 { return "Verändert: Die Lautstärke in HomeTune steht nicht auf Maximum." }
        if o.rate != o.sourceRate { return "Umgerechnet: Das Gerät beherrscht die Abtastrate des Titels nicht." }
        return "Das Gerät beherrscht die Auflösung des Titels nicht."
    }
    #endif
}

// MARK: Bausteine

extension Binding where Value == Float {
    var double: Binding<Double> {
        Binding<Double>(get: { Double(wrappedValue) }, set: { wrappedValue = Float($0) })
    }
}

extension Fmt {
    static func db(_ v: Double) -> String { (v > 0.04 ? "+" : "") + v.formatted(.number.precision(.fractionLength(1))) }
    static func khz(_ rate: Double) -> String { (rate / 1000).formatted(.number.precision(.fractionLength(0...1))) }
}

/// Beschriftung, Wert und Regler
struct ValueSlider: View {
    let title: LocalizedStringKey
    @Binding var value: Double
    let range: ClosedRange<Double>
    var step: Double?
    let text: (Double) -> String

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(title)
                Spacer()
                Text(verbatim: text(value)).foregroundStyle(.secondary).monospacedDigit()
            }
            Slider(value: Binding(get: { value }, set: { v in value = step.map { (v / $0).rounded() * $0 } ?? v }), in: range) { Text(title) }
                .labelsHidden()
                .accessibilityValue(Text(verbatim: text(value)))
        }
    }
}

struct EffectSliders: View {
    @Binding var effect: SoundEffect
    var body: some View {
        ValueSlider(title: "Tempo", value: $effect.speed, range: SoundEffect.speeds, step: 0.01) {
            "\($0.formatted(.number.precision(.fractionLength(2))))×"
        }
        ValueSlider(title: "Hall", value: $effect.reverb, range: 0...1, step: 0.01) { "\(Int(($0 * 100).rounded())) %" }
    }
}

/// Zehn senkrechte Regler (±12 dB)
struct BandSliders: View {
    @Binding var bands: [Float]
    private let range = EqPreset.range

    var body: some View {
        HStack(spacing: 0) {
            ForEach(0..<10, id: \.self) { i in
                VStack(spacing: 5) {
                    Text(verbatim: bands[i] == 0 ? "0" : Fmt.db(Double(bands[i])))
                        .font(.system(size: 9)).monospacedDigit().foregroundStyle(.secondary).lineLimit(1).minimumScaleFactor(0.7)
                    GeometryReader { geo in
                        let h = geo.size.height, y = h * CGFloat((range.upperBound - bands[i]) / (range.upperBound - range.lowerBound))
                        ZStack(alignment: .top) {
                            Capsule().fill(.quaternary).frame(width: 4).frame(maxWidth: .infinity)
                            Capsule().fill(.accent).frame(width: 4, height: abs(y - h / 2)).offset(y: min(y, h / 2)).frame(maxWidth: .infinity)
                            Circle().fill(.white).shadow(color: .black.opacity(0.3), radius: 2, y: 1)
                                .frame(width: 18, height: 18).offset(y: y - 9).frame(maxWidth: .infinity)
                        }
                        .contentShape(.rect)
                        .gesture(DragGesture(minimumDistance: 0).onChanged { g in
                            let part = Float(min(max(g.location.y / h, 0), 1))
                            var v = range.upperBound - part * (range.upperBound - range.lowerBound)
                            v = (v * 2).rounded() / 2
                            if bands[i] != v { bands[i] = v }
                        })
                    }
                    Text(verbatim: EqPreset.labels[i]).font(.system(size: 9, weight: .medium)).foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(Text(verbatim: "\(EqPreset.labels[i]) Hz"))
                .accessibilityValue(Text(verbatim: "\(Fmt.db(Double(bands[i]))) dB"))
                .accessibilityAdjustableAction { d in
                    bands[i] = min(max(bands[i] + (d == .increment ? 0.5 : -0.5), range.lowerBound), range.upperBound)
                }
                .accessibilityIdentifier("sound.band.\(i)")
            }
        }
    }
}

/// Kurve des Equalizers; im Filter-Modus lassen sich die Punkte ziehen
struct EqGraph: View {
    @Binding var settings: SoundSettings
    let rate: Double
    private let reach: Double = 18

    private static let frequencies: [Float] = (0...160).map { 20 * pow(1000, Float($0) / 160) }

    private func x(_ f: Double, _ w: Double) -> Double { log10(max(20, f) / 20) / 3 * w }
    private func y(_ db: Double, _ h: Double) -> Double { h / 2 - min(max(db, -reach), reach) / reach * h / 2 }

    var body: some View {
        GeometryReader { geo in
            let w = geo.size.width, h = geo.size.height
            ZStack {
                Canvas { c, size in
                    for f in [50.0, 100, 200, 500, 1000, 2000, 5000, 10000] {
                        var p = Path()
                        p.move(to: CGPoint(x: x(f, w), y: 0)); p.addLine(to: CGPoint(x: x(f, w), y: h))
                        c.stroke(p, with: .color(.gray.opacity(f == 100 || f == 1000 || f == 10000 ? 0.3 : 0.14)), lineWidth: 0.5)
                    }
                    for db in stride(from: -12.0, through: 12, by: 6) {
                        var p = Path()
                        p.move(to: CGPoint(x: 0, y: y(db, h))); p.addLine(to: CGPoint(x: w, y: y(db, h)))
                        c.stroke(p, with: .color(.gray.opacity(db == 0 ? 0.45 : 0.16)), lineWidth: db == 0 ? 1 : 0.5)
                    }
                    let curve = settings.generalCurve(rate: rate)
                    // Ohne die Verstärkung davor: Die Form der Kurve zählt
                    let r = EqCurve(points: curve.points, rate: rate).response(at: Self.frequencies, rate: rate)
                    var line = Path()
                    for (i, v) in r.enumerated() {
                        let p = CGPoint(x: Double(i) / 160 * w, y: y(Double(v), h))
                        if i == 0 { line.move(to: p) } else { line.addLine(to: p) }
                    }
                    var area = line
                    area.addLine(to: CGPoint(x: w, y: h / 2)); area.addLine(to: CGPoint(x: 0, y: h / 2)); area.closeSubpath()
                    c.fill(area, with: .color(.accent.opacity(0.18)))
                    c.stroke(line, with: .color(.accent), style: StrokeStyle(lineWidth: 2, lineCap: .round, lineJoin: .round))
                    for (f, t) in [(100.0, "100"), (1000, "1K"), (10000, "10K")] {
                        c.draw(Text(verbatim: t).font(.system(size: 9)).foregroundStyle(.secondary), at: CGPoint(x: x(f, w) + 12, y: h - 7))
                    }
                }
                if settings.mode == .points {
                    ForEach($settings.points) { $p in
                        Circle().fill(p.on ? AnyShapeStyle(.white) : AnyShapeStyle(.gray))
                            .overlay(Circle().stroke(.accent, lineWidth: 2))
                            .frame(width: 14, height: 14)
                            .frame(width: 30, height: 30).contentShape(.circle)
                            .position(x: x(Double(p.frequency), w), y: y(Double(p.kind.hasGain ? p.gain : 0), h))
                            .gesture(DragGesture(minimumDistance: 1, coordinateSpace: .named("eq")).onChanged { g in
                                let part = min(max(g.location.x / w, 0), 1)
                                p.frequency = Float((20 * pow(1000, part)).rounded())
                                if p.kind.hasGain {
                                    let db = (h / 2 - g.location.y) / (h / 2) * reach
                                    p.gain = Float((min(max(db, -reach), reach) * 2).rounded() / 2)
                                }
                            })
                            .accessibilityHidden(true)
                    }
                }
            }
            .coordinateSpace(.named("eq"))
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text("Kurve des Equalizers"))
    }
}

/// Ein Filter: Art, Frequenz, Anhebung, Güte
struct PointRow: View {
    @Binding var point: EqPoint
    let remove: () -> Void

    var body: some View {
        VStack(spacing: 6) {
            HStack(spacing: 10) {
                Toggle(isOn: $point.on) { EmptyView() }.labelsHidden().controlSize(.mini)
                    .accessibilityLabel(Text("Filter"))
                Picker("Art", selection: $point.kind) {
                    ForEach(EqPoint.Kind.allCases, id: \.self) { Text($0.title).tag($0) }
                }
                .labelsHidden().fixedSize()
                Spacer(minLength: 0)
                Button(role: .destructive, action: remove) { Image(systemName: "minus.circle") }
                    .buttonStyle(.borderless)
                    .accessibilityLabel(Text("Filter entfernen"))
            }
            HStack(spacing: 8) {
                field("Hz", $point.frequency, digits: 0)
                if point.kind.hasGain { field("dB", $point.gain, digits: 1) }
                field("Q", $point.q, digits: 2)
            }
        }
        .opacity(point.on ? 1 : 0.6)
    }

    private func field(_ unit: String, _ value: Binding<Float>, digits: Int) -> some View {
        HStack(spacing: 4) {
            TextField(value: Binding(get: { value.wrappedValue }, set: { v in value.wrappedValue = v; point = point.sane }),
                      format: .number.precision(.fractionLength(0...digits)).grouping(.never)) { Text(verbatim: unit) }
                .labelsHidden()
                .multilineTextAlignment(.trailing)
                #if os(iOS)
                .keyboardType(.numbersAndPunctuation)
                #endif
                .textFieldStyle(.roundedBorder)
            Text(verbatim: unit).font(.caption).foregroundStyle(.secondary)
        }
    }
}

extension EqPoint.Kind {
    var title: LocalizedStringKey {
        switch self {
        case .peak: "Glocke"
        case .lowShelf: "Tiefen (Kuhschwanz)"
        case .highShelf: "Höhen (Kuhschwanz)"
        case .lowPass: "Tiefpass"
        case .highPass: "Hochpass"
        case .notch: "Kerbe"
        }
    }
}

// MARK: Einstellungen eines Titels

/// Lautstärke, Equalizer, Tempo/Hall, Anfang und Ende nur für diesen Titel
struct SongSoundView: View {
    let player: PlayerController
    let song: Song
    @Environment(\.dismiss) private var dismiss
    @State private var rule = SongRule()

    var body: some View {
        Form {
            Section {
                ValueSlider(title: "Lautstärke", value: Binding(get: { Double(rule.volume) }, set: { rule.volume = Int($0) }),
                            range: -100...100, step: 5) { $0 == 0 ? String(localized: "Normal") : "\($0 > 0 ? "+" : "")\(Int($0)) %" }
                Picker("Equalizer", selection: $rule.eq) {
                    Text("Wie alle Titel").tag(EqChoice?.none)
                    Text("Aus").tag(EqChoice?.some(.off))
                    Section {
                        ForEach(EqPreset.all) { Text($0.name).tag(EqChoice?.some(.preset($0.id))) }
                    }
                    if !player.sound.settings.profiles.isEmpty {
                        Section {
                            ForEach(player.sound.settings.profiles) { Text($0.name).tag(EqChoice?.some(.profile($0.id))) }
                        }
                    }
                }
                .accessibilityIdentifier("songSound.eq")
                if let a4 = player.readings[song.id]?.a4 {
                    LabeledContent("Stimmung der Aufnahme", value: "A = \(a4.formatted(.number.precision(.fractionLength(1)))) Hz")
                }
            }
            Section {
                Toggle("Eigenes Tempo und eigener Hall", isOn: Binding(get: { rule.effect != nil }, set: {
                    rule.effect = $0 ? player.sound.settings.effect : nil
                }))
                .accessibilityIdentifier("songSound.effect")
                if rule.effect != nil {
                    EffectSliders(effect: Binding(get: { rule.effect ?? .plain }, set: { rule.effect = $0 }))
                }
            }
            Section {
                time("Beginnt bei", $rule.start, usual: 0)
                time("Endet bei", $rule.end, usual: song.durationSeconds)
            } footer: {
                Text("Zum Beispiel, um ein langes Intro zu überspringen.")
            }
            if !rule.isPlain {
                Section { Button("Zurücksetzen") { rule = SongRule() } }
            }
        }
        .formStyle(.grouped)
        .onAppear { rule = player.sound.settings.rule(for: song.id) }
        .onChange(of: rule) { _, r in player.sound.setRule(r, for: song.id) }
    }

    /// Zeit ein-/ausschalten, verschieben oder die jetzige Stelle übernehmen
    @ViewBuilder private func time(_ title: LocalizedStringKey, _ value: Binding<Double?>, usual: Double) -> some View {
        let length = max(song.durationSeconds, 1)
        Toggle(title, isOn: Binding(get: { value.wrappedValue != nil }, set: { value.wrappedValue = $0 ? usual : nil }))
        if let t = value.wrappedValue {
            HStack {
                Slider(value: Binding(get: { t }, set: { value.wrappedValue = $0.rounded() }), in: 0...length) { Text(title) }
                    .labelsHidden()
                Text(verbatim: Fmt.time(t)).monospacedDigit().foregroundStyle(.secondary).frame(minWidth: 44, alignment: .trailing)
            }
            if player.currentSong?.id == song.id {
                Button("Jetzige Stelle übernehmen (\(Fmt.time(player.position)))") {
                    value.wrappedValue = (player.position * 10).rounded() / 10
                }
            }
        }
    }
}
