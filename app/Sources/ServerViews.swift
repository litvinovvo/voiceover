import AppKit
import SwiftUI

struct ServerView: View {
    @ObservedObject private var b = Backend.shared
    @State private var confirmRestart = false

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                HStack(alignment: .top, spacing: 16) {
                    serverCard
                    modelsCard
                    playbackCard
                }
                activityCard
            }
            .padding(16)
        }
    }

    var stateLabel: (String, Color) {
        guard b.online, let e = b.state?.engine else {
            return (b.serviceLoaded ? "Starting…" : "Stopped", b.serviceLoaded ? .orange : .red)
        }
        if e.busy { return ("Generating", .blue) }
        if e.playing { return ("Playing", .blue) }
        return ("Running", .green)
    }

    var serverCard: some View {
        Card(title: "Server") {
            HStack(spacing: 8) {
                StatusDot(color: stateLabel.1)
                Text(stateLabel.0).font(.title2.weight(.semibold))
            }
            if let s = b.state?.server {
                Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 5) {
                    GridRow { Text("MCP").foregroundStyle(.secondary); Text(s.endpoint).textSelection(.enabled) }
                    GridRow { Text("Process").foregroundStyle(.secondary); Text("pid \(s.pid)" + (s.launchd ? " · launchd" : " · manual")) }
                    GridRow { Text("Uptime").foregroundStyle(.secondary); Text(formatDuration(s.uptime_s)) }
                }
                .font(.callout)
            }
            HStack {
                if b.serviceLoaded {
                    Button("Restart") { confirmRestart = true }
                    Button("Stop service") { b.stopService() }
                } else {
                    Button("Start service") { b.startService() }.buttonStyle(.borderedProminent)
                }
            }
            .confirmationDialog("Restart the voiceover server? Loaded models will be unloaded.", isPresented: $confirmRestart) {
                Button("Restart", role: .destructive) { b.restartService() }
            }
        }
    }

    var modelsCard: some View {
        Card(title: "Models") {
            if let e = b.state?.engine, let s = b.state?.server {
                Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 6) {
                    GridRow {
                        Text("TTS").foregroundStyle(.secondary)
                        HStack(spacing: 6) { StatusDot(color: e.tts_loaded ? .green : .gray); Text(e.tts_loaded ? "loaded" : "idle") }
                    }
                    GridRow { Color.clear.frame(width: 1, height: 1); Text(Catalog.bundled.models.first { $0.id == b.state?.settings.model }?.name ?? s.tts_model).font(.caption).foregroundStyle(.secondary) }
                    GridRow {
                        Text("STT").foregroundStyle(.secondary)
                        HStack(spacing: 6) { StatusDot(color: e.stt_loaded ? .green : .gray); Text(e.stt_loaded ? "loaded" : "idle") }
                    }
                    GridRow { Color.clear.frame(width: 1, height: 1); Text(s.stt_model).font(.caption).foregroundStyle(.secondary) }
                    GridRow { Text("Memory").foregroundStyle(.secondary); Text(String(format: "%.1f GB active", e.active_memory_gb)) }
                    GridRow {
                        Text("Unload").foregroundStyle(.secondary)
                        Text((e.tts_loaded || e.stt_loaded)
                             ? "in \(formatDuration(max(0, e.idle_unload_seconds - e.idle_seconds))) if idle"
                             : "after \(formatDuration(e.idle_unload_seconds)) idle")
                    }
                }
                .font(.callout)
                HStack {
                    Button("Load TTS now") { Task { await b.admin("preload") } }.disabled(e.tts_loaded || e.busy || b.activeModel?.cloud == true || !(b.state?.models.installed.contains(b.state?.settings.model ?? "") ?? false))
                    Button("Unload") { Task { await b.admin("unload") } }.disabled(!(e.tts_loaded || e.stt_loaded) || e.busy)
                }
            } else {
                Text("Server offline").foregroundStyle(.secondary)
            }
        }
    }

    var playbackCard: some View {
        Card(title: "Playback & defaults") {
            if let st = b.state {
                Toggle("Auto-play agent voice-overs on this Mac", isOn: Binding(
                    get: { st.settings.autoplay },
                    set: { v in Task { await b.admin("autoplay", ["value": v]) } }
                ))
                .toggleStyle(.switch)
                Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 5) {
                    ForEach(st.settings.languages, id: \.self) { l in
                        GridRow { Text(b.languageName(l)).foregroundStyle(.secondary); Text(((st.settings.defaults[l]) ?? nil)?.title ?? "no default voice") }
                    }
                    GridRow {
                        Text("Library").foregroundStyle(.secondary)
                        Text("\(st.voices.values.reduce(0, +) - (st.voices["custom"] ?? 0)) voices · \(st.voices["custom"] ?? 0) custom")
                    }
                }
                .font(.callout)
                HStack {
                    Button("▶ Replay last") { Task { _ = try? await b.toolText("replay") } }
                    Button(role: .destructive) { Task { await b.admin("stop") } } label: { Label("Stop", systemImage: "stop.fill") }
                }
            } else {
                Text("Server offline").foregroundStyle(.secondary)
            }
        }
    }

    var activityCard: some View {
        Card(title: "Tool calls") {
            let items = b.state?.activity ?? []
            if items.isEmpty {
                Text("No calls yet").foregroundStyle(.secondary)
            } else {
                VStack(spacing: 0) {
                    ForEach(Array(items.enumerated()), id: \.offset) { _, a in
                        HStack(alignment: .top, spacing: 10) {
                            Text(String(a.ts.suffix(8))).font(.system(size: 11, design: .monospaced)).foregroundStyle(.secondary)
                            HStack(spacing: 4) {
                                if !a.ok { StatusDot(color: .red) }
                                Text(a.tool).font(.system(size: 12, weight: .medium))
                            }
                            .frame(width: 140, alignment: .leading)
                            Text("\(a.ms) ms").font(.system(size: 11).monospacedDigit()).foregroundStyle(.secondary).frame(width: 70, alignment: .trailing)
                            Text(a.detail).font(.system(size: 11)).foregroundStyle(a.ok ? Color.secondary : Color.red).lineLimit(2).textSelection(.enabled)
                            Spacer(minLength: 0)
                        }
                        .padding(.vertical, 5)
                        Divider()
                    }
                }
            }
        }
    }
}

