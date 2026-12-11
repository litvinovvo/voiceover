import AppKit
import SwiftUI

enum Tab: String, CaseIterable {
    case studio = "Studio", defaults = "Defaults", history = "Voice-overs", settings = "Settings", server = "Server", logs = "Logs"
    var icon: String {
        switch self {
        case .studio: return "slider.horizontal.3"
        case .defaults: return "person.wave.2"
        case .history: return "waveform"
        case .settings: return "gearshape"
        case .server: return "server.rack"
        case .logs: return "doc.plaintext"
        }
    }
}

struct MainView: View {
    @ObservedObject private var installer = Installer.shared

    var body: some View {
        Group {
            if installer.setupDone {
                TabsView()
            } else {
                SetupView()
            }
        }
        .frame(minWidth: 900, minHeight: 600)
        .onAppear { Backend.shared.start() }
        .background(WindowOpenerInstaller())
    }
}

struct TabsView: View {
    @AppStorage("tab") private var tab: Tab = .studio
    @ObservedObject private var b = Backend.shared

    var body: some View {
        VStack(spacing: 0) {
            if let st = b.state, !st.models.installed.contains(st.settings.model) {
                HStack {
                    Image(systemName: b.activeModel?.cloud == true ? "key.fill" : "arrow.down.circle.fill").foregroundStyle(.blue)
                    Text(b.activeModel?.cloud == true ? "The selected cloud model needs a Fish Audio API key."
                         : b.job("download")?.running == true ? "Downloading the speech model…" : "The selected speech model isn't downloaded.")
                    Spacer()
                    Button("Open Settings") { tab = .settings }
                }
                .padding(.horizontal, 14).padding(.vertical, 8)
                .background(Color.blue.opacity(0.1))
            }
            if Installer.shared.serviceStatus == .requiresApproval {
                HStack {
                    Image(systemName: "hand.raised.fill").foregroundStyle(.orange)
                    Text("macOS is blocking the Voiceover background server. Turn on Voiceover in Login Items & Extensions.")
                    Spacer()
                    Button("Open Settings") { Installer.shared.openLoginItemsSettings() }
                }
                .padding(.horizontal, 14).padding(.vertical, 8)
                .background(Color.orange.opacity(0.12))
            }
            if !b.online {
                HStack {
                    Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                    Text(b.serviceLoaded ? "Server is starting…" : "Voiceover server is not running.")
                    Spacer()
                    if !b.serviceLoaded { Button("Start server") { b.startService() } }
                }
                .padding(.horizontal, 14).padding(.vertical, 8)
                .background(Color.orange.opacity(0.12))
            }
            switch tab {
            case .studio: StudioView()
            case .defaults: DefaultsView()
            case .history: HistoryView()
            case .settings: SettingsView()
            case .server: ServerView()
            case .logs: LogsView()
            }
        }
        .toolbar {
            ToolbarItem(placement: .principal) {
                Picker("", selection: $tab) {
                    ForEach(Tab.allCases, id: \.self) { t in Text(t.rawValue).tag(t) }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
            }
            ToolbarItem(placement: .automatic) { ModelMenu(openSettings: { tab = .settings }) }
        }
    }
}

struct ModelMenu: View {
    @ObservedObject private var b = Backend.shared
    var openSettings: () -> Void

