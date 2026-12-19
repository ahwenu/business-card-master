import Combine
import Foundation
import SwiftUI
import UIKit

/// 名刺マスターの「会話モード」。OpenAI Realtime で AI と声でやりとりし、答えはストリーミングでレンズと画面に出す。
/// AI は関数呼び出しで、名刺一覧を調べる・名刺を出す・登録する・メモを足す・X を検索する、を実行できる。
/// 「会話モード」と言うか、ボタンで始める。「会話モード終了」と言う・長押し・ボタンで終える。
@MainActor
final class ConversationMode: ObservableObject {
    struct Post: Identifiable, Hashable {
        let id = UUID()
        let user: String, name: String, text: String, time: String, url: String
    }

    struct Turn: Identifiable {
        enum Role { case user, ai, action }
        let id: String
        let role: Role
        var text: String
        var done = false
        var posts: [Post] = []
    }

    @Published private(set) var turns: [Turn] = []
    @Published private(set) var active = false
    @Published private(set) var connecting = false
    @Published private(set) var status = "停止中"
    @Published private(set) var muted = false
    @Published private(set) var level: Double = 0
    @Published var error: String?
    @Published var voiceReply = UserDefaults.standard.object(forKey: "ohisashi.talk.voiceReply") as? Bool ?? true {
        didSet { UserDefaults.standard.set(voiceReply, forKey: "ohisashi.talk.voiceReply"); if active { sendSessionUpdate() } }
    }
    @Published var voice = UserDefaults.standard.string(forKey: "ohisashi.talk.voice") ?? "marin" {
        didSet { UserDefaults.standard.set(voice, forKey: "ohisashi.talk.voice") }
    }
    static let voices = ["marin", "cedar", "alloy", "ash", "ballad", "coral", "echo", "sage", "shimmer", "verse"]

    /// 言葉の辞書。1 行に「表記=読み」（読みは省略可）。聞き取り・読み上げ・X のアカウント名の補正に使う
    @Published var vocabulary = UserDefaults.standard.string(forKey: "ohisashi.talk.vocabulary") ?? ConversationMode.defaultVocabulary {
        didSet { UserDefaults.standard.set(vocabulary, forKey: "ohisashi.talk.vocabulary"); if active { sendSessionUpdate() } }
    }
    static let defaultVocabulary = """
    ahwenu=アウェヌ
    AHWENU'S COFFEE=アウェヌズコーヒー
    SABERA=サベラ
    名刺マスター=めいしマスター
    """

    struct Word { let spelling: String; let reading: String }

