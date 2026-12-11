import AppKit
import SwiftUI

@MainActor
final class StudioModel: ObservableObject {
    @Published var lang = "all"
    @Published var query = ""
    @Published var sort = "uses"
    @Published var selectedTags: Set<String> = []
    @Published var voices: [Voice] = []
    @Published var total = 0
    @Published var tags: [(String, Int)] = []
    @Published var defaults: [String: String?] = [:]
    @Published var selected: Voice?
    @Published var text = ""
    @Published var temperature = 1.0
    @Published var topP = 0.9
    @Published var speed = 1.0
    @Published var topK = ""
    @Published var seed = ""
    @Published var autoClean = true
    @Published var playOnMac = true
    @Published var takes: [SpeakResult] = []
    @Published var generating = false
    @Published var startedAt: Date?
    @Published var error: String?
    @Published var hint = ""

    private var searchTask: Task<Void, Never>?
    let backend = Backend.shared

    func reload() {
        searchTask?.cancel()
        searchTask = Task {
            try? await Task.sleep(for: .milliseconds(200))
            if Task.isCancelled { return }
            await loadVoices(reset: true)
        }
    }

    func loadVoices(reset: Bool) async {
        let offset = reset ? 0 : voices.count
        do {
            let r = try await backend.tool(
                "list_voices",
                [
                    "language": lang == "all" ? nil : lang,
                    "query": query.isEmpty ? nil : query,
                    "tags": selectedTags.isEmpty ? nil : Array(selectedTags),
                    "limit": 50,
                    "offset": offset,
                    "sort": sort,
                ],
                as: VoiceList.self
            )
            total = r.total
            defaults = r.defaults
            voices = reset ? r.voices : voices + r.voices
            error = nil
        } catch {
            self.error = error.localizedDescription
        }
    }

    func loadTags() async {
        let skip = Set((backend.state?.language_names ?? Catalog.bundled.languages).values.map { $0.lowercased() })
        tags = ((try? await backend.tagCounts(language: lang == "all" ? "" : lang)) ?? []).filter { !skip.contains($0.0) }.prefix(36).map { $0 }
    }

    func switchLanguage(_ l: String) {
        lang = l
        selectedTags = []
        Task {
            await loadTags()
            await loadVoices(reset: true)
        }
    }

    func toggleTag(_ t: String) {
        if selectedTags.contains(t) { selectedTags.remove(t) } else { selectedTags.insert(t) }
        Task { await loadVoices(reset: true) }
    }

    func select(_ v: Voice) {
        Task {
            if let full = try? await backend.tool("get_voice", ["voice_id": v.id], as: Voice.self) {
                var f = full
                f.has_cover = v.has_cover
                selected = f
            }
        }
    }

    func setDefault(_ l: String) {
        guard let v = selected else { return }
        Task {
            if await backend.admin("default_voice", ["language": l, "voice_id": v.id]) {
                defaults[l] = v.id
                hint = "\(v.title) is now the \(backend.languageName(l)) default voice"
            }
        }
    }

    func isDefault(_ id: String, _ l: String) -> Bool { (defaults[l] ?? nil) == id }

    func clean() {
        Task {
            if let r = try? await backend.tool("clean_text", ["text": text], as: CleanResult.self) {
                text = r.text
            }
        }
    }

