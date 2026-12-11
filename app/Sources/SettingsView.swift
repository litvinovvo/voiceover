import AppKit
import SwiftUI

let voiceCountOptions = [50, 100, 200, 500, 1000]

func gb(_ v: Double) -> String { v >= 10 ? String(format: "%.0f GB", v) : String(format: "%.1f GB", v) }

struct ModelRow: View {
    let model: ModelEntry
    let ramGB: Double
    var recommended = false
    var installed = false
    var active = false
    var selected = false

    var fits: Bool { model.min_ram_gb <= ramGB + 0.5 }

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: selected ? "largecircle.fill.circle" : "circle")
                .foregroundStyle(selected ? Color.accentColor : .secondary)
                .font(.system(size: 15))
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(model.name).font(.system(size: 13, weight: .semibold))
                    if recommended { badge("recommended", .green) }
                    if active { badge("active", .blue) } else if installed { badge("downloaded", .secondary) }
                    if !fits { badge("needs \(Int(model.min_ram_gb)) GB RAM", .orange) }
                }
                Text(model.summary).font(.caption).foregroundStyle(.secondary)
                Text("\(gb(model.download_gb)) download · ~\(gb(model.memory_gb)) memory while loaded · for \(Int(model.min_ram_gb)) GB+ Macs")
                    .font(.caption2).foregroundStyle(.tertiary)
            }
            Spacer(minLength: 0)
        }
        .padding(.vertical, 4)
        .contentShape(Rectangle())
    }

    func badge(_ text: String, _ color: Color) -> some View {
        Text(text).font(.system(size: 10, weight: .semibold)).foregroundStyle(color)
            .padding(.horizontal, 5).background(Capsule().fill(color.opacity(0.14)))
    }
}

struct LanguageGrid: View {
    @Binding var selected: [String]

    var body: some View {
        FlowLayout(spacing: 6) {
            ForEach(Catalog.languageOrder, id: \.self) { code in
                Chip(label: Catalog.bundled.name(code), on: selected.contains(code)) {
                    if let i = selected.firstIndex(of: code) {
                        if selected.count > 1 { selected.remove(at: i) }
                    } else {
                        selected.append(code)
                    }
                }
            }
        }
    }
}

struct JobProgressView: View {
    let job: JobInfo
    var onCancel: (() -> Void)? = nil

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(job.running ? job.phase : job.label).font(.callout.weight(.medium))
                Spacer()
                if job.running, let onCancel { Button("Cancel", action: onCancel).controlSize(.small) }
            }
            switch job.state {
            case "running":
                if let f = job.fraction {
                    ProgressView(value: f)
                    Text(detail).font(.caption).foregroundStyle(.secondary)
                } else {
                    ProgressView().progressViewStyle(.linear)
                    Text(job.lines.last ?? "starting…").font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
            case "done":
                Label("Done in \(formatDuration(job.elapsed_s))", systemImage: "checkmark.circle.fill").font(.caption).foregroundStyle(.green)
            case "cancelled":
                Label("Cancelled", systemImage: "xmark.circle").font(.caption).foregroundStyle(.secondary)
            default:
                Text(job.error ?? "Failed").font(.caption).foregroundStyle(.red).lineLimit(3).textSelection(.enabled)
            }
        }
    }

    var detail: String {
        if job.kind == "download" {
            return String(format: "%.1f of %.1f GB", Double(job.done) / 1e9, Double(job.total) / 1e9)
        }
        return "\(job.done) of \(job.total) voices · \(formatDuration(job.elapsed_s))"
    }
}

struct ClientsCard: View {
    @ObservedObject private var b = Backend.shared
    @ObservedObject private var installer = Installer.shared
    @State private var message = ""