    var words: [Word] {
        vocabulary.split(whereSeparator: \.isNewline).compactMap { line in
            let parts = line.split(separator: "=", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
            guard let spelling = parts.first, !spelling.isEmpty else { return nil }
            return Word(spelling: spelling, reading: parts.count > 1 ? parts[1] : "")
        }
    }

    /// 知っている X のアカウント名（名刺一覧と辞書の英数字の言葉）
    var knownHandles: [String] {
        var out = engine.store.reachable.map(\.x).filter { !$0.isEmpty }
        out += words.map(\.spelling).filter { $0.range(of: "^@?[A-Za-z0-9_]{2,15}$", options: .regularExpression) != nil }
            .map { $0.trimmingCharacters(in: CharacterSet(charactersIn: "@")) }
        var seen = Set<String>()
        return out.filter { seen.insert($0.lowercased()).inserted }
    }

    /// 聞き違えたアカウント名を、知っている名前に寄せる（例: htwenu → ahwenu）
    func correctHandle(_ raw: String) -> (handle: String, corrected: Bool) {
        let h = raw.trimmingCharacters(in: CharacterSet(charactersIn: "@＠ ")).lowercased()
        guard h.range(of: "^[a-z0-9_]{1,15}$", options: .regularExpression) != nil else { return (raw, false) }
        let known = knownHandles
        if known.contains(where: { $0.lowercased() == h }) { return (h, false) }
        let scored = known.map { k -> (String, Int) in (k, NameMatcher.distance(h, k.lowercased())) }
            .filter { k, d in d <= (k.count >= 8 ? 3 : 2) && h.count >= 4 }
            .sorted { $0.1 < $1.1 }
        guard let best = scored.first, scored.filter({ $0.1 == best.1 }).count == 1 else { return (h, false) }
        return (best.0, true)
    }

    /// 聞き取り（文字起こし）に渡すヒント
    private var transcriptionPrompt: String {
        var terms = words.map { $0.reading.isEmpty ? $0.spelling : "\($0.spelling)（\($0.reading)）" }
        for p in engine.store.reachable.prefix(40) {
            var t = p.name + (p.reading.isEmpty ? "" : "（\(p.reading)）")
            if !p.x.isEmpty { t += " @\(p.x)" }
            terms.append(t)
        }
        return String(("会話に出る固有名詞: " + terms.joined(separator: "、")).prefix(900))
    }

    /// 読み方と X のアカウント名についての指示
    private var vocabularyInstructions: String {
        let readings = words.filter { !$0.reading.isEmpty && $0.reading != $0.spelling }
            .map { "「\($0.spelling)」は「\($0.reading)」" }
        var out = ""
        if !readings.isEmpty {
            out += "\n・読み方: " + readings.joined(separator: "、") + "と読む。英字の固有名詞を声に出すときは、必ずこの読みをカタカナで書く。関数の結果に英字で出た名前も同じで、英字を書き添えたり括弧で併記したりしない。"
        }
        let handles = knownHandles
        if !handles.isEmpty {
            out += "\n・知っている X のアカウント名: " + handles.map { "@" + $0 }.joined(separator: "、") +
                "。聞き取ったアカウント名や読み（例: アウェヌ → ahwenu）がこれらに近ければ、こちらを使う。"
        }
        return out
    }

    /// 声で会話モードを始める言葉
    static let startWords = ["会話モード", "かいわモード", "会話もーど", "カイワモード"]
    /// 声で会話モードを終える言葉
    static let endWords = ["会話モード終了", "会話モードを終了", "会話モード終わり", "会話モードを終わ", "会話モードオフ", "会話を終了", "会話終了"]

    static func isStartPhrase(_ text: String) -> Bool {
        let flat = RecallEngine.flatten(text)
        return startWords.contains { flat.contains($0) } && !isEndPhrase(text)
    }

    static func isEndPhrase(_ text: String) -> Bool {
        let flat = RecallEngine.flatten(text)
        return endWords.contains { flat.contains($0) }
    }

    private unowned let engine: RecallEngine
    private let socket = RealtimeSocket()
    private let audio = TalkAudio()
    private let glass = Glass.shared
    private let bridge = Bridge.shared
    private var resumeListening = false
    private var responseActive = false
    private var needsResponse = false
    private var currentAI: String?
    private var renderPending = false
    /// 名刺を出したあと、しばらくレンズを AI の文字で上書きしない
    private var lensHeldUntil = Date.distantPast
    private var lastStartAt = Date.distantPast

    init(engine: RecallEngine) {
        self.engine = engine
        socket.onEvent = { [weak self] e in self?.handle(e) }
        socket.onClose = { [weak self] reason in self?.closed(reason) }
        audio.onPCM = { [weak self] data in
            let b64 = data.base64EncodedString()
            Task { @MainActor in self?.socket.send(["type": "input_audio_buffer.append", "audio": b64]) }
        }
        audio.onLevel = { [weak self] v in Task { @MainActor in self?.setLevel(v) } }
    }

    // MARK: 開始・終了

    func start() async {
        guard !active, !connecting, Date().timeIntervalSince(lastStartAt) > 2 else { return }
        lastStartAt = Date()
        error = nil
        connecting = true
        // 「終える」を押されたら、つなぎ途中でもここで打ち切る
        let token = UUID()
        startToken = token
        defer { connecting = false }
        let source = engine.listener.source
        let useGlass = source == .glass && glass.isConnected
        resumeListening = engine.listener.isRunning
        // 待ち受け・音声操作のマイクを先に止めてから、会話モードがマイクを持つ
        engine.conversing = true
        engine.listener.stop()
        status = "つないでいます…"
        render(force: true)
        do {
            if bridge.reachable != true { await bridge.resolve() }
            guard startToken == token else { return }
            let json = try await bridge.post("/realtime/session", [:], timeout: 30)
            guard startToken == token else { return }
            guard let key = json["value"] as? String, !key.isEmpty else { throw TalkError("OpenAI の短期キーを受け取れませんでした") }
            let model = json["model"] as? String ?? "gpt-realtime"
            try await audio.start(phoneMic: !useGlass)
            guard startToken == token else { audio.stop(); return }
            audio.muted = muted
            if useGlass {
                let a = audio
                glass.onMicBuffer = { buf in a.feedGlass(buf) }
                glass.startMic()
            }
            responseActive = false
            needsResponse = false
            socket.connect(model: model, key: key)
            active = true
            UIApplication.shared.isIdleTimerDisabled = true
        } catch {
            guard startToken == token else { return }
            self.error = error.localizedDescription
            await finish(message: "会話モードを始められません")
        }
    }

    /// つないでいる途中の start() を見分ける印。stop() で変えると、その start() は打ち切られる
    private var startToken = UUID()

    /// 会話モードを終える。つないでいる途中（Mac や OpenAI につながらないとき）でも、すぐ元の画面に戻る
    func stop() {
        guard active || connecting else { return }
        startToken = UUID()
        connecting = false
        Task { await finish(message: nil) }
    }

    private func finish(message: String?) async {
        socket.close()
        glass.onMicBuffer = nil
        glass.stopMic()
        audio.stop()
        active = false
        responseActive = false
        currentAI = nil
        level = 0
        status = "停止中"
        UIApplication.shared.isIdleTimerDisabled = false
        engine.conversing = false
        if let message {
            glass.showRows(["会話モード", message, "", Glass.clip(error ?? "", columns: Glass.columns)])
        }
        if resumeListening {
            resumeListening = false
            await engine.start()
        } else if message == nil {
            engine.showIdle()
        }
    }

    private func closed(_ reason: String?) {
        guard active else { return }
        error = "OpenAI との接続が切れました" + (reason.map { "（\($0)）" } ?? "")
        Task { await finish(message: "接続が切れました") }
    }

    func toggleMute() {
        muted.toggle()
        audio.muted = muted
        if muted { socket.send(["type": "input_audio_buffer.clear"]) }
        status = muted ? "マイク OFF" : "聞いています"
        render(force: true)
    }

    /// AI の話をさえぎる
    func interrupt() {
        audio.stopPlayback()
        if responseActive { socket.send(["type": "response.cancel"]) }
        status = "聞いています"
        render(force: true)
    }

    /// 文字で話しかける
    func sendText(_ text: String) {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard active, !t.isEmpty else { return }
        if Self.isEndPhrase(t) { stop(); return }
        interrupt()
        turns.append(Turn(id: "text-\(UUID().uuidString)", role: .user, text: t, done: true))
        socket.send(["type": "conversation.item.create",
                     "item": ["type": "message", "role": "user", "content": [["type": "input_text", "text": t]]]])
        requestResponse()
    }

    func clearLog() { turns.removeAll() }

    func gesture(_ g: GlassGesture) {
        switch g {
        case .tap:
            // AI が話している途中ならさえぎる。話し終えていればページを送る
            if responseActive { lensHeldUntil = .distantPast; interrupt() } else { nextPage() }
        case .double: toggleMute()
        case .hold: stop()
        }
    }

    /// 長い答え・名刺のページを送る（タップ、または顎を引いて戻す）
    func nextPage() {
        if Date() < lensHeldUntil, engine.pageCard() {
            lensHeldUntil = Date().addingTimeInterval(15)
            return
        }
        guard !responseActive, let ai = turns.last(where: { $0.role == .ai }) else { return }
        let lines = Glass.wrap(ai.text, columns: Glass.columns)
        let total = max(1, (lines.count + Self.bodyRows - 1) / Self.bodyRows)
        guard total > 1 else { return }
        page = ((page ?? (total - 1)) + 1) % total
        render()
    }

    /// 一つ前のページへ（左を向いて戻したとき）。名刺を出していればそのページを戻す
    func previousPage() {
        if Date() < lensHeldUntil, engine.backOne() {
            lensHeldUntil = Date().addingTimeInterval(15)
            return
        }
        guard !responseActive, let ai = turns.last(where: { $0.role == .ai }) else { return }
        let lines = Glass.wrap(ai.text, columns: Glass.columns)
        let total = max(1, (lines.count + Self.bodyRows - 1) / Self.bodyRows)
        guard total > 1 else { return }
        page = max(0, (page ?? (total - 1)) - 1)
        render()
    }

    private static let bodyRows = Glass.maxRows - 1
    /// nil なら最新の行を出す（ストリーミング中）。数字ならそのページを出す
    private var page: Int?

    private func setLevel(_ v: Double) { level = level * 0.6 + v * 0.4 }

    // MARK: セッション設定

    private var instructions: String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "ja_JP")
        f.dateFormat = "yyyy年M月d日(E) H:mm"
        var context = ""
        if case .showing(let id, _) = engine.state, let p = engine.store.person(id) {
            context = "\n今レンズには \(p.displayName)さんの名刺を出している。「この人」「さっきの人」はこの人のこと。"
        }
        return """
        あなたはスマートグラス「SABERA」のアプリ「名刺マスター」の会話アシスタント。かけている本人と声で話す。
        名刺マスターは、会った人を名刺一覧で覚えておき、再会したときに名前や話題を思い出させるアプリ。
        今は \(f.string(from: Date()))。日本語の話し言葉で答える。\(context)\(vocabularyInstructions)
        答えはグラスのレンズ（1行17文字・7行ほど）に流れるので、要点から先に、ふつうは2〜3文で短く。
        ・人について聞かれたら、まず find_person で名刺一覧を調べる。推測で答えない。
        ・「○○さんの名刺を出して」「表示して」は show_person_card。
        ・新しく会った人の登録は add_person、覚えておきたいことは add_note。実行したら、何をしたかを一言で伝える。
        ・X（旧Twitter）の投稿・話題・評判・ある人の最近の発言を聞かれたら search_x_posts を使う。名刺一覧の人なら find_person で X のユーザー名を確かめて「from:ユーザー名」で探す。結果は誰が何と言っているかを短くまとめ、URL は読まない。
        ・X のアカウントを見て名刺一覧に登録・追記するように頼まれたら（例「@abc を名刺一覧に入れて」「佐藤さんの X から情報を足して」）:
          1. lookup_x_account でプロフィールと本人の最近の投稿を読む（名刺一覧の人なら find_person で X のユーザー名を確かめる）。
          2. 投稿とプロフィールに書かれていることだけから、名前・所属・役割・興味のある話題（3〜5個）・メモ（2〜3文）をまとめる。推測や外部知識で補わない。健康・政治・宗教などの個人的な事柄は書かない。
          3. add_person で登録する（x にユーザー名を入れる。名刺一覧にいる人ならその名前で）。
          4. 登録した内容を短く伝える。
          アカウント名は半角英数字と _ に直す（「アンダーバー」は _）。聞き取りが不確かなら綴りを確認してから調べる。
        ・「会話モード終了」「もう大丈夫」など終わりたいと言われたら end_conversation。
        """
    }

    private var tools: [[String: Any]] {
        func tool(_ name: String, _ description: String, _ properties: [String: Any], _ required: [String]) -> [String: Any] {
            ["type": "function", "name": name, "description": description,
             "parameters": ["type": "object", "properties": properties, "required": required]]
        }
        let str = { (d: String) -> [String: Any] in ["type": "string", "description": d] }
        return [
            tool("find_person", "名刺一覧から人を探して、所属・出会い・話題・メモ・前回の会話・X のユーザー名と要約を返す。名前は姓だけ・あだ名・読みでもよい。空なら最近の人の一覧。",
                 ["name": str("探す人の名前・呼び方。空文字で一覧")], ["name"]),
            tool("show_person_card", "その人の名刺（名刺一覧の情報）をグラスのレンズに表示する。",
                 ["name": str("表示する人の名前")], ["name"]),
            tool("add_person", "名刺一覧に新しい人を登録する（同じ名前の人がいれば情報を足す）。",
                 ["name": str("名前"), "reading": str("読み（ひらがな）"), "org": str("所属"), "role": str("役割"),
                  "met": str("どこで・どう知り合ったか"), "x": str("X のユーザー名（@なし）"), "notes": str("メモ"),
                  "topics": ["type": "array", "items": ["type": "string"], "description": "興味のある話題・次に話せる話題"],
                  "aliases": ["type": "array", "items": ["type": "string"], "description": "呼び方・X の表示名"]], ["name"]),
            tool("lookup_x_account", "X のアカウントを参照して、プロフィール（表示名・自己紹介・場所・サイト）と本人の最近の公開投稿（最大20件、リポスト除く）を返す。名刺一覧への登録・追記の材料にする。",
                 ["handle": str("X のユーザー名（@付き・プロフィール URL も可）")], ["handle"]),
            tool("add_note", "名刺一覧の人にメモ・話題を書き足す。",
                 ["name": str("対象の人の名前"), "note": str("覚えておくこと"), "topic": str("次に話す話題（任意）")], ["name", "note"]),
            tool("search_x_posts", "X（旧Twitter）の公開ポストを新しい順に検索する。話題・キーワード・ハッシュタグ、特定ユーザーの最近の投稿を調べるときに使う。",
                 ["query": str("検索語。特定の人の投稿は「from:ユーザー名」（@なし）"),
                  "limit": ["type": "integer", "description": "件数 1〜10（ふつう 6）"]], ["query"]),
            tool("end_conversation", "会話モードを終えて、いつもの待ち受けに戻る。", [:], []),
        ]
    }

    private func sendSessionUpdate() {
        let useGlass = engine.listener.source == .glass && glass.isConnected
        socket.send([
            "type": "session.update",
            "session": [
                "type": "realtime",
                "instructions": instructions,
                "output_modalities": [voiceReply ? "audio" : "text"],
                "audio": [
                    "input": [
                        "format": ["type": "audio/pcm", "rate": 24_000],
                        "transcription": ["model": "gpt-4o-transcribe", "language": "ja", "prompt": transcriptionPrompt],
                        "noise_reduction": ["type": useGlass ? "near_field" : "far_field"],
                        "turn_detection": ["type": "server_vad", "silence_duration_ms": 550,
                                           "create_response": true, "interrupt_response": true],
                    ],
                    "output": ["format": ["type": "audio/pcm", "rate": 24_000], "voice": voice],
                ],
                "tools": tools,
                "tool_choice": "auto",
            ] as [String: Any],
        ])
    }

    private func requestResponse() {
        if responseActive { needsResponse = true } else { socket.send(["type": "response.create"]); needsResponse = false }
    }

    // MARK: イベント

    private func handle(_ e: [String: Any]) {
        let type = e["type"] as? String ?? ""
        switch type {
        case "session.created":
            sendSessionUpdate()
            status = muted ? "マイク OFF" : "話しかけてください"
            render(force: true)

        case "input_audio_buffer.speech_started":
            audio.stopPlayback()
            let id = e["item_id"] as? String ?? UUID().uuidString
            upsert(id, role: .user) { _ in }
            status = "聞いています"
            render()

        case "input_audio_buffer.speech_stopped":
            status = "考えています…"
            render()

        case "conversation.item.input_audio_transcription.delta":
            guard let id = e["item_id"] as? String, let d = e["delta"] as? String else { return }
            upsert(id, role: .user) { $0.text += d }
            render()

        case "conversation.item.input_audio_transcription.completed":
            guard let id = e["item_id"] as? String else { return }
            let text = (e["transcript"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            upsert(id, role: .user) { $0.text = text; $0.done = true }
            if text.isEmpty { turns.removeAll { $0.id == id && $0.role == .user } }
            if Self.isEndPhrase(text) { stop(); return }
            render()

        case "response.created":
            responseActive = true
            currentAI = (e["response"] as? [String: Any])?["id"] as? String ?? UUID().uuidString
            status = "AI が話しています"

        case "response.output_audio_transcript.delta", "response.output_text.delta",
             "response.audio_transcript.delta", "response.text.delta":
            guard let d = e["delta"] as? String else { return }
            let id = e["response_id"] as? String ?? currentAI ?? UUID().uuidString
            currentAI = id
            page = nil
            upsert(id, role: .ai) { $0.text += d }
            render()

        case "response.output_audio.delta", "response.audio.delta":
            guard voiceReply, let b64 = e["delta"] as? String, let data = Data(base64Encoded: b64) else { return }
            audio.play(data)

        case "response.function_call_arguments.done":
            let name = e["name"] as? String ?? ""
            let callID = e["call_id"] as? String ?? ""
            let args = (e["arguments"] as? String).flatMap { $0.data(using: .utf8) }
                .flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] } ?? [:]
            Task { await runTool(name: name, callID: callID, args: args) }

        case "response.done":
            responseActive = false
            if let id = currentAI { upsert(id, role: .ai, create: false) { $0.done = true } }
            if needsResponse {
                needsResponse = false
                socket.send(["type": "response.create"])
            } else {
                status = muted ? "マイク OFF" : "話しかけてください"
            }
            render()

        case "error":
            let err = e["error"] as? [String: Any]
            let code = err?["code"] as? String ?? ""
            if code == "response_cancel_not_active" || code == "input_audio_buffer_commit_empty" { return }
            error = err?["message"] as? String ?? "OpenAI がエラーを返しました"

        default:
            break
        }
    }

    private func upsert(_ id: String, role: Turn.Role, create: Bool = true, _ change: (inout Turn) -> Void) {
        if let i = turns.lastIndex(where: { $0.id == id && $0.role == role }) {
            change(&turns[i])
        } else if create {
            var t = Turn(id: id, role: role, text: "")
            change(&t)
            turns.append(t)
            if turns.count > 120 { turns.removeFirst(turns.count - 120) }
        }
    }

    // MARK: 関数呼び出し（名刺マスターの処理）

    private func action(_ id: String, _ text: String) {
        turns.append(Turn(id: id, role: .action, text: text))
        status = text
        render(force: true)
    }

    private func bestMatch(_ name: String) -> Person? {
        guard let m = engine.store.match(name).first, m.score >= 0.6 else { return nil }
        return m.person
    }

    private func describe(_ p: Person) -> [String: Any] {
        var d = p.exportForAI
        if !p.x.isEmpty { d["X"] = "@" + p.x }
        if !p.xDigest.isEmpty { d["Xの要約"] = p.xDigest }
        if !p.aliases.isEmpty { d["呼び方"] = p.aliases }
        return d
    }

    private func runTool(name: String, callID: String, args: [String: Any]) async {
        let s = { (k: String) in (args[k] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines) }
        let turnID = "tool-\(callID)"
        var output: [String: Any]
        switch name {
        case "find_person":
            let query = s("name")
            action(turnID, query.isEmpty ? "名刺一覧を開いています" : "名刺一覧で「\(query)」を探しています")
            if query.isEmpty {
                output = ["people": engine.store.reachable.prefix(15).map { p in
                    ["名前": p.name, "所属": p.org, "前回": p.sinceText ?? ""] }]
            } else {
                let matches = engine.store.match(query).prefix(3)
                output = matches.isEmpty
                    ? ["found": false, "message": "名刺一覧に「\(query)」はいません"]
                    : ["found": true, "people": matches.map { describe($0.person).merging(["一致度": Int($0.score * 100)]) { a, _ in a } }]
            }
        case "show_person_card":
            let query = s("name")
            if let p = bestMatch(query) {
                action(turnID, "\(p.displayName)さんの名刺を表示")
                engine.selectPerson(p.id)
                lensHeldUntil = Date().addingTimeInterval(10)
                output = ["shown": true, "person": describe(p)]
            } else {
                action(turnID, "「\(query)」は名刺一覧にいません")
                output = ["shown": false, "message": "名刺一覧に「\(query)」はいません"]
            }
        case "add_person":
            let personName = s("name")
            guard !personName.isEmpty else { output = ["ok": false, "message": "名前がありません"]; break }
            let handle = s("x").trimmingCharacters(in: CharacterSet(charactersIn: "@＠ "))
            var p = engine.store.people.first { $0.name == personName }
                ?? engine.store.people.first { !handle.isEmpty && $0.x.lowercased() == handle.lowercased() }
                ?? Person(name: personName)
            let isNew = engine.store.person(p.id) == nil
            if !s("reading").isEmpty { p.reading = s("reading") }
            if !s("org").isEmpty { p.org = s("org") }
            if !s("role").isEmpty { p.role = s("role") }
            if !s("met").isEmpty { p.met = s("met") }
            if !handle.isEmpty { p.x = handle }
            if !s("notes").isEmpty, !p.notes.contains(s("notes")) { p.notes += (p.notes.isEmpty ? "" : "\n") + s("notes") }
            for t in (args["topics"] as? [String] ?? []) where !t.isEmpty && !p.topics.contains(t) { p.topics.append(t) }
            for a in (args["aliases"] as? [String] ?? []) where !a.isEmpty && a != p.name && !p.aliases.contains(a) { p.aliases.append(a) }
            if isNew {
                if p.met.isEmpty { p.met = "\(Person.dateFormatter.string(from: Date())) に初対面" }
                p.lastMet = Date()
            }
            // 名刺一覧で非表示の人に足したときは、もとの情報を AI に返さない（重複は作らずに足すだけ）
            let hidden = !isNew && !engine.store.reachable.contains { $0.id == p.id }
            engine.store.upsert(p)
            action(turnID, isNew ? "\(personName)さんを名刺一覧に登録" : "\(personName)さんの情報を更新")
            let shown: [String: Any] = hidden ? ["名前": personName] : describe(p)
            output = ["ok": true, "new": isNew, "person": shown]
        case "add_note":
            let query = s("name"), note = s("note"), topic = s("topic")
            if let p = bestMatch(query), !note.isEmpty {
                engine.store.update(p.id) { person in
                    person.memos.append(ConversationMemo(date: Date(), summary: note))
                    if !topic.isEmpty, !person.topics.contains(topic) { person.topics.append(topic) }
                    person.briefAt = nil
                }
                action(turnID, "\(p.displayName)さんにメモを追加")
                output = ["ok": true, "person": p.displayName]
            } else {
                action(turnID, "「\(query)」にメモを追加できません")
                output = ["ok": false, "message": "名刺一覧に「\(query)」はいません"]
            }
        case "lookup_x_account":
            let (handle, corrected) = correctHandle(s("handle"))
            action(turnID, "X の @\(handle.trimmingCharacters(in: CharacterSet(charactersIn: "@"))) を確認")
            do {
                let json = try await bridge.post("/x/account", ["handle": handle], timeout: 60)
                let raw = json["posts"] as? [[String: Any]] ?? []
                let user = "@" + (json["handle"] as? String ?? handle)
                let name = json["name"] as? String ?? ""
                let posts = raw.map {
                    Post(user: user, name: name, text: $0["text"] as? String ?? "", time: $0["time"] as? String ?? "", url: $0["url"] as? String ?? "")
                }
                upsert(turnID, role: .action, create: false) { $0.posts = Array(posts.prefix(5)) }
                var out = json
                if corrected { out["note"] = "聞き取った「\(s("handle"))」を、知っているアカウント @\(handle) に直して調べた" }
                out["posts"] = raw.map { ["text": $0["text"] ?? "", "time": $0["time"] ?? ""] }
                if let known = engine.store.reachable.first(where: { $0.x.lowercased() == (json["handle"] as? String ?? "").lowercased() }) {
                    out["already_in_people_book"] = known.displayName
                }
                output = out
            } catch {
                output = ["handle": handle, "error": error.localizedDescription]
            }
        case "search_x_posts":
            let query = s("query")
            let limit = min(10, max(1, args["limit"] as? Int ?? 6))
            action(turnID, "X を検索「\(query)」")
            do {
                // 「from:名前」は焙煎室と同じ取り方で取り直すことがあるので、少し長めに待つ
                let json = try await bridge.post("/x/search", ["query": query, "limit": limit], timeout: 45)
                let raw = json["posts"] as? [[String: Any]] ?? []
                let posts = raw.map {
                    Post(user: $0["user"] as? String ?? "", name: $0["name"] as? String ?? "",
                         text: $0["text"] as? String ?? "", time: $0["time"] as? String ?? "", url: $0["url"] as? String ?? "")
                }
                upsert(turnID, role: .action, create: false) { $0.posts = posts }
                output = ["query": query, "count": raw.count,
                          "posts": raw.map { ["user": $0["user"] ?? "", "name": $0["name"] ?? "", "text": $0["text"] ?? "",
                                              "time": $0["time"] ?? "", "likes": $0["likes"] ?? 0] }]
                if let note = json["note"] as? String { output["note"] = note }
            } catch {
                output = ["query": query, "error": error.localizedDescription]
            }
        case "end_conversation":
            action(turnID, "会話モードを終了")
            stop()
            return
        default:
            output = ["error": "unknown tool \(name)"]
        }
        upsert(turnID, role: .action, create: false) { $0.done = true }
        guard active else { return }
        let text = (try? JSONSerialization.data(withJSONObject: output)).flatMap { String(data: $0, encoding: .utf8) } ?? "{}"
        socket.send(["type": "conversation.item.create",
                     "item": ["type": "function_call_output", "call_id": callID, "output": text]])
        requestResponse()
    }

    // MARK: レンズ表示（ストリーミング）

    /// 届くたびに送るとグラスの通信があふれるので、0.15 秒ごとにまとめて送る
    private func render(force: Bool = false) {
        guard !renderPending else { return }
        renderPending = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [weak self] in
            guard let self else { return }
            self.renderPending = false
            self.renderNow()
        }
    }

    private func renderNow() {
        guard engine.conversing, Date() >= lensHeldUntil else { return }
        let header = (muted ? "○ 会話  " : "● 会話  ") + status
        let body: String
        if let last = turns.last {
            switch last.role {
            case .ai: body = last.text
            case .user: body = "あなた: " + (last.text.isEmpty ? "…" : last.text)
            case .action: body = last.text + "…"
            }
        } else {
            body = active ? "話しかけてください\n終わるときは「会話モード終了」" : "つないでいます…"
        }
        let lines = Glass.wrap(body, columns: Glass.columns)
        let total = max(1, (lines.count + Self.bodyRows - 1) / Self.bodyRows)
        if let page, turns.last?.role == .ai, total > 1 {
            let p = min(page, total - 1)
            let chunk = Array(lines.dropFirst(p * Self.bodyRows).prefix(Self.bodyRows))
            glass.patchRows([Glass.clip(header, columns: Glass.columns - 3) + " \(p + 1)/\(total)"] + chunk)
        } else {
            glass.patchRows([header] + Array(lines.suffix(Self.bodyRows)))
        }
    }
}