struct HistoryView: View {
    @ObservedObject private var b = Backend.shared
    @ObservedObject private var player = LocalPlayer.shared

    var body: some View {
        let items = b.state?.history ?? []
        Group {
            if items.isEmpty {
                ContentUnavailableView("No voice-overs yet", systemImage: "waveform", description: Text("Ask your agent to \"voice over the last message\" or use the Studio."))
            } else {
                List(items) { h in
                    HStack(alignment: .top, spacing: 10) {
                        Button {
                            if let url = b.outputURL(h.name) { player.toggle(key: h.name, url: url) }
                        } label: {
                            Image(systemName: player.playingKey == h.name ? "pause.circle.fill" : "play.circle.fill").font(.system(size: 24))
                        }
                        .buttonStyle(.plain)
                        VStack(alignment: .leading, spacing: 3) {
                            HStack {
                                Text(h.voice?.title ?? "no voice").font(.system(size: 13, weight: .semibold))
                                Text("\(h.ts.replacingOccurrences(of: "T", with: " ")) · \(String(format: "%.1fs", h.duration_s ?? 0)) · \((h.language ?? "").uppercased())")
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                            Text(h.text ?? "").font(.callout).foregroundStyle(.secondary).lineLimit(4).textSelection(.enabled)
                        }
                        Spacer()
                        Button { Task { await b.admin("play", ["name": h.name]) } } label: { Image(systemName: "hifispeaker") }
                            .buttonStyle(.borderless).help("Play via server (Mac speakers)")
                        Button {
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString(h.text ?? "", forType: .string)
                        } label: { Image(systemName: "doc.on.doc") }
                            .buttonStyle(.borderless).help("Copy spoken text")
                        Button {
                            if let url = b.outputURL(h.name) { NSWorkspace.shared.activateFileViewerSelecting([url]) }
                        } label: { Image(systemName: "folder") }
                            .buttonStyle(.borderless).help("Reveal in Finder")
                    }
                    .padding(.vertical, 4)
                }
            }
        }
    }
}

struct LogsView: View {
    @ObservedObject private var b = Backend.shared
    @State private var filter = ""
    @State private var follow = true

    var lines: [String] {
        let f = filter.lowercased()
        return f.isEmpty ? b.logs : b.logs.filter { $0.lowercased().contains(f) }
    }

    var body: some View {
        VStack(spacing: 8) {
            HStack {
                Text(b.state?.server.log_file ?? "").font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
                Spacer()
                TextField("Filter", text: $filter).textFieldStyle(.roundedBorder).frame(width: 220)
                Toggle("Follow", isOn: $follow).toggleStyle(.checkbox)
                Button {
                    if let f = b.state?.server.log_file { NSWorkspace.shared.open(URL(fileURLWithPath: f)) }
                } label: { Image(systemName: "arrow.up.forward.app") }.help("Open in Console")
            }
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        ForEach(Array(lines.enumerated()), id: \.offset) { i, l in
                            Text(l)
                                .font(.system(size: 11, design: .monospaced))
                                .foregroundStyle(color(for: l))
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .id(i)
                        }
                    }
                    .textSelection(.enabled)
                    .padding(8)
                }
                .background(RoundedRectangle(cornerRadius: 8).fill(Color(nsColor: .textBackgroundColor)))
                .onChange(of: b.logs.count) {
                    if follow, !lines.isEmpty { proxy.scrollTo(lines.count - 1, anchor: .bottom) }
                }
            }
        }
        .padding(12)
        .onAppear {
            b.logsVisible = true
            Task { try? await b.refreshLogs() }
        }
        .onDisappear { b.logsVisible = false }
    }

    func color(for line: String) -> Color {
        let l = line.lowercased()
        if l.contains("error") || l.contains("traceback") || l.contains("exception") { return .red }
        if l.contains("warn") { return .orange }
        return .primary
    }
}