    var body: some View {
        let st = b.state
        let active = st.flatMap { s in Catalog.bundled.models.first { $0.id == s.settings.model } }
        let (status, color) = statusText
        Menu {
            Section("On this Mac") {
                ForEach(Catalog.bundled.local) { m in
                    let installed = st?.models.installed.contains(m.id) == true
                    let tooBig = m.min_ram_gb > Installer.shared.system.ramGB + 0.5
                    Button {
                        Task { await b.admin("model", ["model_id": m.id]) }
                    } label: {
                        if m.id == active?.id {
                            Label(m.name, systemImage: "checkmark")
                        } else if installed {
                            Text(m.name)
                        } else {
                            Text("\(m.name) — download \(gb(m.download_gb))" + (tooBig ? " (needs \(Int(m.min_ram_gb)) GB RAM)" : ""))
                        }
                    }
                    .disabled(m.id == active?.id || (!installed && b.job("download")?.running == true))
                }
            }
            Section("Fish Audio cloud") {
                ForEach(Catalog.bundled.cloud) { m in
                    Button {
                        if b.cloudKeySet { Task { await b.admin("model", ["model_id": m.id]) } } else { openSettings() }
                    } label: {
                        if m.id == active?.id {
                            Label(m.name, systemImage: "checkmark")
                        } else {
                            Text("\(m.name) — " + (b.cloudKeySet ? (m.price ?? "") : "add API key…"))
                        }
                    }
                    .disabled(m.id == active?.id)
                }
            }
            Divider()
            if st?.engine.tts_loaded == true {
                Button("Unload from memory") { Task { await b.admin("unload") } }
            } else if active?.cloud != true {
                Button("Load now") { Task { await b.admin("preload") } }
                    .disabled(!b.online || st?.engine.loading != nil || !(st.map { $0.models.installed.contains($0.settings.model) } ?? false))
            }
            Button("Manage models…", action: openSettings)
        } label: {
            Text(Image(systemName: "circle.fill")).foregroundColor(color).font(.system(size: 7))
                + Text("  " + (active?.name ?? "No model")).font(.caption.weight(.medium))
                + Text("  " + status).font(.caption).foregroundColor(.secondary)
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
        .help("Speech model: switch between local and Fish Audio cloud models, download, load or unload")
    }

    var statusText: (String, Color) {
        guard b.online, let st = b.state else { return ("offline", .red) }
        let e = st.engine
        if let job = b.job("download"), job.running {
            return (job.fraction.map { String(format: "downloading %.0f%%", $0 * 100) } ?? "downloading…", .blue)
        }
        if b.activeModel?.cloud == true {
            if !b.cloudKeySet { return ("needs API key", .orange) }
            if e.busy { return ("generating", .blue) }
            if e.playing { return ("playing", .blue) }
            return ("cloud", .green)
        }
        if !st.models.installed.contains(st.settings.model) { return ("not downloaded", .orange) }
        if e.loading != nil { return ("loading…", .blue) }
        if e.busy { return ("generating", .blue) }
        if e.playing { return ("playing", .blue) }
        if e.tts_loaded { return (String(format: "loaded · %.0f GB", e.active_memory_gb), .green) }
        return ("not loaded", .gray)
    }
}

struct WindowOpenerInstaller: View {
    @Environment(\.openWindow) private var openWindow
    var body: some View {
        Color.clear.frame(width: 0, height: 0).onAppear {
            WindowOpener.shared.open = { openWindow(id: "main") }
        }
    }
}

struct MenuContent: View {
    @ObservedObject private var b = Backend.shared
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        let e = b.state?.engine
        if !Installer.shared.setupDone {
            Button("Finish Setup…") { open() }
            Divider()
        }
        Text(!b.online ? "Server offline" : e?.loading != nil ? "Loading model…" : e?.busy == true ? "Generating…" : e?.tts_loaded == true ? "Ready (model loaded)" : "Idle (model unloaded)")
        if let h = b.state?.history.first {
            Text("Last: " + String((h.text ?? "").prefix(48)) + "…")
        }
        Divider()
        Button("Speak Clipboard") { speakClipboard() }.keyboardShortcut("v", modifiers: [.command, .shift])
        Button("Replay Last") { Task { _ = try? await b.toolText("replay") } }.disabled(b.state?.history.isEmpty ?? true)
        Button("Stop") { Task { await b.admin("stop") } }
        Divider()
        Toggle("Auto-play Agent Voice-overs", isOn: Binding(
            get: { b.state?.settings.autoplay ?? true },
            set: { v in Task { await b.admin("autoplay", ["value": v]) } }
        ))
        if e?.tts_loaded == true {
            Button("Unload Models") { Task { await b.admin("unload") } }
        } else {
            Button("Load TTS Model") { Task { await b.admin("preload") } }.disabled(!b.online)
        }
        Divider()
        Button("Open Voiceover…") { open() }.keyboardShortcut("o")
        if b.serviceLoaded {
            Button("Restart Server") { b.restartService() }
        } else {
            Button("Start Server") { b.startService() }
        }
        Divider()
        Button("Quit Voiceover") { NSApp.terminate(nil) }.keyboardShortcut("q")
    }