// MARK: - 画面

/// グラスの表示領域と同じ形（576×360）の枠。ガラスのような縁、四隅の緑の括弧、目盛り、中央の照準。
struct GlassFrame<Content: View>: View {
    var label = "LENS"
    var live = false
    var crosshair = false
    @ViewBuilder var content: Content

    var body: some View {
        content
            .padding(.horizontal, 30).padding(.vertical, 26)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .background(
                ZStack {
                    RoundedRectangle(cornerRadius: 24, style: .continuous)
                        .fill(LinearGradient(colors: [Color(red: 0.11, green: 0.13, blue: 0.13), Color(red: 0.03, green: 0.04, blue: 0.04)],
                                             startPoint: .topLeading, endPoint: .bottomTrailing))
                    RoundedRectangle(cornerRadius: 24, style: .continuous)
                        .fill(RadialGradient(colors: [.white.opacity(0.07), .clear], center: UnitPoint(x: 0.25, y: 0.2),
                                             startRadius: 4, endRadius: 220))
                }
            )
            .clipShape(RoundedRectangle(cornerRadius: 24, style: .continuous))
            .overlay(LensDecor(label: label, live: live, crosshair: crosshair))
            .overlay(
                RoundedRectangle(cornerRadius: 24, style: .continuous)
                    .strokeBorder(LinearGradient(colors: [.white.opacity(0.35), .white.opacity(0.08), .white.opacity(0.2)],
                                                 startPoint: .topLeading, endPoint: .bottomTrailing), lineWidth: 1.5)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 18, style: .continuous)
                    .strokeBorder(.white.opacity(0.06), lineWidth: 1).padding(6)
            )
            .shadow(color: Brew.lens.opacity(live ? 0.22 : 0.08), radius: 18)
            .aspectRatio(576.0 / 360.0, contentMode: .fit)
    }
}