    var body: some View {
        let url = b.state?.server.endpoint ?? "\(serverBase)/mcp"
        let manual: [(String, String)] = [
            ("Claude Code", "claude mcp add --transport http --scope user voiceover \(url)"),
            ("Codex CLI", "codex mcp add voiceover --url \(url)"),
            ("Cursor / JSON config", "{\"mcpServers\": {\"voiceover\": {\"url\": \"\(url)\"}}}"),
            ("Stdio-only clients", "npx -y mcp-remote \(url)"),
        ]
        Card(title: "Connect your AI agents") {
            Text("Voiceover is an MCP server at \(url). Connect any agent that supports MCP over HTTP, then ask it to \"voice over the last message\".")
                .font(.callout).foregroundStyle(.secondary)
            HStack(spacing: 10) {
                ForEach(MCPClient.all) { c in
                    if installer.clientConnected[c.id] == true {
                        Label("\(c.name) connected", systemImage: "checkmark.circle.fill").foregroundStyle(.green)
                    } else if installer.clientPaths[c.id] != nil {
                        Button("Add to \(c.name)") {
                            Task { message = await installer.connect(c, endpoint: url) ?? "Added to \(c.name). Restart its sessions to load the tools." }
                        }
                    }
                }
            }
            if !message.isEmpty { Text(message).font(.caption).foregroundStyle(.secondary).textSelection(.enabled) }
            Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 8) {
                ForEach(manual, id: \.0) { name, cmd in
                    GridRow {
                        Text(name).font(.callout.weight(.medium)).frame(width: 150, alignment: .leading)
                        Text(cmd).font(.system(size: 12, design: .monospaced)).textSelection(.enabled).lineLimit(1).truncationMode(.middle)
                        Button {
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString(cmd, forType: .string)
                        } label: { Image(systemName: "doc.on.doc") }
                            .buttonStyle(.borderless).help("Copy")
                    }
                }
            }
        }
        .onAppear { installer.refreshClients() }
    }
}

