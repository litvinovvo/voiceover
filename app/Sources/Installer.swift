import AppKit
import Foundation
import ServiceManagement

let launchdLabel = "local.voiceover.mcp"

struct SystemInfo {
    let ramGB: Double
    let freeDiskGB: Double
    let macOS: String
    let chip: String

    static func current() -> SystemInfo {
        let ram = Double(ProcessInfo.processInfo.physicalMemory) / 1_073_741_824
        let home = FileManager.default.homeDirectoryForCurrentUser
        let free = (try? home.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]))?
            .volumeAvailableCapacityForImportantUsage.map { Double($0) / 1e9 } ?? 0
        var size = 0
        sysctlbyname("machdep.cpu.brand_string", nil, &size, nil, 0)
        var buf = [CChar](repeating: 0, count: max(size, 1))
        sysctlbyname("machdep.cpu.brand_string", &buf, &size, nil, 0)
        return SystemInfo(ramGB: ram, freeDiskGB: free,
                          macOS: ProcessInfo.processInfo.operatingSystemVersionString,
                          chip: String(cString: buf))
    }
}

struct MCPClient: Identifiable {
    let id: String
    let name: String
    let cli: String
    let addArgs: (String) -> [String]
    let removeArgs: [String]
    let checkArgs: [String]

    static let all: [MCPClient] = [
        MCPClient(id: "claude", name: "Claude Code", cli: "claude",
                  addArgs: { ["mcp", "add", "--transport", "http", "--scope", "user", "voiceover", $0] },
                  removeArgs: ["mcp", "remove", "voiceover", "--scope", "user"],
                  checkArgs: ["mcp", "get", "voiceover"]),
        MCPClient(id: "codex", name: "Codex CLI", cli: "codex",
                  addArgs: { ["mcp", "add", "voiceover", "--url", $0] },
                  removeArgs: ["mcp", "remove", "voiceover"],
                  checkArgs: ["mcp", "get", "voiceover"]),
    ]
}

@MainActor
final class Installer: ObservableObject {
    static let shared = Installer()

    @Published var clientPaths: [String: String] = [:]
    @Published var clientConnected: [String: Bool] = [:]
    @Published var loginItemEnabled = SMAppService.mainApp.status == .enabled

    let fm = FileManager.default
    let system = SystemInfo.current()

    var home: URL {
        fm.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/Voiceover")
    }
    var logDir: URL { home.appendingPathComponent("logs") }
    var agent: SMAppService { SMAppService.agent(plistName: "\(launchdLabel).plist") }
    @Published var serviceStatus: SMAppService.Status = .notRegistered
    var bundleVersion: String { Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0" }
    var bundleBuild: String { Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "0" }

    var setupDone: Bool {
        get { UserDefaults.standard.bool(forKey: "setupDone") }
        set { UserDefaults.standard.set(newValue, forKey: "setupDone"); objectWillChange.send() }
    }

    var needsMove: Bool {
        let path = Bundle.main.bundlePath
        return path.contains("/AppTranslocation/") || path.hasPrefix("/Volumes/")
    }

    var serviceLoaded: Bool { Self.run("/bin/launchctl", ["print", "gui/\(getuid())/\(launchdLabel)"]).status == 0 }

    @discardableResult
    nonisolated static func run(_ tool: String, _ args: [String], env: [String: String]? = nil) -> (status: Int32, output: String) {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: tool)
        p.arguments = args
        if let env { p.environment = env }
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = pipe
        do {
            try p.run()
        } catch {
            return (-1, error.localizedDescription)
        }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        return (p.terminationStatus, String(decoding: data, as: UTF8.self))
    }

    func clearQuarantine() {
        let path = Bundle.main.bundlePath
        if Self.run("/usr/bin/xattr", ["-p", "com.apple.quarantine", path]).status == 0 {
            Self.run("/usr/bin/xattr", ["-dr", "com.apple.quarantine", path])
            AppLog.write("cleared quarantine on \(path)")
        }
    }

    func refreshServiceStatus() {
        serviceStatus = agent.status
    }

    func installService() {
        guard !needsMove else { return }
        clearQuarantine()
        try? fm.createDirectory(at: logDir, withIntermediateDirectories: true)
        if agent.status != .enabled {
            do {
                try agent.register()
                AppLog.write("registered background service from \(Bundle.main.bundlePath)")
            } catch {
                AppLog.write("service register failed: \(error.localizedDescription)")
            }
        }
        refreshServiceStatus()
    }

    func stopService() {
        try? agent.unregister()
        refreshServiceStatus()
    }

    func restartService() {
        if agent.status != .enabled {
            installService()
        } else {
            Self.run("/bin/launchctl", ["kickstart", "-k", "gui/\(getuid())/\(launchdLabel)"])
        }
    }

    func openLoginItemsSettings() {
        SMAppService.openSystemSettingsLoginItems()
    }

    func ensureCurrent(runningBuild: String?) {
        guard setupDone, !needsMove else { return }
        if agent.status != .enabled {
            installService()
        } else if let v = runningBuild, v != bundleBuild {
            AppLog.write("server build \(v) != app \(bundleBuild), restarting")
            restartService()
        }
    }