/// 枠の飾り：四隅の括弧・上下左右の目盛り・中央の照準・左上のラベル
private struct LensDecor: View {
    var label: String
    var live: Bool
    var crosshair: Bool

    var body: some View {
        ZStack(alignment: .topLeading) {
            Canvas { ctx, size in
                let inset: CGFloat = 16, len: CGFloat = 26
                let w = size.width, h = size.height
                var corners = Path()
                for (x, y, dx, dy) in [(inset, inset, 1.0, 1.0), (w - inset, inset, -1.0, 1.0),
                                       (inset, h - inset, 1.0, -1.0), (w - inset, h - inset, -1.0, -1.0)] {
                    corners.move(to: CGPoint(x: x, y: y + dy * len))
                    corners.addLine(to: CGPoint(x: x, y: y + dy * 6))
                    corners.addQuadCurve(to: CGPoint(x: x + dx * 6, y: y), control: CGPoint(x: x, y: y))
                    corners.addLine(to: CGPoint(x: x + dx * len, y: y))
                }
                var glowing = ctx
                glowing.addFilter(.shadow(color: Brew.lens.opacity(0.8), radius: 5))
                glowing.stroke(corners, with: .color(Brew.lens.opacity(live ? 1 : 0.6)),
                               style: StrokeStyle(lineWidth: 3, lineCap: .round))

                // 目盛り（上下は横に、左右は縦に並ぶ）
                var ticks = Path()
                let n = 18
                let span = w * 0.36
                for i in 0...n {
                    let x = w / 2 - span / 2 + span * CGFloat(i) / CGFloat(n)
                    let long: CGFloat = i % 6 == 0 ? 9 : 5
                    ticks.move(to: CGPoint(x: x, y: 8)); ticks.addLine(to: CGPoint(x: x, y: 8 + long))
                    ticks.move(to: CGPoint(x: x, y: h - 8)); ticks.addLine(to: CGPoint(x: x, y: h - 8 - long))
                }
                let vspan = h * 0.36
                for i in 0...10 {
                    let y = h / 2 - vspan / 2 + vspan * CGFloat(i) / 10
                    let long: CGFloat = i % 5 == 0 ? 9 : 5
                    ticks.move(to: CGPoint(x: 8, y: y)); ticks.addLine(to: CGPoint(x: 8 + long, y: y))
                    ticks.move(to: CGPoint(x: w - 8, y: y)); ticks.addLine(to: CGPoint(x: w - 8 - long, y: y))
                }
                ctx.stroke(ticks, with: .color(.white.opacity(0.22)), lineWidth: 1)

                if crosshair {
                    var plus = Path()
                    plus.move(to: CGPoint(x: w / 2 - 9, y: h / 2)); plus.addLine(to: CGPoint(x: w / 2 + 9, y: h / 2))
                    plus.move(to: CGPoint(x: w / 2, y: h / 2 - 9)); plus.addLine(to: CGPoint(x: w / 2, y: h / 2 + 9))
                    ctx.stroke(plus, with: .color(.white.opacity(0.18)), lineWidth: 1)
                }
            }
            Text(label)
                .font(.system(size: 9, weight: .medium, design: .monospaced))
                .foregroundStyle(.white.opacity(0.4))
                .padding(.leading, 30).padding(.top, 22)
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

/// 会話モード中の答え。グラスと同じ 1 行 16.5 文字で折り返して並べ、枠の中でスクロールする。
struct ConversationLive: View {
    @ObservedObject var c: ConversationMode

    private var lines: [String] {
        guard let last = c.turns.last else { return [c.active ? "話しかけてください" : "つないでいます…"] }
        let body: String
        switch last.role {
        case .ai: body = last.text
        case .user: body = "あなた: " + (last.text.isEmpty ? "…" : last.text)
        case .action: body = last.text + "…"
        }
        let previous = c.turns.dropLast().last(where: { $0.role == .ai })?.text
        let text = [previous, body].compactMap { $0 }.joined(separator: "\n\n")
        return Glass.wrap(text, columns: Glass.columns)
    }

    var body: some View {
        GlassFrame(label: "LENS 576×360", live: c.active) {
            ScrollViewReader { proxy in
                ScrollView {
                    VStack(alignment: .leading, spacing: 3) {
                        ForEach(Array(lines.enumerated()), id: \.offset) { _, row in
                            Text(row.isEmpty ? " " : row).lineLimit(1)
                        }
                        Color.clear.frame(height: 1).id("end")
                    }
                    .font(.system(size: 15, weight: .medium, design: .rounded))
                    .foregroundStyle(Brew.lens)
                    .shadow(color: Brew.lens.opacity(0.45), radius: 3)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(14)
                }
                .scrollIndicators(.visible)
                .onChange(of: lines) { _, _ in withAnimation(.easeOut(duration: 0.2)) { proxy.scrollTo("end", anchor: .bottom) } }
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel("AI の答え")
    }
}

/// 会話モードの状態（マイクの音量・接続）を 1 行で
struct ConversationStatusLine: View {
    @ObservedObject var c: ConversationMode

    var body: some View {
        HStack(spacing: 10) {
            LevelBars(level: c.active && !c.muted ? c.level : 0, tint: c.muted ? .secondary : Brew.lens)
            Text(c.status).font(.subheadline.weight(.semibold)).lineLimit(1)
            Spacer()
            if c.muted {
                Label("ミュート", systemImage: "mic.slash.fill").font(.caption.weight(.semibold)).foregroundStyle(.orange)
            }
        }
    }
}

/// 音量に合わせて動く 5 本の棒
struct LevelBars: View {
    var level: Double
    var tint: Color

    var body: some View {
        HStack(alignment: .center, spacing: 3) {
            ForEach(0..<5, id: \.self) { i in
                let weight = [0.55, 0.85, 1.0, 0.8, 0.5][i]
                Capsule().fill(tint)
                    .frame(width: 3, height: 5 + CGFloat(min(1, level * 3 * weight)) * 15)
            }
        }
        .frame(height: 20)
        .animation(.easeOut(duration: 0.12), value: level)
    }
}

/// 会話モードのやりとりの記録。枠の中でスクロールする。
struct ConversationLog: View {
    @ObservedObject var c: ConversationMode

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 10) {
                    if c.turns.isEmpty {
                        Text("「○○さんを名刺一覧に追加して」「ahwenu の X を調べて」のように話しかけてください")
                            .font(.callout).foregroundStyle(.secondary).padding(.top, 6)
                    }
                    ForEach(c.turns) { turn in row(turn).id(turn.id) }
                    Color.clear.frame(height: 1).id("bottom")
                }
                .padding(12)
            }
            .scrollIndicators(.visible)
            .onChange(of: c.turns.last?.text) { _, _ in proxy.scrollTo("bottom", anchor: .bottom) }
            .onChange(of: c.turns.count) { _, _ in proxy.scrollTo("bottom", anchor: .bottom) }
        }
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 20, style: .continuous).strokeBorder(.white.opacity(0.08)))
        .overlay(alignment: .topTrailing) {
            if !c.turns.isEmpty {
                Button("消去", systemImage: "trash") { c.clearLog() }
                    .labelStyle(.iconOnly).font(.footnote).foregroundStyle(.secondary)
                    .padding(8).background(.thinMaterial, in: Circle()).padding(8)
            }
        }
    }

    @ViewBuilder private func row(_ turn: ConversationMode.Turn) -> some View {
        switch turn.role {
        case .user:
            HStack {
                Spacer(minLength: 48)
                Text(turn.text.isEmpty ? "…" : turn.text)
                    .padding(.horizontal, 12).padding(.vertical, 8)
                    .foregroundStyle(.white)
                    .background(LinearGradient(colors: [Brew.caramel, Brew.caramel.opacity(0.75)], startPoint: .top, endPoint: .bottom),
                                in: BubbleShape(mine: true))
            }
        case .ai:
            HStack(alignment: .top, spacing: 8) {
                Image(systemName: "sparkles").font(.caption).foregroundStyle(Brew.lens)
                    .frame(width: 24, height: 24).background(Color.black, in: Circle())
                    .overlay(Circle().strokeBorder(Brew.lens.opacity(0.4)))
                Text(turn.text)
                    .padding(.horizontal, 12).padding(.vertical, 8)
                    .background(Color(.secondarySystemBackground), in: BubbleShape(mine: false))
                Spacer(minLength: 24)
            }
        case .action:
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 6) {
                    if turn.done { Image(systemName: "checkmark.circle.fill").foregroundStyle(Brew.lens) }
                    else { ProgressView().controlSize(.mini) }
                    Text(turn.text)
                }
                .font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                .padding(.horizontal, 10).padding(.vertical, 5)
                .background(Color(.tertiarySystemBackground), in: Capsule())
                .frame(maxWidth: .infinity)
                ForEach(turn.posts) { p in
                    Link(destination: URL(string: p.url) ?? URL(string: "https://x.com")!) {
                        VStack(alignment: .leading, spacing: 3) {
                            Text("\(p.name)  \(p.user) · \(p.time)").font(.caption2.weight(.semibold)).foregroundStyle(.secondary)
                            Text(p.text).font(.caption).foregroundStyle(.primary).multilineTextAlignment(.leading)
                        }
                        .padding(10).frame(maxWidth: .infinity, alignment: .leading)
                        .background(Color(.tertiarySystemBackground), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                    }
                }
            }
        }
    }
}