    func open() {
        openWindow(id: "main")
        NSApp.activate(ignoringOtherApps: true)
    }

    func speakClipboard() {
        guard let text = NSPasteboard.general.string(forType: .string), !text.isEmpty else { return }
        Task { _ = try? await b.toolText("speak", ["text": text, "clean": true, "play": true]); b.poll() }
    }
}

@MainActor
final class WindowOpener {
    static let shared = WindowOpener()
    var open: (() -> Void)?
}

enum AppLog {
    static let url: URL = {
        let dir = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/Voiceover")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("app.log")
    }()

    static func write(_ message: String) {
        let line = "\(ISO8601DateFormatter().string(from: Date())) pid \(getpid()) \(message)\n"
        if let h = try? FileHandle(forWritingTo: url) {
            h.seekToEndOfFile()
            h.write(Data(line.utf8))
            try? h.close()
        } else {
            try? line.write(to: url, atomically: true, encoding: .utf8)
        }
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    private var signalSources: [DispatchSourceSignal] = []

    func applicationDidFinishLaunching(_ notification: Notification) {
        ProcessInfo.processInfo.disableAutomaticTermination("Voiceover lives in the menu bar")
        ProcessInfo.processInfo.disableSuddenTermination()
        AppLog.write("launched")
        for sig in [SIGTERM, SIGHUP, SIGINT] {
            signal(sig, SIG_IGN)
            let src = DispatchSource.makeSignalSource(signal: sig, queue: .main)
            src.setEventHandler {
                AppLog.write("received signal \(sig), exiting")
                exit(0)
            }
            src.resume()
            signalSources.append(src)
        }
        NotificationCenter.default.addObserver(forName: NSWindow.willCloseNotification, object: nil, queue: .main) { n in
            let title = (n.object as? NSWindow)?.title ?? "?"
            AppLog.write("window closed: \(title)")
        }
        Task { @MainActor in
            let installer = Installer.shared
            Backend.shared.start()
            if !installer.setupDone || installer.needsMove {
                WindowOpener.shared.open?()
                NSApp.activate(ignoringOtherApps: true)
            }
            try? await Task.sleep(for: .seconds(5))
            if !Backend.shared.online { installer.ensureCurrent(runningBuild: nil) }
        }
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        let ev = NSApp.currentEvent
        let how: String
        if let ev, ev.type == .keyDown {
            how = "key \(ev.modifierFlags.contains(.command) ? "cmd+" : "")\(ev.charactersIgnoringModifiers ?? "")"
        } else if let ev {
            how = "event type \(ev.type.rawValue)"
        } else {
            how = "no event (system/AppleEvent quit, e.g. logout, update or `osascript quit`)"
        }
        AppLog.write("terminate requested: \(how)")
        return .terminateNow
    }

    func applicationWillTerminate(_ notification: Notification) {
        AppLog.write("terminating")
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if !flag {
            Task { @MainActor in
                WindowOpener.shared.open?()
                NSApp.activate(ignoringOtherApps: true)
            }
        }
        return true
    }
}

@main
struct VoiceoverApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var delegate
    @ObservedObject private var b = Backend.shared

    var body: some Scene {
        Window("Voiceover", id: "main") {
            MainView()
        }
        .defaultSize(width: 1180, height: 780)

        MenuBarExtra {
            MenuContent()
        } label: {
            Image(systemName: b.state?.engine.busy == true ? "waveform.circle.fill" : (b.online ? "waveform" : "waveform.slash"))
        }
    }
}