    func speak(_ script: String? = nil, label: String = "") {
        let body = script ?? text
        guard !body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            error = "Nothing to speak."
            return
        }
        error = nil
        generating = true
        startedAt = Date()
        hint = ""
        let args: [String: Any?] = [
            "text": body,
            "voice_id": selected?.id,
            "temperature": temperature,
            "top_p": topP,
            "top_k": Int(topK),
            "speed": speed,
            "seed": Int(seed),
            "clean": autoClean,
            "play": playOnMac,
        ]
        Task {
            defer {
                generating = false
                startedAt = nil
                backend.poll()
            }
            do {
                let r = try await backend.tool("speak", args, as: SpeakResult.self)
                if r.cancelled == true {
                    hint = "Cancelled"
                    return
                }
                takes.insert(r, at: 0)
                hint = String(format: "%.1fs audio in %.1fs (%.2f× real time)", r.duration_s ?? 0, r.generation_s ?? 0, r.realtime_x ?? 0)
                if !playOnMac, let name = r.name, let url = backend.outputURL(name) {
                    LocalPlayer.shared.toggle(key: name, url: url)
                }
            } catch {
                self.error = error.localizedDescription
            }
        }
    }

    func testVoice() {
        if let v = selected, let t = v.ref_text {
            speak(t, label: "test")
        } else {
            speak(testLine(backend.languages.contains(lang) ? lang : (backend.languages.first ?? "en")), label: "test")
        }
    }

    func stop() {
        LocalPlayer.shared.stop()
        Task {
            _ = try? await backend.toolText("stop")
            backend.poll()
        }
    }

    func loadSavedParams(_ l: String? = nil) {
        guard let l = l ?? backend.languages.first, let p = backend.state?.settings.params?[l] else { return }
        apply(p)
        hint = "Loaded \(backend.languageName(l)) default params"
    }

    func apply(_ p: TTSParams) {
        temperature = p.temperature
        topP = p.top_p
        speed = p.speed
        topK = p.top_k.map(String.init) ?? ""
        seed = p.seed.map(String.init) ?? ""
        autoClean = p.clean
    }

    var currentParams: TTSParams {
        TTSParams(temperature: temperature, top_p: topP, top_k: Int(topK), speed: speed, seed: Int(seed), clean: autoClean)
    }

    func saveAsDefaults(_ l: String) {
        Task {
            var ok = await backend.admin("params", ["language": l, "params": currentParams.json])
            if ok, let v = selected {
                ok = await backend.admin("default_voice", ["language": l, "voice_id": v.id])
                if ok { defaults[l] = v.id }
            }
            hint = ok
                ? "Saved as \(backend.languageName(l)) defaults" + (selected.map { " (voice: \($0.title) + params)" } ?? " (params only)")
                : (backend.lastError ?? "Save failed")
        }
    }

    func resetParams() {
        apply(backend.state?.settings.model_defaults ?? TTSParams())
    }
}

struct StudioView: View {
    @StateObject private var m = StudioModel()
    @StateObject private var editor = TextController()
    @ObservedObject private var player = LocalPlayer.shared
    @ObservedObject private var backend = Backend.shared

    static let cues = ["[warm]", "[excited]", "[calm, measured]", "[pause]", "[breath]", "[sighs]", "[laughs]", "[clears throat]",
                       "<emphasis></emphasis>", "<whisper></whisper>", "<slow></slow>", "<fast></fast>", "<soft></soft>", "<forceful></forceful>"]

    var body: some View {
        HSplitView {
            voicePane.frame(minWidth: 320, idealWidth: 380, maxWidth: 520)
            scriptPane.frame(minWidth: 480)
        }
        .task {
            if m.backend.state == nil { try? await Task.sleep(for: .milliseconds(600)) }
            m.loadSavedParams()
            await m.loadTags()
            await m.loadVoices(reset: true)
        }
        .onChange(of: backend.online) {
            guard backend.online else { return }
            Task {
                await m.loadTags()
                await m.loadVoices(reset: true)
            }
        }
    }

