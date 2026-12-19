import Foundation

typealias JSON = [String: Any]

struct APIError: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

struct ChatTurn {
    enum Role { case user, assistant }
    var role: Role
    var text: String
}

/// OpenAI (Responses API) / Anthropic (Messages API) / Google (Gemini API) / DashScope (OpenAI 互換) を
/// 生 HTTP で叩く。テキストのストリーミングだけに絞った Tessera の移植。
struct ProviderClient {
    let provider: Provider
    let apiKey: String
    let dashScopeHost: String

    @MainActor init(_ provider: Provider, settings: AISettings) {
        self.provider = provider
        apiKey = settings.key(for: provider)
        dashScopeHost = settings.dashScopeHost
    }

    private var base: String {
        switch provider {
        case .openai: "https://api.openai.com/v1"
        case .anthropic: "https://api.anthropic.com/v1"
        case .google: "https://generativelanguage.googleapis.com/v1beta"
        case .dashscope: dashScopeHost + "/compatible-mode/v1"
        }
    }

    // MARK: HTTP

    private func makeRequest(_ path: String, method: String = "POST", body: Data? = nil,
                             headers: [String: String] = [:], timeout: TimeInterval = 120) throws -> URLRequest {
        guard !apiKey.isEmpty else { throw APIError("\(provider.title) の API キーが設定されていません。設定タブから入力してください。") }
        guard let url = URL(string: base + path) else { throw APIError("エンドポイント URL が不正です") }
        var req = URLRequest(url: url, timeoutInterval: timeout)
        req.httpMethod = method
        switch provider {
        case .openai, .dashscope: req.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        case .anthropic:
            req.setValue(apiKey, forHTTPHeaderField: "x-api-key")
            req.setValue("2023-06-01", forHTTPHeaderField: "anthropic-version")
        case .google: req.setValue(apiKey, forHTTPHeaderField: "x-goog-api-key")
        }
        if let body {
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.httpBody = body
        }
        for (k, v) in headers { req.setValue(v, forHTTPHeaderField: k) }
        return req
    }

    private func send(_ req: URLRequest) async throws -> JSON {
        let (data, resp) = try await URLSession.shared.data(for: req)
        let status = (resp as? HTTPURLResponse)?.statusCode ?? 0
        let obj = (try? JSONSerialization.jsonObject(with: data)) as? JSON
        guard (200..<300).contains(status) else { throw error(from: obj, status: status, raw: data) }
        guard let obj else { throw APIError("サーバーの応答を解析できませんでした") }
        return obj
    }

    private func error(from obj: JSON?, status: Int, raw: Data) -> APIError {
        let e = obj?["error"] as? JSON
        let msg = e?["message"] as? String ?? obj?["message"] as? String
            ?? String(data: raw.prefix(400), encoding: .utf8) ?? ""
        var hint = ""
        switch status {
        case 401: hint = "\n→ \(provider.title) の API キーが無効です。"
        case 402: hint = "\n→ アカウントの残高・支払い設定を確認してください。"
        case 403: hint = "\n→ このモデルへのアクセス権がありません。"
        case 404: hint = "\n→ モデル名が見つかりません。"
        case 429: hint = "\n→ レート制限または利用上限に達しました。"
        case 529: hint = "\n→ \(provider.title) が混み合っています。"
        default: break
        }
        return APIError("HTTP \(status): " + msg + hint)
    }

    private func sse(_ req: URLRequest) -> AsyncThrowingStream<JSON, Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    let (bytes, resp) = try await URLSession.shared.bytes(for: req)
                    let status = (resp as? HTTPURLResponse)?.statusCode ?? 0
                    if !(200..<300).contains(status) {
                        var data = Data()
                        for try await b in bytes { data.append(b); if data.count > 20_000 { break } }
                        throw error(from: (try? JSONSerialization.jsonObject(with: data)) as? JSON, status: status, raw: data)
                    }
                    for try await line in bytes.lines {
                        guard line.hasPrefix("data:") else { continue }
                        let payload = line.dropFirst(5).trimmingCharacters(in: .whitespaces)
                        if payload == "[DONE]" { break }
                        guard let d = payload.data(using: .utf8),
                              let obj = (try? JSONSerialization.jsonObject(with: d)) as? JSON else { continue }
                        continuation.yield(obj)
                    }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    // MARK: Chat

