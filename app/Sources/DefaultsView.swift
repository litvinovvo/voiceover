import SwiftUI

@MainActor
final class DefaultsModel: ObservableObject {
    @Published var params: [String: TTSParams] = [:]
    @Published var saved: [String: TTSParams] = [:]
    @Published var voiceDetails: [String: Voice] = [:]
    @Published var status = ""
    @Published var testing: String?

    let backend = Backend.shared

    func dirty(_ lang: String) -> Bool { (params[lang] ?? TTSParams()) != (saved[lang] ?? TTSParams()) }

    func binding(_ lang: String) -> Binding<TTSParams> {
        Binding(get: { self.params[lang] ?? TTSParams() }, set: { self.params[lang] = $0 })
    }

    func sync(from state: AdminState?) {
        guard let st = state else { return }
        let server = st.settings.params ?? [:]
        let fallback = st.settings.model_defaults ?? TTSParams()
        for lang in st.settings.languages {
            let p = server[lang] ?? fallback
            if params[lang] == nil || (!dirty(lang) && p != saved[lang]) {
                params[lang] = p
            }
            saved[lang] = p
            if let ref = (st.settings.defaults[lang] ?? nil) {
                if voiceDetails[lang]?.id != ref.id { loadVoice(lang: lang, id: ref.id) }
            } else {
                voiceDetails[lang] = nil
            }
        }
    }

    func loadVoice(lang: String, id: String) {
        Task {
            if let v = try? await backend.tool("get_voice", ["voice_id": id], as: Voice.self) {
                voiceDetails[lang] = v
            }
        }
    }

    func save(_ lang: String) {
        let p = params[lang] ?? TTSParams()
        Task {
            if await backend.admin("params", ["language": lang, "params": p.json]) {
                saved[lang] = p
                status = "Saved \(backend.languageName(lang)) params."
            } else {
                status = backend.lastError ?? "Save failed"
            }
        }
    }

    func copyParams(from: String, to: String) {
        params[to] = params[from] ?? TTSParams()
    }

    func setVoice(lang: String, voice: Voice?) {
        Task {
            if await backend.admin("default_voice", ["language": lang, "voice_id": voice?.id ?? NSNull()]) {
                voiceDetails[lang] = voice
                status = voice == nil ? "\(backend.languageName(lang)) default voice cleared." : "\(backend.languageName(lang)) default voice: \(voice!.title)"
            }
        }
    }

    func test(lang: String) {
        testing = lang
        let line = testLine(lang)
        Task {
            defer { testing = nil }
            do {
                _ = try await backend.toolText("speak", ["text": line, "language": lang, "play": true])
                status = "Played \(backend.languageName(lang)) test with saved defaults."
            } catch {
                status = error.localizedDescription
            }
        }
    }
}

