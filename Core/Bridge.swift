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
        var unreachable = false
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

    /// 保存した URL で Mac が見つからないとき（Mac の名前が変わったときなど）に試す URL
    private var alternates: [String] {
        let current = normalized(baseURL)
        return [BridgeDefaults.url].map(normalized).filter { !$0.isEmpty && $0 != current }
    }

    private func normalized(_ s: String) -> String {
        s.trimmingCharacters(in: .whitespaces).trimmingCharacters(in: CharacterSet(charactersIn: "/"))
    }

    /// Mac そのものが見つからない・つながらない（URL を変えれば直るかもしれない）エラー
    private static func hostUnreachable(_ error: Error) -> Bool {
        [NSURLErrorCannotFindHost, NSURLErrorDNSLookupFailed, NSURLErrorCannotConnectToHost, NSURLErrorTimedOut].contains((error as NSError).code)
    }

    /// 送る。保存した URL で Mac が見つからなければ、既定の URL でも試し、つながったらそちらに切り替える
    private func send(_ req: URLRequest) async throws -> [String: Any] {
        do {
            return try await sendOnce(req)
        } catch let e as BridgeError where e.unreachable {
            let current = normalized(baseURL)
            guard let original = req.url?.absoluteString, original.hasPrefix(current) else { throw e }
            let path = String(original.dropFirst(current.count))
            for alt in alternates {
                guard let u = URL(string: alt + path) else { continue }
                var retry = req
                retry.url = u
                if let json = try? await sendOnce(retry) {
                    baseURL = alt
                    return json
                }
            }
            throw e
        }
    }

    private func sendOnce(_ req: URLRequest) async throws -> [String: Any] {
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
            throw BridgeError(message: "Mac のブリッジにつながりません（\(baseURL)）。同じ Wi-Fi か、Mac で bridge/start.sh が動いているか、設定のブリッジの URL が今の Mac の名前か確認してください。",
                              unreachable: Self.hostUnreachable(error))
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

    /// 今の URL で Mac が答えなければ、既定の URL を試し、答えた方に切り替える。
    /// Mac の名前が変わると、古い名前は「見つからない」ではなく時間切れになることが多いので、送る前にここで確かめる
    func resolve() async {
        if await answers(normalized(baseURL)) { reachable = true; return }
        for alt in alternates where await answers(alt) {
            baseURL = alt
            reachable = true
            return
        }
        reachable = false
    }

    private func answers(_ base: String) async -> Bool {
        guard let u = URL(string: base + "/health") else { return false }
        var req = URLRequest(url: u)
        req.timeoutInterval = 4
        req.setValue(token, forHTTPHeaderField: "X-Token")
        guard let (data, resp) = try? await session.data(for: req),
              (resp as? HTTPURLResponse)?.statusCode == 200,
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return false }
        return json["ok"] as? Bool == true
    }
}