    func moveToApplications() {
        let source = Bundle.main.bundleURL
        let system = URL(fileURLWithPath: "/Applications")
        let dir = fm.isWritableFile(atPath: system.path) ? system : fm.homeDirectoryForCurrentUser.appendingPathComponent("Applications")
        let dest = dir.appendingPathComponent("Voiceover.app")
        do {
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
            if fm.fileExists(atPath: dest.path) { try fm.trashItem(at: dest, resultingItemURL: nil) }
            let r = Self.run("/usr/bin/ditto", [source.path, dest.path])
            guard r.status == 0 else { throw BackendError.message(r.output) }
            Self.run("/usr/bin/xattr", ["-dr", "com.apple.quarantine", dest.path])
            let config = NSWorkspace.OpenConfiguration()
            config.createsNewApplicationInstance = true
            NSWorkspace.shared.openApplication(at: dest, configuration: config) { _, _ in
                Task { @MainActor in NSApp.terminate(nil) }
            }
        } catch {
            let alert = NSAlert()
            alert.messageText = "Couldn't move Voiceover"
            alert.informativeText = "Drag Voiceover.app into your Applications folder, then open it from there.\n\n\(error.localizedDescription)"
            alert.runModal()
        }
    }

    func setLoginItem(_ on: Bool) {
        do {
            if on { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
        } catch {
            AppLog.write("login item \(on ? "register" : "unregister") failed: \(error.localizedDescription)")
        }
        loginItemEnabled = SMAppService.mainApp.status == .enabled
    }

    nonisolated static func which(_ cli: String) -> String? {
        let r = run("/bin/zsh", ["-lc", "command -v \(cli)"])
        let path = r.output.split(separator: "\n").last.map(String.init)?.trimmingCharacters(in: .whitespaces) ?? ""
        return r.status == 0 && path.hasPrefix("/") ? path : nil
    }

    func refreshClients() {
        Task.detached {
            var paths: [String: String] = [:]
            var connected: [String: Bool] = [:]
            for c in MCPClient.all {
                guard let path = Installer.which(c.cli) else { continue }
                paths[c.id] = path
                connected[c.id] = Installer.run(path, c.checkArgs, env: Installer.loginEnv()).status == 0
            }
            let found = paths, linked = connected
            await MainActor.run {
                Installer.shared.clientPaths = found
                Installer.shared.clientConnected = linked
            }
        }
    }

    nonisolated static func loginEnv() -> [String: String] {
        var env = ProcessInfo.processInfo.environment
        let r = run("/bin/zsh", ["-lc", "printf %s \"$PATH\""])
        if r.status == 0, !r.output.isEmpty { env["PATH"] = r.output }
        return env
    }

    func connect(_ client: MCPClient, endpoint: String) async -> String? {
        guard let path = clientPaths[client.id] else { return "\(client.name) is not installed" }
        let r = await Task.detached { Installer.run(path, client.addArgs(endpoint), env: Installer.loginEnv()) }.value
        refreshClients()
        return r.status == 0 ? nil : r.output.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    func modelCacheDirs() -> [(URL, Double)] {
        let hub = fm.homeDirectoryForCurrentUser.appendingPathComponent(".cache/huggingface/hub")
        let repos = Catalog.bundled.models.map(\.repo) + Catalog.bundled.extras.map(\.repo)
        return repos.compactMap { repo in
            let dir = hub.appendingPathComponent("models--" + repo.replacingOccurrences(of: "/", with: "--"))
            guard fm.fileExists(atPath: dir.path) else { return nil }
            return (dir, Self.sizeGB(dir))
        }
    }

    nonisolated static func sizeGB(_ dir: URL) -> Double {
        guard let e = FileManager.default.enumerator(at: dir, includingPropertiesForKeys: [.totalFileAllocatedSizeKey]) else { return 0 }
        var total = 0
        for case let f as URL in e {
            total += (try? f.resourceValues(forKeys: [.totalFileAllocatedSizeKey]).totalFileAllocatedSize) ?? 0
        }
        return Double(total) / 1e9
    }

    func uninstall(removeModels: Bool, removeClients: Bool) {
        AppLog.write("uninstall (models: \(removeModels), clients: \(removeClients))")
        stopService()
        setLoginItem(false)
        if removeClients {
            for c in MCPClient.all {
                if let path = clientPaths[c.id] ?? Self.which(c.cli) {
                    Self.run(path, c.removeArgs, env: Self.loginEnv())
                }
            }
        }
        if removeModels {
            for (dir, _) in modelCacheDirs() { try? fm.removeItem(at: dir) }
        }
        try? fm.removeItem(at: home)
        try? fm.removeItem(at: fm.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/Voiceover"))
        UserDefaults.standard.removePersistentDomain(forName: Bundle.main.bundleIdentifier ?? "local.voiceover.app")
        NSWorkspace.shared.recycle([Bundle.main.bundleURL]) { _, _ in
            Task { @MainActor in NSApp.terminate(nil) }
        }
    }
}
