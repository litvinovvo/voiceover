import AVFoundation
import AppKit
import Foundation

let serverBase = "http://127.0.0.1:8787"

enum BackendError: LocalizedError {
    case message(String)
    var errorDescription: String? {
        switch self {
        case .message(let m): return m
        }
    }
}

struct VoiceRef: Codable, Hashable {
    let id: String
    let title: String
}

struct Voice: Codable, Identifiable, Hashable {
    let id: String
    let title: String
    var language: String?
    var description: String?
    var tags: [String]?
    var author: String?
    var uses: Int?
    var likes: Int?
    var source: String?
    var has_cover: Bool?
    var ref_text: String?
}

struct VoiceList: Codable {
    let total: Int
    let defaults: [String: String?]
    let voices: [Voice]
}

struct SpeakResult: Codable, Identifiable {
    var id: String { name ?? UUID().uuidString }
    var file: String?
    var name: String?
    var duration_s: Double?
    var generation_s: Double?
    var first_audio_s: Double?
    var realtime_x: Double?
    var played: Bool?
    var url: String?
    var language: String?
    var voice: VoiceRef?
    var text: String?
    var cancelled: Bool?
}

struct CleanResult: Codable {
    let language: String
    let text: String
}

struct ServerInfo: Codable {
    let pid: Int
    var version: String?
    var build: String?
    let uptime_s: Int
    let endpoint: String
    let launchd: Bool
    let tts_model: String
    let stt_model: String
    let output_dir: String
    let log_file: String
    var home: String?
    var ram_gb: Double?
}

struct EngineInfo: Codable {
    let tts_loaded: Bool
    var tts_model: String?
    var loading: String?
    var queued: Int?
    let stt_loaded: Bool
    let busy: Bool
    let playing: Bool
    let idle_seconds: Int
    let idle_unload_seconds: Int
    let active_memory_gb: Double
}

struct TTSParams: Codable, Equatable {
    var temperature: Double = 1.0
    var top_p: Double = 0.9
    var top_k: Int? = nil
    var speed: Double = 1.0
    var seed: Int? = nil
    var clean: Bool = true

    var json: [String: Any] {
        ["temperature": temperature, "top_p": top_p, "top_k": top_k as Any? ?? NSNull(), "speed": speed,
         "seed": seed as Any? ?? NSNull(), "clean": clean]
    }
}

struct SettingsInfo: Codable {
    let autoplay: Bool
    let defaults: [String: VoiceRef?]
    var params: [String: TTSParams]?
    var model_defaults: TTSParams?
    var denoise: [String]?
    var model: String
    var languages: [String]
    var library_languages: [String]?
    var voices_per_language: Int
}

struct ModelEntry: Codable, Identifiable, Hashable {
    let id: String
    let repo: String
    let family: String
    let name: String
    let download_gb: Double
    let memory_gb: Double
    let min_ram_gb: Double
    let summary: String
    var provider: String?
    var price: String?
    var params: [String]?

    var cloud: Bool { provider != nil }
    func supports(_ param: String) -> Bool { params?.contains(param) ?? true }
}

struct CloudInfo: Codable {
    let key_set: Bool
    var key_hint: String?
    var from_env: Bool?
    var key_page: String?
    var balance: String?
    var balance_status: String?
    var note: String?
    var error: String?
}

struct ExtraEntry: Codable, Hashable {
    let id: String
    let repo: String
    let download_gb: Double
    let summary: String
}

struct Catalog: Codable {
    let models: [ModelEntry]
    let extras: [ExtraEntry]
    let languages: [String: String]

    static let bundled: Catalog = {
        let url = Bundle.main.resourceURL!.appendingPathComponent("catalog.json")
        guard let data = try? Data(contentsOf: url), let c = try? JSONDecoder().decode(Catalog.self, from: data) else {
            return Catalog(models: [], extras: [], languages: ["en": "English"])
        }
        return c
    }()

    static let languageOrder = ["en", "zh", "ja", "ko", "es", "pt", "fr", "de", "it", "ru", "uk", "pl", "cs", "nl", "sv", "tr", "ar", "fa", "hi", "id", "vi", "th"]

    func name(_ code: String) -> String { languages[code] ?? code.uppercased() }