struct SettingsView: View {
    @ObservedObject private var b = Backend.shared
    @ObservedObject private var installer = Installer.shared
    @State private var languages: [String] = []
    @State private var library: [String] = []
    @State private var perLanguage = 200
    @State private var confirmDelete: ModelEntry?
    @State private var showUninstall = false
    @State private var message = ""

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                modelsCard
                languagesCard
                libraryCard
                ClientsCard()
                appCard
            }
            .padding(16)
        }
        .onAppear(perform: syncLanguages)
        .onChange(of: b.state?.settings.languages) { syncLanguages() }
        .onChange(of: b.state?.settings.library_languages) { syncLanguages() }
        .sheet(isPresented: $showUninstall) { UninstallSheet() }
        .confirmationDialog("Delete \(confirmDelete?.name ?? "")? You can download it again later.",
                            isPresented: Binding(get: { confirmDelete != nil }, set: { if !$0 { confirmDelete = nil } })) {
            Button("Delete", role: .destructive) {
                if let m = confirmDelete { Task { await b.admin("delete_model", ["model_id": m.id]) } }
            }
        }
    }

    func syncLanguages() {
        guard let s = b.state?.settings else { return }
        languages = s.languages
        library = s.library_languages ?? s.languages
        perLanguage = s.voices_per_language
    }

    var modelsCard: some View {
        let m = b.state?.models
        let active = b.state?.settings.model
        let ram = installer.system.ramGB
        let job = b.job("download")
        return Card(title: "Speech model") {
            Text("All options are Fish Audio models running locally on the GPU. This Mac has \(Int(ram.rounded())) GB of memory.")
                .font(.callout).foregroundStyle(.secondary)
            ForEach(Catalog.bundled.models) { model in
                let installed = m?.installed.contains(model.id) == true
                HStack {
                    ModelRow(model: model, ramGB: ram, recommended: model.id == m?.recommended,
                             installed: installed, active: model.id == active, selected: model.id == active)
                    if model.id != active {
                        if installed {
                            Button("Use") { Task { await b.admin("model", ["model_id": model.id]) } }
                            Button { confirmDelete = model } label: { Image(systemName: "trash") }.buttonStyle(.borderless).help("Delete download")
                        } else {
                            Button("Download & use") { Task { await b.admin("model", ["model_id": model.id]) } }
                                .disabled(job?.running == true)
                        }
                    }
                }
                Divider()
            }
            if let job, job.state != "done" || job.elapsed_s < 600 {
                JobProgressView(job: job) { Task { await b.admin("cancel_job", ["kind": "download"]) } }
            }
            if let e = b.state?.engine, let loading = e.loading {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text("Loading \(Catalog.bundled.models.first { $0.id == loading }?.name ?? loading) into memory…").font(.caption).foregroundStyle(.secondary)
                }
            } else if let e = b.state?.engine, e.tts_loaded {
                Text(String(format: "Loaded now: %@ · %.1f GB", e.tts_model ?? "", e.active_memory_gb)).font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    var languagesCard: some View {
        let dirty = b.state.map { $0.settings.languages != languages } ?? false
        return Card(title: "Voice-over languages") {
            Text("The languages you voice over in. Each gets language detection, its own default voice and parameters on the Defaults tab.")
                .font(.callout).foregroundStyle(.secondary)
            LanguageGrid(selected: $languages)
            HStack {
                Spacer()
                Button("Save") {
                    Task {
                        if !(await b.admin("languages", ["languages": languages])) { message = b.lastError ?? "" }
                    }
                }
                .buttonStyle(.borderedProminent)
                .disabled(!dirty)
            }
        }
    }

    var libraryCard: some View {
        let s = b.state?.settings
        let dirty = s.map { ($0.library_languages ?? $0.languages) != library || $0.voices_per_language != perLanguage } ?? false
        let job = b.job("pull")
        return Card(title: "Voice library") {
            Text("Pull the most liked Fish Audio voices recorded in these languages. A voice is only a timbre sample: any voice can speak any language, so an English voice works for Russian voice-overs too.")
                .font(.callout).foregroundStyle(.secondary)
            LanguageGrid(selected: $library)
            HStack {
                Picker("Voices per language", selection: $perLanguage) {
                    ForEach(voiceCountOptions, id: \.self) { Text("\($0)").tag($0) }
                }
                .fixedSize()
                Text("~\(gb(Double(perLanguage * library.count) * 0.0004)) on disk")
                    .font(.caption).foregroundStyle(.secondary)
                Spacer()
                Button(dirty ? "Save & update library" : "Update library") {
                    Task {
                        if dirty {
                            guard await b.admin("languages", ["library_languages": library, "voices_per_language": perLanguage]) else {
                                message = b.lastError ?? ""
                                return
                            }
                        }
                        await b.admin("pull_voices")
                    }
                }
                .buttonStyle(.borderedProminent)
                .disabled(job?.running == true || b.state == nil)
            }
            if let v = b.state?.voices {
                Text((b.libraryLanguages.map { "\(b.languageName($0)) \(v[$0] ?? 0)" } + ["custom \(v["custom"] ?? 0)"]).joined(separator: " · "))
                    .font(.caption).foregroundStyle(.secondary)
            }
            if let job { JobProgressView(job: job) { Task { await b.admin("cancel_job", ["kind": "pull"]) } } }
            if !message.isEmpty { Text(message).font(.caption).foregroundStyle(.red) }
        }
    }

    var appCard: some View {
        Card(title: "App") {
            Toggle("Open Voiceover at login (menu bar)", isOn: Binding(get: { installer.loginItemEnabled }, set: { installer.setLoginItem($0) }))
                .toggleStyle(.switch)
            HStack {
                Text("Data: \(installer.home.path)").font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
                Button { NSWorkspace.shared.open(installer.home) } label: { Image(systemName: "folder") }.buttonStyle(.borderless)
            }
            Text("Version \(installer.bundleVersion)" + ((b.state?.server.version).map { " · server \($0)" } ?? ""))
                .font(.caption).foregroundStyle(.secondary)
            HStack {
                Button("Run setup again") { installer.setupDone = false }
                Spacer()
                Button("Uninstall Voiceover…", role: .destructive) { showUninstall = true }
            }
        }
    }
}

struct UninstallSheet: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var installer = Installer.shared
    @State private var removeModels = true
    @State private var removeClients = true
    @State private var modelDirs: [(URL, Double)] = []

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Uninstall Voiceover").font(.title3.weight(.semibold))
            Text("Stops the background server and removes it from launch at login, deletes your voice library, settings and generated audio, and moves the app to the Trash.")
                .foregroundStyle(.secondary)
            Toggle("Also delete downloaded models (\(gb(modelDirs.reduce(0) { $0 + $1.1 })))", isOn: $removeModels)
            Toggle("Remove Voiceover from connected agents (Claude Code, Codex)", isOn: $removeClients)
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Uninstall", role: .destructive) {
                    installer.uninstall(removeModels: removeModels, removeClients: removeClients)
                }
                .buttonStyle(.borderedProminent)
                .tint(.red)
            }
        }
        .padding(20)
        .frame(width: 480)
        .onAppear {
            modelDirs = installer.modelCacheDirs()
            installer.refreshClients()
        }
    }
}
