import AppKit
import SwiftUI

enum SetupStep: Int, CaseIterable {
    case welcome, model, languages, install, connect

    var title: String {
        switch self {
        case .welcome: return "Welcome"
        case .model: return "Model"
        case .languages: return "Languages"
        case .install: return "Download"
        case .connect: return "Connect"
        }
    }
}

struct SetupView: View {
    @ObservedObject private var b = Backend.shared
    @ObservedObject private var installer = Installer.shared
    @State private var step: SetupStep = .welcome
    @State private var model = ""
    @State private var languages: [String] = []
    @State private var library: [String] = []
    @State private var libraryEdited = false
    @State private var perLanguage = 200
    @State private var started = false
    @State private var error: String?
    @State private var loginItem = true
    @State private var cloudKey = ""

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 18) {
                ForEach(SetupStep.allCases, id: \.self) { s in
                    HStack(spacing: 6) {
                        Image(systemName: s.rawValue < step.rawValue ? "checkmark.circle.fill" : s == step ? "circle.inset.filled" : "circle")
                            .foregroundStyle(s.rawValue <= step.rawValue ? Color.accentColor : .secondary)
                        Text(s.title).foregroundStyle(s == step ? .primary : .secondary)
                    }
                    .font(.callout)
                }
            }
            .padding(.vertical, 14)
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    switch step {
                    case .welcome: welcome
                    case .model: modelStep
                    case .languages: languagesStep
                    case .install: installStep
                    case .connect: connectStep
                    }
                }
                .padding(24)
                .frame(maxWidth: 760, alignment: .leading)
                .frame(maxWidth: .infinity)
            }
            Divider()
            HStack {
                if step != .welcome && step != .install {
                    Button("Back") { step = SetupStep(rawValue: step.rawValue - 1)! }
                }
                if let error { Text(error).font(.callout).foregroundStyle(.red).lineLimit(2) }
                Spacer()
                nextButton
            }
            .padding(16)
        }
        .onAppear {
            model = installer.system.ramGB > 0 ? (Catalog.bundled.recommended(ramGB: installer.system.ramGB)?.id ?? "") : ""
            if let s = b.state?.settings {
                languages = s.languages
                library = s.library_languages ?? s.languages
                libraryEdited = (s.library_languages ?? s.languages) != s.languages
                perLanguage = s.voices_per_language
                if b.state?.models.installed.contains(s.model) == true { model = s.model }
            } else {
                languages = defaultLanguages()
                library = languages
            }
        }
        .onChange(of: languages) { if !libraryEdited { library = languages } }
    }

    func defaultLanguages() -> [String] {
        var out = ["en"]
        for id in Locale.preferredLanguages {
            let code = String(id.prefix(2))
            if Catalog.bundled.languages[code] != nil, !out.contains(code) { out.append(code) }
        }
        return Array(out.prefix(3))
    }

    @ViewBuilder var nextButton: some View {
        switch step {
        case .welcome:
            Button("Continue") {
                installer.installService()
                step = .model
            }
            .buttonStyle(.borderedProminent)
            .disabled(installer.needsMove)
        case .model:
            Button("Continue") { step = .languages }.buttonStyle(.borderedProminent)
                .disabled(model.isEmpty || (chosenModel?.cloud == true && !b.cloudKeySet && cloudKey.trimmingCharacters(in: .whitespaces).isEmpty))
        case .languages:
            Button(chosenModel?.cloud == true ? "Set up" : "Download & set up") {
                step = .install
                Task { await runInstall() }
            }
            .buttonStyle(.borderedProminent)
            .disabled(languages.isEmpty || library.isEmpty)
        case .install:
            if installDone {
                Button("Continue") { step = .connect }.buttonStyle(.borderedProminent)
            } else if error != nil {
                Button("Retry") { Task { await runInstall() } }
            }
        case .connect:
            Button("Finish") {
                installer.setLoginItem(loginItem)
                installer.setupDone = true
            }
            .buttonStyle(.borderedProminent)
        }
    }

    var welcome: some View {
        let sys = installer.system
        let recommended = Catalog.bundled.recommended(ramGB: sys.ramGB)
        return VStack(alignment: .leading, spacing: 14) {
            Text("Voiceover").font(.largeTitle.weight(.bold))
            Text("Expressive text-to-speech and speech-to-text that run entirely on this Mac, for you and your AI agents. Everything it needs is inside the app; setup only downloads a speech model and a library of voices.")
                .font(.title3).foregroundStyle(.secondary)
            Card(title: "This Mac") {
                Grid(alignment: .leading, horizontalSpacing: 14, verticalSpacing: 6) {
                    GridRow { Text("Chip").foregroundStyle(.secondary); Text(sys.chip) }
                    GridRow { Text("Memory").foregroundStyle(.secondary); Text("\(Int(sys.ramGB.rounded())) GB") }
                    GridRow { Text("Free disk").foregroundStyle(.secondary); Text(gb(sys.freeDiskGB)) }
                    GridRow { Text("macOS").foregroundStyle(.secondary); Text(sys.macOS) }
                }
                if let r = recommended {
                    Label("Recommended model: \(r.name) (\(gb(r.download_gb)) download)", systemImage: "checkmark.seal.fill").foregroundStyle(.green)
                }
                if sys.ramGB < 15 {
                    Label("Under 16 GB of memory: even the smallest local model may be slow or fail to load. Use a Fish Audio cloud model instead.", systemImage: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange)
                }
                if let r = recommended, sys.freeDiskGB < r.download_gb + 3 {
                    Label("Not enough free disk space for the recommended model.", systemImage: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                }
            }
            if installer.needsMove {
                Card(title: "Move to Applications") {
                    Text("Voiceover is running from the disk image or Downloads. Move it to the Applications folder first so the background server keeps working.")
                    Button("Move to Applications and reopen") { installer.moveToApplications() }.buttonStyle(.borderedProminent)
                }
            }
        }
    }

    var modelStep: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Choose a speech model").font(.title2.weight(.semibold))
            Text("Run a model on this Mac, or use Fish Audio's servers with your own API key. You can switch any time from the toolbar.").foregroundStyle(.secondary)
            Text("On this Mac").font(.headline).padding(.top, 4)
            Text("Private and free after a large download. Bigger models sound more expressive but need more memory.").font(.callout).foregroundStyle(.secondary)
            ForEach(Catalog.bundled.local) { m in
                ModelRow(model: m, ramGB: installer.system.ramGB,
                         recommended: m.id == Catalog.bundled.recommended(ramGB: installer.system.ramGB)?.id,
                         installed: b.state?.models.installed.contains(m.id) == true,
                         selected: m.id == model)
                    .onTapGesture { model = m.id }
                Divider()
            }
            Text("Fish Audio cloud").font(.headline).padding(.top, 8)
            Text("Nothing to download, works on any Mac, needs internet; your text goes to Fish Audio. The free models cost nothing with a free API key.").font(.callout).foregroundStyle(.secondary)
            ForEach(Catalog.bundled.cloud) { m in
                ModelRow(model: m, ramGB: installer.system.ramGB, selected: m.id == model)
                    .onTapGesture { model = m.id }
                Divider()
            }
            if chosenModel?.cloud == true {
                if b.cloudKeySet {
                    Label("Fish Audio API key \(b.state?.cloud?.key_hint ?? "") saved", systemImage: "key.fill").foregroundStyle(.green)
                } else {
                    HStack {
                        SecureField("Fish Audio API key", text: $cloudKey).textFieldStyle(.roundedBorder)
                        Link("Get a free key", destination: URL(string: "https://fish.audio/app/api-keys/")!)
                    }
                    Text("Sign in at fish.audio, create a key under API Keys and paste it here. It's stored only on this Mac.")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
        }
    }

    var languagesStep: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Which languages do you voice over in?").font(.title2.weight(.semibold))
            Text("Each gets language detection, its own default voice and parameters.")
                .foregroundStyle(.secondary)
            LanguageGrid(selected: $languages)
            Divider().padding(.vertical, 4)
            Text("Voice library").font(.headline)
            Text("Pull the most liked public Fish Audio voices recorded in these languages. Any voice can speak any language, so this only decides which samples you browse.")
                .foregroundStyle(.secondary)
            LanguageGrid(selected: Binding(get: { library }, set: { library = $0; libraryEdited = true }))
            HStack {
                Picker("Voices per language", selection: $perLanguage) {
                    ForEach(voiceCountOptions, id: \.self) { Text("\($0)").tag($0) }
                }
                .fixedSize()
                Text("~\(gb(Double(perLanguage * library.count) * 0.0004)) on disk, a few minutes to download")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    var chosenModel: ModelEntry? { Catalog.bundled.models.first { $0.id == model } }

    var modelReady: Bool {
        guard let st = b.state else { return false }
        return st.settings.model == model && st.models.installed.contains(model)
    }

    var installDone: Bool { started && modelReady && b.job("pull")?.state == "done" }

    var installStep: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Setting up").font(.title2.weight(.semibold))
            Text("Downloads run in the background server; you can close this window and come back.").foregroundStyle(.secondary)
            if chosenModel?.cloud == true {
                Text("The cloud model needs no download. Voice-over still uses a small local helper to sort the voice library.").font(.callout).foregroundStyle(.secondary)
            }
            Card(title: chosenModel?.name ?? "Model") {
                if modelReady {
                    Label("Ready", systemImage: "checkmark.circle.fill").foregroundStyle(.green)
                } else if let job = b.job("download") {
                    JobProgressView(job: job)
                } else {
                    ProgressView().progressViewStyle(.linear)
                    Text(b.online ? "Starting download…" : "Starting the Voiceover server…").font(.caption).foregroundStyle(.secondary)
                }
            }
            Card(title: "Voice library") {
                if let job = b.job("pull") {
                    JobProgressView(job: job)
                } else {
                    ProgressView().progressViewStyle(.linear)
                    Text("Waiting for the server…").font(.caption).foregroundStyle(.secondary)
                }
            }
        }
    }

    var connectStep: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Connect your agents").font(.title2.weight(.semibold))
            ClientsCard()
            Toggle("Open Voiceover at login (lives in the menu bar)", isOn: $loginItem).toggleStyle(.switch)
            Text("Try it: ask your agent to \"voice over the last message\". Pick default voices and tune parameters in the Defaults tab.")
                .foregroundStyle(.secondary)
        }
    }

    func runInstall() async {
        error = nil
        started = true
        installer.installService()
        for _ in 0..<90 where !b.online {
            try? await Task.sleep(for: .seconds(1))
            b.poll()
        }
        guard b.online else {
            error = "The Voiceover server didn't start. See Logs, or ~/Library/Application Support/Voiceover/logs/server.log."
            return
        }
        guard await b.admin("languages", ["languages": languages, "library_languages": library, "voices_per_language": perLanguage]) else {
            error = b.lastError
            return
        }
        let key = cloudKey.trimmingCharacters(in: .whitespacesAndNewlines)
        if chosenModel?.cloud == true, !b.cloudKeySet, !key.isEmpty {
            guard await b.admin("cloud_key", ["key": key]) else {
                error = b.lastError
                return
            }
            cloudKey = ""
        }
        if !modelReady, b.job("download")?.running != true {
            guard await b.admin("model", ["model_id": model]) else {
                error = b.lastError
                return
            }
        }
        if b.job("pull")?.running != true {
            guard await b.admin("pull_voices") else {
                error = b.lastError
                return
            }
        }
        while !installDone {
            try? await Task.sleep(for: .seconds(1))
            if let j = b.job("download"), j.state == "failed" || j.state == "cancelled" {
                error = "Model download \(j.state): \(j.error ?? "")"
                return
            }
            if let j = b.job("pull"), j.state == "failed" || j.state == "cancelled" {
                error = "Voice library \(j.state): \(j.error ?? "")"
                return
            }
        }
    }
}