    var local: [ModelEntry] { models.filter { !$0.cloud } }
    var cloud: [ModelEntry] { models.filter(\.cloud) }

    func recommended(ramGB: Double) -> ModelEntry? {
        local.first { $0.min_ram_gb <= ramGB + 0.5 } ?? local.last
    }
}

struct ModelsInfo: Codable {
    let catalog: [ModelEntry]
    let installed: [String]
    let recommended: String
}

struct JobInfo: Codable, Hashable {
    let kind: String
    let label: String
    let phase: String
    let state: String
    let done: Int
    let total: Int
    let error: String?
    let lines: [String]
    let elapsed_s: Int

    var running: Bool { state == "running" }
    var fraction: Double? { total > 0 ? min(1, Double(done) / Double(total)) : nil }
}

struct ActivityItem: Codable, Hashable {
    let ts: String
    let tool: String
    let ms: Int
    let ok: Bool
    let detail: String
}

struct HistoryItem: Codable, Identifiable, Hashable {
    var id: String { name }
    let ts: String
    let name: String
    var voice: VoiceRef?
    var language: String?
    var text: String?
    var duration_s: Double?
    var generation_s: Double?
}

struct AdminState: Codable {
    let server: ServerInfo
    let engine: EngineInfo
    let settings: SettingsInfo
    let models: ModelsInfo
    var cloud: CloudInfo?
    let language_names: [String: String]
    let jobs: [String: JobInfo]
    let voices: [String: Int]
    let activity: [ActivityItem]
    let history: [HistoryItem]
}

@MainActor
final class Backend: ObservableObject {
    static let shared = Backend()

    @Published var state: AdminState?
    @Published var online = false
    @Published var logs: [String] = []
    @Published var serviceLoaded = false
    @Published var lastError: String?

    var logsVisible = false
    private var rpcId = 0
    private var timer: Timer?
    private var polling = false

    func start() {
        guard timer == nil else { return }
        poll()
        timer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { _ in
            Task { @MainActor in Backend.shared.poll() }
        }
    }

    private var checkedBuild = false

    func poll() {
        guard !polling else { return }
        polling = true
        Task {
            defer { polling = false }
            do {
                state = try await getJSON("/admin/state", as: AdminState.self)
                online = true
                if !checkedBuild {
                    checkedBuild = true
                    Installer.shared.ensureCurrent(runningBuild: state?.server.build ?? "")
                }
                if logsVisible { try await refreshLogs() }
            } catch {
                online = false
            }
            serviceLoaded = Installer.shared.serviceLoaded
            Installer.shared.refreshServiceStatus()
        }
    }

    func refreshLogs() async throws {
        struct Logs: Codable { let lines: [String] }
        logs = try await getJSON("/admin/logs?n=800", as: Logs.self).lines
    }

    func getJSON<T: Decodable>(_ path: String, as: T.Type) async throws -> T {
        let (data, resp) = try await URLSession.shared.data(from: URL(string: serverBase + path)!)
        if let http = resp as? HTTPURLResponse, http.statusCode != 200 {
            throw BackendError.message("HTTP \(http.statusCode) for \(path)")
        }
        return try JSONDecoder().decode(T.self, from: data)
    }

    @discardableResult
    func admin(_ action: String, _ extra: [String: Any] = [:]) async -> Bool {
        var req = URLRequest(url: URL(string: serverBase + "/admin/action")!)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue("1", forHTTPHeaderField: "X-Voiceover")
        var body = extra
        body["action"] = action
        req.httpBody = try? JSONSerialization.data(withJSONObject: body)
        do {
            let (data, resp) = try await URLSession.shared.data(for: req)
            if let http = resp as? HTTPURLResponse, http.statusCode != 200 {
                let message = (try? JSONSerialization.jsonObject(with: data) as? [String: Any])?["error"] as? String
                lastError = message ?? "\(action) failed: HTTP \(http.statusCode)"
                poll()
                return false
            }
        } catch {
            lastError = "\(action) failed: \(error.localizedDescription)"
            poll()
            return false
        }
        lastError = nil
        poll()
        return true
    }