/// 吹き出し（自分側の下の角だけ小さく）
struct BubbleShape: Shape {
    var mine: Bool
    func path(in rect: CGRect) -> Path {
        let big: CGFloat = 16, small: CGFloat = 5
        return Path(roundedRect: rect, cornerRadii: RectangleCornerRadii(
            topLeading: big, bottomLeading: mine ? big : small, bottomTrailing: mine ? small : big, topTrailing: big), style: .continuous)
    }
}

/// 会話モード中の操作（文字入力・終了・マイク・さえぎる）
struct ConversationControls: View {
    @ObservedObject var c: ConversationMode
    @State private var typed = ""

    var body: some View {
        VStack(spacing: 10) {
            if let err = c.error {
                Label(err, systemImage: "exclamationmark.triangle.fill").font(.caption).foregroundStyle(.red)
                    .lineLimit(2).frame(maxWidth: .infinity, alignment: .leading)
            }
            HStack(spacing: 8) {
                TextField("文字で話しかける", text: $typed)
                    .padding(.horizontal, 14).padding(.vertical, 10)
                    .background(Color(.secondarySystemBackground), in: Capsule())
                    .onSubmit(send)
                Button("送信", systemImage: "arrow.up") { send() }
                    .labelStyle(.iconOnly).font(.headline).foregroundStyle(.white)
                    .frame(width: 40, height: 40)
                    .background(typed.isEmpty ? Color.gray.opacity(0.4) : Brew.caramel, in: Circle())
                    .disabled(typed.isEmpty)
            }
            HStack(spacing: 0) {
                roundButton("終える", icon: "xmark", tint: .red) { c.stop() }
                Spacer()
                Button { c.toggleMute() } label: {
                    Image(systemName: c.muted ? "mic.slash.fill" : "mic.fill")
                        .font(.system(size: 26, weight: .semibold)).foregroundStyle(c.muted ? .white : .black)
                        .frame(width: 72, height: 72)
                        .background(c.muted ? Color.gray : Brew.lens, in: Circle())
                        .overlay(Circle().strokeBorder(Brew.lens.opacity(0.35), lineWidth: 6).scaleEffect(1.12 + (c.muted ? 0 : c.level * 0.6)))
                        .animation(.easeOut(duration: 0.12), value: c.level)
                }
                .accessibilityLabel(c.muted ? "マイクをオンにする" : "マイクをオフにする")
                .disabled(c.connecting)
                Spacer()
                roundButton("さえぎる", icon: "hand.raised.fill", tint: Brew.caramel) { c.interrupt() }
                    .disabled(c.connecting)
            }
            .padding(.horizontal, 24)
        }
    }

