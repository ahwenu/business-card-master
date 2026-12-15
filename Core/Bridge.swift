import Foundation

/// Mac で動く Claude ブリッジ（bridge/server.py）との通信。
/// いまは Mac の Claude Code（claude -p）で答えを作る。あとで API に差し替えるときは、ここだけ変える。
@MainActor
final class Bridge: ObservableObject {
    static let shared = Bridge()

    @Published var baseURL: String = UserDefaults.standard.string(forKey: "bridge.url") ?? BridgeDefaults.url {
        didSet { UserDefaults.standard.set(baseURL, forKey: "bridge.url") }
    }
    @Published var token: String = UserDefaults.standard.string(forKey: "bridge.token") ?? BridgeDefaults.token {
        didSet { UserDefaults.standard.set(token, forKey: "bridge.token") }
    }
    @Published private(set) var reachable: Bool?
    @Published private(set) var busy = 0

    struct BridgeError: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    private lazy var session: URLSession = {
        let c = URLSessionConfiguration.default
        c.timeoutIntervalForRequest = 180
        c.timeoutIntervalForResource = 240
        c.waitsForConnectivity = false
        return URLSession(configuration: c)
    }()

    func url(_ path: String) throws -> URL {
        let base = baseURL.trimmingCharacters(in: .whitespaces).trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard let u = URL(string: base + path) else { throw BridgeError(message: "ブリッジの URL が正しくありません") }
        return u
    }

    /// JSON を POST して JSON を受け取る
    func post(_ path: String, _ body: [String: Any], timeout: TimeInterval = 180) async throws -> [String: Any] {
        var req = URLRequest(url: try url(path))
        req.httpMethod = "POST"
        req.timeoutInterval = timeout
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue(token, forHTTPHeaderField: "X-Token")
        req.httpBody = try JSONSerialization.data(withJSONObject: body)
        return try await send(req)
    }

    func get(_ path: String, timeout: TimeInterval = 40) async throws -> [String: Any] {
        var req = URLRequest(url: try url(path))
        req.timeoutInterval = timeout
        req.setValue(token, forHTTPHeaderField: "X-Token")
        return try await send(req)
    }

    private func send(_ req: URLRequest) async throws -> [String: Any] {
        busy += 1
        defer { busy -= 1 }
        do {
            let (data, resp) = try await session.data(for: req)
            reachable = true
            let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
            if let code = (resp as? HTTPURLResponse)?.statusCode, code >= 400 {
                throw BridgeError(message: json["error"] as? String ?? "ブリッジがエラーを返しました（\(code)）")
            }
            return json
        } catch let e as BridgeError {
            throw e
        } catch {
            if (error as NSError).code != NSURLErrorTimedOut { reachable = false }
            throw BridgeError(message: "Mac のブリッジにつながりません。同じ Wi-Fi か、Mac で bridge/start.sh が動いているか確認してください。")
        }
    }

    /// Claude に聞く。fast は短い答え向け（Haiku）。web を許すとウェブ検索も使う。
    func ask(_ prompt: String, system: String? = nil, fast: Bool = false, web: Bool = false) async throws -> String {
        var body: [String: Any] = ["prompt": prompt, "fast": fast, "web": web]
        if let system { body["system"] = system }
        let json = try await post("/ask", body)
        guard let text = json["text"] as? String else { throw BridgeError(message: "Claude の答えが空でした") }
        return text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Claude に JSON で答えさせる（コードブロックで囲まれていても取り出す）
    func askJSON(_ prompt: String, system: String? = nil, fast: Bool = false, web: Bool = false) async throws -> Any {
        let text = try await ask(prompt, system: system, fast: fast, web: web)
        let trimmed: String = {
            if let s = text.firstIndex(where: { $0 == "{" || $0 == "[" }),
               let e = text.lastIndex(where: { $0 == "}" || $0 == "]" }), s <= e {
                return String(text[s...e])
            }
            return text
        }()
        guard let data = trimmed.data(using: .utf8), let obj = try? JSONSerialization.jsonObject(with: data) else {
            throw BridgeError(message: "Claude の答えを読み取れませんでした")
        }
        return obj
    }

    func ping() async {
        do {
            let j = try await get("/health", timeout: 5)
            reachable = (j["ok"] as? Bool) == true
        } catch {
            reachable = false
        }
    }
}