    var voicePane: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                LanguageFilter(selection: Binding(get: { m.lang }, set: { m.switchLanguage($0) }))
                TextField("Search: calm female narration…", text: $m.query)
                    .textFieldStyle(.roundedBorder)
                    .onChange(of: m.query) { m.reload() }
            }
            ScrollView {
                FlowLayout {
                    ForEach(m.tags, id: \.0) { t in
                        Chip(label: t.0, count: t.1, on: m.selectedTags.contains(t.0)) { m.toggleTag(t.0) }
                    }
                }
            }
            .frame(maxHeight: 84)
            HStack {
                Text("\(m.total) voices").font(.caption).foregroundStyle(.secondary)
                Spacer()
                Picker("Sort", selection: $m.sort) {
                    Text("Most used").tag("uses")
                    Text("Most liked").tag("likes")
                    Text("A–Z").tag("title")
                }
                .pickerStyle(.menu)
                .fixedSize()
                .controlSize(.small)
                .onChange(of: m.sort) { Task { await m.loadVoices(reset: true) } }
            }
            List(selection: Binding(get: { m.selected?.id }, set: { id in
                if let id, let v = m.voices.first(where: { $0.id == id }) { m.select(v) }
            })) {
                ForEach(m.voices) { v in
                    voiceRow(v).tag(v.id)
                        .onAppear {
                            if v.id == m.voices.last?.id, m.voices.count < m.total {
                                Task { await m.loadVoices(reset: false) }
                            }
                        }
                }
            }
            .listStyle(.inset)
        }
        .padding(12)
    }

    func voiceRow(_ v: Voice) -> some View {
        HStack(spacing: 10) {
            CoverImage(voice: v)
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(v.title).font(.system(size: 13, weight: .semibold)).lineLimit(1)
                    if m.lang == "all" {
                        Text((v.language ?? "").uppercased()).font(.system(size: 9, weight: .semibold)).foregroundStyle(.secondary)
                    }
                    ForEach(m.backend.languages, id: \.self) { l in
                        if m.isDefault(v.id, l) {
                            Text("\(l.uppercased()) default").font(.system(size: 10, weight: .semibold)).foregroundStyle(.green)
                                .padding(.horizontal, 5).background(Capsule().fill(Color.green.opacity(0.15)))
                        }
                    }
                }
                Text(v.description?.isEmpty == false ? v.description! : (v.tags ?? []).joined(separator: ", "))
                    .font(.system(size: 11)).foregroundStyle(.secondary).lineLimit(2)
                Text("\(formatUses(v.uses)) uses · \((v.tags ?? []).prefix(4).joined(separator: ", "))")
                    .font(.system(size: 10)).foregroundStyle(.tertiary).lineLimit(1)
            }
            Spacer(minLength: 4)
            Button {
                player.toggle(key: sampleKey(v.id), url: sampleURL(v.id))
            } label: {
                Image(systemName: player.playingKey == sampleKey(v.id) ? "pause.circle.fill" : "play.circle")
                    .font(.system(size: 20))
            }
            .buttonStyle(.plain)
            .help("Play sample (the cleaned one when Reduce noise is on)")
        }
        .padding(.vertical, 3)
    }

    var scriptPane: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                voiceDetail
                Text("SCRIPT").font(.system(size: 11, weight: .semibold)).foregroundStyle(.secondary)
                ScriptEditor(text: $m.text, controller: editor)
                    .frame(minHeight: 180, idealHeight: 240)
                    .background(RoundedRectangle(cornerRadius: 8).fill(Color(nsColor: .textBackgroundColor)))
                    .overlay(RoundedRectangle(cornerRadius: 8).stroke(Color.secondary.opacity(0.25)))
                HStack(alignment: .top) {
                    FlowLayout(spacing: 5) {
                        ForEach(Self.cues, id: \.self) { c in Chip(label: c, mono: true) { editor.insertCue(c) } }
                    }
                    Spacer()
                    Text(counter).font(.caption).foregroundStyle(.secondary).fixedSize()
                }
                HStack(spacing: 16) {
                    Button("Clean text") { m.clean() }.help("Strip markdown/code/URLs, spell numbers")
                    Toggle("Auto-clean on speak", isOn: $m.autoClean)
                    Toggle("Play on Mac while generating", isOn: $m.playOnMac)
                }
                .toggleStyle(.checkbox)
                params
                HStack(spacing: 10) {
                    Button {
                        m.speak()
                    } label: {
                        Label("Speak", systemImage: "play.fill").frame(minWidth: 70)
                    }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.return, modifiers: .command)
                    .disabled(m.generating)
                    Button("Test voice") { m.testVoice() }.disabled(m.generating)
                    Menu("Load defaults") {
                        ForEach(m.backend.languages, id: \.self) { l in
                            Button(m.backend.languageName(l)) { m.loadSavedParams(l) }
                        }
                        Divider()
                        Button("Model defaults") { m.resetParams() }
                    }
                    .fixedSize()
                    .help("Load saved default params into the sliders")
                    Menu("Save as defaults") {
                        ForEach(m.backend.languages, id: \.self) { l in
                            Button("For \(m.backend.languageName(l)) text") { m.saveAsDefaults(l) }
                        }
                    }
                    .fixedSize()
                    .help("Use these params (and the selected voice, if any) for text in that language when a client doesn't pass its own")
                    Button(role: .destructive) { m.stop() } label: { Label("Stop", systemImage: "stop.fill") }
                        .keyboardShortcut(".", modifiers: .command)
                    if m.generating {
                        ProgressView().controlSize(.small)
                        TimelineView(.periodic(from: .now, by: 1)) { _ in
                            Text("generating… \(Int(Date().timeIntervalSince(m.startedAt ?? Date())))s")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                    } else {
                        Text(m.hint).font(.caption).foregroundStyle(.secondary)
                    }
                }
                if let e = m.error {
                    Text(e).font(.callout).foregroundStyle(.red).textSelection(.enabled)
                }
                if !m.takes.isEmpty {
                    Divider()
                    Text("TAKES").font(.system(size: 11, weight: .semibold)).foregroundStyle(.secondary)
                    ForEach(m.takes) { t in TakeRow(take: t) }
                }
            }
            .padding(14)
        }
    }

    var counter: String {
        let words = m.text.split(whereSeparator: { $0.isWhitespace }).count
        return "\(m.text.count) chars · \(words) words · ~\(Int(Double(words) / 2.6))s"
    }

    @ViewBuilder var voiceDetail: some View {
        if let v = m.selected {
            HStack(alignment: .top, spacing: 12) {
                CoverImage(voice: v, size: 72)
                VStack(alignment: .leading, spacing: 4) {
                    Text(v.title).font(.title3.weight(.semibold))
                    Text("\((v.language ?? "").uppercased()) · \(v.author ?? "") · \(formatUses(v.uses)) uses")
                        .font(.caption).foregroundStyle(.secondary)
                    if let d = v.description, !d.isEmpty { Text(d).font(.callout) }
                    if let rt = v.ref_text {
                        Text("Reference: " + rt).font(.caption).foregroundStyle(.secondary).lineLimit(3)
                            .padding(8).background(RoundedRectangle(cornerRadius: 6).fill(Color.secondary.opacity(0.08)))
                    }
                    HStack {
                        Button("▶ Sample") {
                            player.toggle(key: sampleKey(v.id), url: sampleURL(v.id))
                        }
                        DenoiseToggle(voiceId: v.id)
                        Menu("Set as default") {
                            ForEach(m.backend.languages, id: \.self) { l in
                                Button((m.isDefault(v.id, l) ? "✓ " : "") + "For \(m.backend.languageName(l)) text") { m.setDefault(l) }
                                    .disabled(m.isDefault(v.id, l))
                            }
                        }
                        .fixedSize()
                        Button("Clear") { m.selected = nil }
                        Text(v.id).font(.system(size: 10, design: .monospaced)).foregroundStyle(.tertiary).textSelection(.enabled)
                    }
                }
            }
        } else {
            Text("No voice selected — the default voice for the text's language is used.")
                .font(.callout).foregroundStyle(.secondary)
        }
    }

    var params: some View {
        let md = m.backend.state?.settings.model_defaults ?? TTSParams()
        return Grid(alignment: .leading, horizontalSpacing: 18, verticalSpacing: 8) {
            GridRow {
                ParamControl(label: "temperature", value: $m.temperature, range: 0.01...3.0, limits: 0.01...10.0, hint: "\(fmtDefault(md.temperature)) = model default. Lower = steadier and flatter; higher = more emotive. Above ~1.3 glitches, mispronunciations and babble get likely; above ~2 mostly noise. Type any value 0.01-10.", compact: true)
                ParamControl(label: "top_p", value: $m.topP, range: 0.01...1.0, limits: 0.01...1.0, hint: "\(fmtDefault(md.top_p)) = model default. Lower = safer, more predictable delivery (near 0 = always the most likely token); 1.0 = no nucleus cut.", compact: true)
                ParamControl(label: "speed", value: $m.speed, range: 0.25...4.0, limits: 0.1...10.0, hint: "Time-stretch, pitch preserved; quality drops far from 1.0. Not 1.0 = playback starts after full generation. Type any value 0.1-10.", compact: true)
            }
            GridRow {
                TopKControl(value: Binding(get: { Int(m.topK) }, set: { m.topK = $0.map(String.init) ?? "" }), compact: true)
                SeedControl(value: Binding(get: { Int(m.seed) }, set: { m.seed = $0.map(String.init) ?? "" }), compact: true)
                Color.clear.frame(height: 1)
            }
        }
    }
}

struct TakeRow: View {
    let take: SpeakResult
    @ObservedObject private var player = LocalPlayer.shared

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Button {
                    if let name = take.name, let url = Backend.shared.outputURL(name) { player.toggle(key: name, url: url) }
                } label: {
                    Image(systemName: player.playingKey == take.name ? "pause.circle.fill" : "play.circle.fill").font(.system(size: 22))
                }
                .buttonStyle(.plain)
                VStack(alignment: .leading) {
                    Text(take.voice?.title ?? "no voice (improvised)").font(.system(size: 13, weight: .semibold))
                    Text(String(format: "%.1fs · %.1fs gen · %.2f× RT · %@", take.duration_s ?? 0, take.generation_s ?? 0, take.realtime_x ?? 0, take.name ?? ""))
                        .font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                Button {
                    if let f = take.file { NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: f)]) }
                } label: { Image(systemName: "folder") }
                    .buttonStyle(.borderless).help("Reveal in Finder")
            }
            if let t = take.text {
                Text(t).font(.caption).foregroundStyle(.secondary).lineLimit(3).textSelection(.enabled)
            }
        }
        .padding(.vertical, 6)
    }
}