    private func send() { guard !typed.isEmpty else { return }; c.sendText(typed); typed = "" }

    private func roundButton(_ title: String, icon: String, tint: Color, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(spacing: 4) {
                Image(systemName: icon).font(.system(size: 18, weight: .semibold)).foregroundStyle(tint)
                    .frame(width: 50, height: 50).background(tint.opacity(0.15), in: Circle())
                Text(title).font(.caption2.weight(.semibold)).foregroundStyle(.secondary)
            }
        }
        .buttonStyle(.plain)
    }
}

/// グラスでの操作の説明（会話タブ右上の ⓘ から開く）
struct GlassOperationsSheet: View {
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                Section("名刺") {
                    Label("タップ／顎を引いて戻す: 詳細 → X の要約 → 自己紹介 → 名刺", systemImage: "hand.tap")
                    Label("ダブルタップ: 会話メモの開始／終了（Claude が要約して保存）", systemImage: "square.and.pencil")
                    Label("長押し: 閉じて待機に戻る", systemImage: "xmark.circle")
                    Label("左を向いて正面に戻す: 一つ前のページ・画面", systemImage: "arrow.uturn.backward")
                }
                Section("近い人をえらぶ") {
                    Label("上・下・左・右に少し傾ける: ↑1 ↓2 ←3 →4 番の人", systemImage: "arrow.up.and.down.and.arrow.left.and.right")
                    Label("タップ: 次の 4 人 ／ 長押し: 閉じる", systemImage: "hand.tap")
                }
                Section("会話モード") {
                    Label("「会話モード」と言うか、ボタンで始める", systemImage: "waveform")
                    Label("タップ: AI が話している途中はさえぎる／話し終えたら次のページ", systemImage: "hand.raised")
                    Label("顎を引いて戻す: 長い答えの次のページ", systemImage: "arrow.down.to.line")
                    Label("ダブルタップ: マイク ON／OFF", systemImage: "mic")
                    Label("長押し・「会話モード終了」: 終える", systemImage: "stop.circle")
                }
                Section("合言葉") {
                    Text("「お久しぶりです ○○さん」「はじめまして ○○さん」で相手の名刺を出します。")
                    Text("そのあとの会話は、次の合言葉を言うまで自動で記録し、Claude が要約してその人の名刺一覧に残します。待ち受けを止めたときも保存します。")
                }
            }
            .navigationTitle("グラスでの操作")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("閉じる") { dismiss() } } }
        }
        .presentationDetents([.medium, .large])
    }
}

/// 設定画面に出す会話モードの項目
struct ConversationSettingsSection: View {
    @ObservedObject var c: ConversationMode

    var body: some View {
        Section {
            Toggle("AI が声でも答える", isOn: $c.voiceReply)
            VStack(alignment: .leading, spacing: 4) {
                Text("言葉の辞書（1 行に「表記=読み」）").font(.caption).foregroundStyle(.secondary)
                TextEditor(text: $c.vocabulary).font(.callout.monospaced()).frame(minHeight: 90)
            }
            Picker("声", selection: $c.voice) {
                ForEach(ConversationMode.voices, id: \.self) { Text($0).tag($0) }
            }
        } header: { Text("会話モード（OpenAI Realtime）") } footer: {
            Text("辞書の言葉と名刺一覧の名前・読み・X のアカウント名は、聞き取りのヒントと読み方に使い、聞き違えたアカウント名もこれに寄せて直します。「会話モード」と言うか、会話タブのボタンで始めます。「会話モード終了」・グラス長押しで終了。グラスはタップでさえぎる、ダブルタップでマイク ON/OFF。OpenAI のキーは Mac のブリッジ（bridge/set-openai-key.sh）に置きます。")
        }
    }
}