    func toolText(_ name: String, _ args: [String: Any?] = [:]) async throws -> String {
        rpcId += 1
        var req = URLRequest(url: URL(string: serverBase + "/mcp")!)
        req.httpMethod = "POST"
        req.timeoutInterval = 1800
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue("application/json, text/event-stream", forHTTPHeaderField: "Accept")
        let cleanArgs = args.compactMapValues { $0 }
        let payload: [String: Any] = [
            "jsonrpc": "2.0", "id": rpcId, "method": "tools/call",
            "params": ["name": name, "arguments": cleanArgs],
        ]
        req.httpBody = try JSONSerialization.data(withJSONObject: payload)
        let (data, _) = try await URLSession.shared.data(for: req)
        guard let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw BackendError.message("bad response from server")
        }
        if let err = obj["error"] as? [String: Any] {
            throw BackendError.message(err["message"] as? String ?? "MCP error")
        }
        let result = obj["result"] as? [String: Any] ?? [:]
        let text = (result["content"] as? [[String: Any]] ?? []).compactMap { $0["text"] as? String }.joined(separator: "\n")
        if result["isError"] as? Bool == true {
            throw BackendError.message(text.isEmpty ? "tool error" : text)
        }
        return text
    }

    func tool<T: Decodable>(_ name: String, _ args: [String: Any?] = [:], as: T.Type) async throws -> T {
        let text = try await toolText(name, args)
        return try JSONDecoder().decode(T.self, from: Data(text.utf8))
    }

    func tagCounts(language: String) async throws -> [(String, Int)] {
        let text = try await toolText("voice_tags", ["language": language])
        guard let obj = try JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any],
              let tags = obj["tags"] as? [[Any]] else { return [] }
        return tags.compactMap { pair in
            guard pair.count == 2, let t = pair[0] as? String, let n = pair[1] as? Int else { return nil }
            return (t, n)
        }
    }

    func outputURL(_ name: String) -> URL? {
        guard let dir = state?.server.output_dir else { return nil }
        return URL(fileURLWithPath: dir).appendingPathComponent(name)
    }

    var languages: [String] { state?.settings.languages ?? ["en"] }

    var activeModel: ModelEntry? { state.flatMap { s in Catalog.bundled.models.first { $0.id == s.settings.model } } }
    var cloudKeySet: Bool { state?.cloud?.key_set == true }

    var libraryLanguages: [String] {
        let counts = state?.voices ?? [:]
        let present = counts.filter { $0.key != "custom" && $0.value > 0 }.map(\.key)
        let known = Catalog.languageOrder.filter(present.contains)
        return known + present.filter { !known.contains($0) }.sorted()
    }

    func languageName(_ code: String) -> String {
        state?.language_names[code] ?? Catalog.bundled.name(code)
    }

    func job(_ kind: String) -> JobInfo? { state?.jobs[kind] }

    func startService() {
        Installer.shared.installService()
        poll()
    }

    func stopService() {
        Installer.shared.stopService()
        poll()
    }

    func restartService() {
        Installer.shared.restartService()
        poll()
    }
}

@MainActor
final class LocalPlayer: ObservableObject {
    static let shared = LocalPlayer()
    @Published var playingKey: String?
    private var player: AVPlayer?
    private var endObserver: NSObjectProtocol?

    func toggle(key: String, url: URL) {
        if playingKey == key {
            stop()
            return
        }
        stop()
        let item = AVPlayerItem(url: url)
        let p = AVPlayer(playerItem: item)
        endObserver = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemDidPlayToEndTime, object: item, queue: .main
        ) { _ in
            Task { @MainActor in LocalPlayer.shared.playingKey = nil }
        }
        player = p
        playingKey = key
        p.play()
    }

    func stop() {
        player?.pause()
        player = nil
        if let o = endObserver { NotificationCenter.default.removeObserver(o) }
        endObserver = nil
        playingKey = nil
    }
}

func formatDuration(_ s: Int) -> String {
    if s < 60 { return "\(s)s" }
    if s < 3600 { return "\(s / 60)m \(s % 60)s" }
    return "\(s / 3600)h \((s % 3600) / 60)m"
}

func formatUses(_ n: Int?) -> String {
    let n = n ?? 0
    if n >= 1_000_000 { return String(format: "%.1fM", Double(n) / 1_000_000) }
    if n >= 1000 { return "\(n / 1000)k" }
    return "\(n)"
}