struct DefaultsView: View {
    @ObservedObject private var b = Backend.shared
    @StateObject private var m = DefaultsModel()
    @ObservedObject private var player = LocalPlayer.shared
    @State private var picking: String?

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                HStack(alignment: .firstTextBaseline) {
                    Text("Used by `speak` when an MCP client or the Studio doesn't pass a voice or parameter. The language is detected from the text; any voice can be the default for any language.")
                        .foregroundStyle(.secondary)
                    Spacer()
                    Toggle("Auto-play on Mac speakers", isOn: Binding(
                        get: { b.state?.settings.autoplay ?? true },
                        set: { v in Task { await b.admin("autoplay", ["value": v]) } }
                    ))
                    .toggleStyle(.switch)
                    .fixedSize()
                }
                LazyVGrid(columns: [GridItem(.flexible(), spacing: 16, alignment: .top), GridItem(.flexible(), spacing: 16, alignment: .top)],
                          alignment: .leading, spacing: 16) {
                    ForEach(b.languages, id: \.self) { code in
                        column(code, b.languageName(code))
                    }
                }
                if !m.status.isEmpty {
                    Text(m.status).font(.callout).foregroundStyle(.secondary)
                }
            }
            .padding(16)
        }
        .onAppear { m.sync(from: b.state) }
        .onChange(of: b.state?.settings.params) { m.sync(from: b.state) }
        .onChange(of: b.state?.settings.defaults) { m.sync(from: b.state) }
        .onChange(of: b.state?.settings.languages) { m.sync(from: b.state) }
        .onChange(of: b.state?.settings.model) { m.sync(from: b.state) }
        .sheet(item: Binding(get: { picking.map { PickTarget(lang: $0) } }, set: { picking = $0?.lang })) { target in
            VoicePicker(lang: target.lang, current: m.voiceDetails[target.lang]?.id) { v in
                m.setVoice(lang: target.lang, voice: v)
                picking = nil
            } cancel: {
                picking = nil
            }
        }
    }

    func column(_ lang: String, _ name: String) -> some View {
        VStack(alignment: .leading, spacing: 16) {
            voiceCard(lang, "\(name) text · voice")
            paramsCard(lang, "\(name) text · parameters")
        }
        .frame(maxWidth: .infinity, alignment: .top)
    }

    func voiceCard(_ lang: String, _ title: String) -> some View {
        Card(title: title) {
            if let v = m.voiceDetails[lang] {
                HStack(alignment: .top, spacing: 12) {
                    CoverImage(voice: v, size: 64)
                    VStack(alignment: .leading, spacing: 4) {
                        HStack(spacing: 6) {
                            Text(v.title).font(.headline)
                            Text((v.language ?? "").uppercased()).font(.caption2.weight(.semibold)).foregroundStyle(.secondary)
                                .padding(.horizontal, 5).background(Capsule().fill(Color.secondary.opacity(0.15)))
                        }
                        Text(v.description ?? "").font(.caption).foregroundStyle(.secondary).lineLimit(3)
                        Text((v.tags ?? []).prefix(6).joined(separator: ", ")).font(.caption2).foregroundStyle(.tertiary)
                    }
                    Spacer()
                    Button {
                        player.toggle(key: sampleKey(v.id), url: sampleURL(v.id))
                    } label: {
                        Image(systemName: player.playingKey == sampleKey(v.id) ? "pause.circle.fill" : "play.circle").font(.system(size: 22))
                    }
                    .buttonStyle(.plain)
                    .help("Play sample")
                }
                DenoiseToggle(voiceId: v.id)
            } else {
                Text("None — the model improvises a different voice each time.").foregroundStyle(.secondary)
            }
            HStack {
                Button("Choose…") { picking = lang }
                if m.voiceDetails[lang] != nil {
                    Button("Clear") { m.setVoice(lang: lang, voice: nil) }
                }
                Spacer()
                Button {
                    m.test(lang: lang)
                } label: {
                    if m.testing == lang { ProgressView().controlSize(.small) } else { Label("Test", systemImage: "play.fill") }
                }
                .disabled(m.testing != nil || m.dirty(lang))
                .help(m.dirty(lang) ? "Save parameters first" : "Speak a test line with the saved defaults")
            }
        }
    }

    func paramsCard(_ lang: String, _ title: String) -> some View {
        let p = m.binding(lang)
        let others = b.languages.filter { $0 != lang }
        let modelDefaults = b.state?.settings.model_defaults ?? TTSParams()
        let md = modelDefaults
        return Card(title: title) {
            let model = b.activeModel
            let cloud = model?.cloud == true
            if model?.supports("temperature") ?? true {
                if cloud {
                    ParamControl(label: "Temperature", value: p.temperature, range: 0.01...1.0, limits: 0.01...1.0, hint: "\(fmtDefault(md.temperature)) = Fish Audio default. Lower = steadier and flatter; higher = more emotive.")
                } else {
                    ParamControl(label: "Temperature", value: p.temperature, range: 0.01...3.0, limits: 0.01...10.0, hint: "\(fmtDefault(md.temperature)) = model default. Lower = steadier and flatter; higher = more emotive. Above ~1.3 glitches, mispronunciations and babble get likely; above ~2 mostly noise. Type any value 0.01-10.")
                }
            }
            if model?.supports("top_p") ?? true {
                ParamControl(label: "Top-p", value: p.top_p, range: 0.01...1.0, limits: 0.01...1.0, hint: "\(fmtDefault(md.top_p)) = model default. Lower = safer, more predictable delivery (near 0 = always the most likely token); 1.0 = no nucleus cut.")
            }
            if cloud {
                ParamControl(label: "Speed", value: p.speed, range: 0.5...2.0, limits: 0.5...2.0, fmt: "%.2f", hint: "Applied by Fish Audio, pitch preserved. 0.5-2.0.")
            } else {
                ParamControl(label: "Speed", value: p.speed, range: 0.25...4.0, limits: 0.1...10.0, fmt: "%.2f", hint: "Time-stretch, pitch preserved; quality drops far from 1.0. Not 1.0 = playback starts after full generation. Type any value 0.1-10.")
            }
            if model?.supports("top_k") ?? true { TopKControl(value: p.top_k) }
            if model?.supports("seed") ?? true { SeedControl(value: p.seed) }
            if cloud && !(model?.supports("temperature") ?? true) {
                Text("Fish Audio tunes sampling for \(model?.name ?? "this model") itself, so only speed applies.").font(.caption).foregroundStyle(.secondary)
            }
            Toggle("Auto-clean text (strip markdown/code/URLs, spell numbers)", isOn: p.clean).toggleStyle(.checkbox)
            HStack {
                Button("Save") { m.save(lang) }
                    .buttonStyle(.borderedProminent)
                    .disabled(!m.dirty(lang))
                Button("Revert") { m.params[lang] = m.saved[lang] }.disabled(!m.dirty(lang))
                Menu("More") {
                    ForEach(others, id: \.self) { other in
                        Button("Copy from \(b.languageName(other))") { m.copyParams(from: other, to: lang) }
                    }
                    Button("Reset to model defaults") { m.params[lang] = modelDefaults }
                }
                .fixedSize()
                if m.dirty(lang) { Text("Unsaved").font(.caption).foregroundStyle(.orange) }
            }
        }
    }
}