    /// 応答テキストの差分を流す
    func streamChat(model: String, system: String, turns: [ChatTurn], maxTokens: Int = 1024) -> AsyncThrowingStream<String, Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    switch provider {
                    case .openai: try await openAIChat(model, system, turns, maxTokens) { continuation.yield($0) }
                    case .anthropic: try await anthropicChat(model, system, turns, maxTokens) { continuation.yield($0) }
                    case .google: try await geminiChat(model, system, turns, maxTokens) { continuation.yield($0) }
                    case .dashscope: try await openAICompatibleChat(model, system, turns, maxTokens) { continuation.yield($0) }
                    }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    /// 全文をまとめて返す（翻訳などの単発用途）
    func complete(model: String, system: String, user: String, maxTokens: Int = 1024) async throws -> String {
        var text = ""
        for try await delta in streamChat(model: model, system: system, turns: [ChatTurn(role: .user, text: user)], maxTokens: maxTokens) {
            text += delta
        }
        return text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func openAIChat(_ model: String, _ system: String, _ turns: [ChatTurn], _ maxTokens: Int, emit: (String) -> Void) async throws {
        let input: [JSON] = turns.map { ["role": $0.role == .user ? "user" : "assistant", "content": $0.text] }
        var body: JSON = ["model": model, "input": input, "stream": true, "store": false, "max_output_tokens": maxTokens]
        if !system.isEmpty { body["instructions"] = system }
        if ["gpt-5", "gpt-6", "o1", "o3", "o4"].contains(where: { model.hasPrefix($0) }) {
            body["reasoning"] = ["effort": "low"]
        }
        let req = try makeRequest("/responses", body: JSONSerialization.data(withJSONObject: body))
        for try await ev in sse(req) {
            switch ev["type"] as? String ?? "" {
            case "response.output_text.delta":
                if let d = ev["delta"] as? String { emit(d) }
            case "response.failed":
                let e = (ev["response"] as? JSON)?["error"] as? JSON
                throw APIError(e?["message"] as? String ?? "応答の生成に失敗しました")
            case "error":
                throw APIError(ev["message"] as? String ?? "エラーが発生しました")
            default: break
            }
        }
    }

    /// DashScope の OpenAI 互換 chat/completions
    private func openAICompatibleChat(_ model: String, _ system: String, _ turns: [ChatTurn], _ maxTokens: Int, emit: (String) -> Void) async throws {
        var messages: [JSON] = []
        if !system.isEmpty { messages.append(["role": "system", "content": system]) }
        messages += turns.map { ["role": $0.role == .user ? "user" : "assistant", "content": $0.text] }
        let body: JSON = ["model": model, "messages": messages, "stream": true, "max_tokens": maxTokens]
        let req = try makeRequest("/chat/completions", body: JSONSerialization.data(withJSONObject: body))
        for try await ev in sse(req) {
            if let e = ev["error"] as? JSON { throw APIError(e["message"] as? String ?? "エラーが発生しました") }
            let delta = ((ev["choices"] as? [JSON])?.first?["delta"] as? JSON)?["content"] as? String
            if let delta, !delta.isEmpty { emit(delta) }
        }
    }

    private func anthropicChat(_ model: String, _ system: String, _ turns: [ChatTurn], _ maxTokens: Int, emit: (String) -> Void) async throws {
        var messages: [JSON] = turns.map { ["role": $0.role == .user ? "user" : "assistant", "content": $0.text] }
        while messages.first?["role"] as? String == "assistant" { messages.removeFirst() }
        var body: JSON = ["model": model, "messages": messages, "stream": true, "max_tokens": maxTokens]
        if !system.isEmpty { body["system"] = system }
        let modern = ["claude-opus-5", "claude-sonnet-5", "claude-fable", "claude-mythos", "claude-opus-4-7", "claude-opus-4-8"]
            .contains { model.hasPrefix($0) }
        if modern { body["output_config"] = ["effort": "low"] }
        let req = try makeRequest("/messages", body: JSONSerialization.data(withJSONObject: body))
        for try await ev in sse(req) {
            switch ev["type"] as? String ?? "" {
            case "content_block_delta":
                let d = ev["delta"] as? JSON ?? [:]
                if d["type"] as? String == "text_delta", let t = d["text"] as? String { emit(t) }
            case "error":
                let e = ev["error"] as? JSON
                throw APIError(e?["message"] as? String ?? "エラーが発生しました")
            default: break
            }
        }
    }

    private func geminiChat(_ model: String, _ system: String, _ turns: [ChatTurn], _ maxTokens: Int, emit: (String) -> Void) async throws {
        var config: JSON = ["maxOutputTokens": maxTokens]
        if model.hasPrefix("gemini-3") { config["thinkingConfig"] = ["thinkingLevel": "low"] }
        var body: JSON = [
            "contents": turns.map { ["role": $0.role == .user ? "user" : "model", "parts": [["text": $0.text]]] },
            "generationConfig": config,
        ]
        if !system.isEmpty { body["systemInstruction"] = ["parts": [["text": system]]] }
        let req = try makeRequest("/models/\(model):streamGenerateContent?alt=sse", body: JSONSerialization.data(withJSONObject: body))
        for try await ev in sse(req) {
            if let e = ev["error"] as? JSON { throw APIError(e["message"] as? String ?? "エラーが発生しました") }
            guard let cand = (ev["candidates"] as? [JSON])?.first else { continue }
            for part in (cand["content"] as? JSON)?["parts"] as? [JSON] ?? [] {
                guard part["thought"] as? Bool != true, let text = part["text"] as? String, !text.isEmpty else { continue }
                emit(text)
            }
        }
    }

    // MARK: 関数呼び出し

    struct FunctionSpec {
        let name: String
        let description: String
        let parameters: JSON?      // Gemini の OpenAPI 形式のスキーマ
    }

    struct FunctionCall {
        let name: String
        let args: JSON
    }

    /// 関数呼び出し（tool use）を求めて、呼ぶ関数を返す。音声コマンドの解釈用で、Gemini のみ対応。
    func callFunctions(model: String, system: String, user: String, functions: [FunctionSpec],
                       maxTokens: Int = 1024, timeout: TimeInterval = 10) async throws -> [FunctionCall] {
        guard provider == .google else { throw APIError("関数呼び出しは Gemini のみ対応しています") }
        var config: JSON = ["maxOutputTokens": maxTokens]
        if model.hasPrefix("gemini-3") { config["thinkingConfig"] = ["thinkingLevel": "low"] }
        let declarations = functions.map { f -> JSON in
            var d: JSON = ["name": f.name, "description": f.description]
            if let p = f.parameters { d["parameters"] = p }
            return d
        }
        let body: JSON = [
            "systemInstruction": ["parts": [["text": system]]],
            "contents": [["role": "user", "parts": [["text": user]]]],
            "tools": [["functionDeclarations": declarations]],
            "toolConfig": ["functionCallingConfig": ["mode": "ANY"]],
            "generationConfig": config,
        ]
        let req = try makeRequest("/models/\(model):generateContent", body: JSONSerialization.data(withJSONObject: body), timeout: timeout)
        let obj = try await send(req)
        guard let cand = (obj["candidates"] as? [JSON])?.first else { return [] }
        return ((cand["content"] as? JSON)?["parts"] as? [JSON] ?? []).compactMap { part in
            guard let call = part["functionCall"] as? JSON, let name = call["name"] as? String else { return nil }
            return FunctionCall(name: name, args: call["args"] as? JSON ?? [:])
        }
    }

    // MARK: Models

    func listModels() async throws -> [String] {
        switch provider {
        case .openai:
            let obj = try await send(makeRequest("/models", method: "GET", timeout: 20))
            let skip = ["image", "audio", "realtime", "transcribe", "tts", "search", "embedding", "moderation", "instruct"]
            return (obj["data"] as? [JSON] ?? []).compactMap { $0["id"] as? String }
                .filter { id in ["gpt-", "o1", "o3", "o4", "chatgpt"].contains { id.hasPrefix($0) } && !skip.contains { id.contains($0) } }
                .sorted()
        case .anthropic:
            let obj = try await send(makeRequest("/models?limit=100", method: "GET", timeout: 20))
            return (obj["data"] as? [JSON] ?? []).compactMap { $0["id"] as? String }
        case .google:
            let obj = try await send(makeRequest("/models?pageSize=200", method: "GET", timeout: 20))
            let skip = ["image", "tts", "embedding", "audio", "live", "robotics", "computer-use"]
            return (obj["models"] as? [JSON] ?? []).compactMap { m -> String? in
                guard let name = m["name"] as? String,
                      (m["supportedGenerationMethods"] as? [String])?.contains("generateContent") != false else { return nil }
                let id = name.replacingOccurrences(of: "models/", with: "")
                return id.hasPrefix("gemini") && !skip.contains { id.contains($0) } ? id : nil
            }.sorted()
        case .dashscope:
            let obj = try await send(makeRequest("/models", method: "GET", timeout: 20))
            return (obj["data"] as? [JSON] ?? []).compactMap { $0["id"] as? String }.filter { $0.hasPrefix("qwen") }.sorted()
        }
    }
}