struct PickTarget: Identifiable {
    let lang: String
    var id: String { lang }
}

struct VoicePicker: View {
    let lang: String
    let current: String?
    let choose: (Voice) -> Void
    let cancel: () -> Void

    @State private var query = ""
    @State private var filter = "all"
    @State private var voices: [Voice] = []
    @State private var total = 0
    @State private var selection: String?
    @State private var searchTask: Task<Void, Never>?
    @ObservedObject private var player = LocalPlayer.shared

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Default voice for \(Backend.shared.languageName(lang)) text").font(.headline)
            HStack {
                LanguageFilter(selection: $filter)
                .onChange(of: filter) { search(reset: true) }
                TextField("Search: calm female narration, deep male…", text: $query)
                    .textFieldStyle(.roundedBorder)
                    .onChange(of: query) { search(reset: true) }
            }
            Text("\(total) voices").font(.caption).foregroundStyle(.secondary)
            List(selection: $selection) {
                ForEach(voices) { v in
                    HStack(spacing: 10) {
                        CoverImage(voice: v, size: 40)
                        VStack(alignment: .leading, spacing: 2) {
                            HStack {
                                Text(v.title).font(.system(size: 13, weight: .semibold)).lineLimit(1)
                                Text((v.language ?? "").uppercased()).font(.caption2).foregroundStyle(.secondary)
                                if v.id == current { Text("current").font(.caption2).foregroundStyle(.green) }
                            }
                            Text(v.description ?? "").font(.caption).foregroundStyle(.secondary).lineLimit(2)
                        }
                        Spacer()
                        Text("\(formatUses(v.uses))").font(.caption2).foregroundStyle(.tertiary)
                        Button {
                            player.toggle(key: sampleKey(v.id), url: sampleURL(v.id))
                        } label: {
                            Image(systemName: player.playingKey == sampleKey(v.id) ? "pause.circle.fill" : "play.circle").font(.system(size: 18))
                        }
                        .buttonStyle(.plain)
                    }
                    .tag(v.id)
                    .onAppear {
                        if v.id == voices.last?.id, voices.count < total { search(reset: false) }
                    }
                }
            }
            .frame(minHeight: 380)
            HStack {
                Spacer()
                Button("Cancel") { player.stop(); cancel() }.keyboardShortcut(.cancelAction)
                Button("Use this voice") {
                    if let id = selection, let v = voices.first(where: { $0.id == id }) {
                        player.stop()
                        choose(v)
                    }
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
                .disabled(selection == nil)
            }
        }
        .padding(16)
        .frame(width: 640, height: 580)
        .onAppear {
            selection = current
            search(reset: true)
        }
    }

    func search(reset: Bool) {
        searchTask?.cancel()
        let offset = reset ? 0 : voices.count
        searchTask = Task {
            if reset { try? await Task.sleep(for: .milliseconds(200)) }
            if Task.isCancelled { return }
            if let r = try? await Backend.shared.tool(
                "list_voices",
                ["language": filter == "all" ? nil : filter, "query": query.isEmpty ? nil : query, "limit": 50, "offset": offset],
                as: VoiceList.self
            ) {
                total = r.total
                voices = reset ? r.voices : voices + r.voices
            }
        }
    }
}
