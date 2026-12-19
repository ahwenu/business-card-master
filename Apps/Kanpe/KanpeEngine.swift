import Combine
import Foundation
import UIKit

/// 発表のカンペと、質疑応答の回答ヒント。
/// 発表中は話した言葉で原稿を自動で送り、質疑では質問を聞き取って Claude が答えの要点を出す。
@MainActor
final class KanpeEngine: ObservableObject {
    enum Mode: String { case talk = "発表", qa = "質疑" }

    struct Answer: Identifiable {
        let id = UUID()
        let question: String
        var summary: String
        var points: [String]
        var pending: Bool
    }

    @Published var script: String = UserDefaults.standard.string(forKey: "kanpe.script") ?? KanpeEngine.sampleScript {
        didSet { UserDefaults.standard.set(script, forKey: "kanpe.script"); index = min(index, max(0, paragraphs.count - 1)) }
    }
    @Published var knowledge: String = UserDefaults.standard.string(forKey: "kanpe.knowledge") ?? KanpeEngine.sampleKnowledge {
        didSet { UserDefaults.standard.set(knowledge, forKey: "kanpe.knowledge") }
    }
    @Published var minutes: Int = UserDefaults.standard.object(forKey: "kanpe.minutes") as? Int ?? 3 {
        didSet { UserDefaults.standard.set(minutes, forKey: "kanpe.minutes") }
    }
    @Published var autoAdvance = true
    @Published var autoDetectQuestion = true
    @Published var useWeb = false

    @Published private(set) var mode: Mode = .talk
    @Published private(set) var index = 0
    @Published private(set) var startedAt: Date?
    @Published private(set) var answers: [Answer] = []
    @Published private(set) var running = false

    let listener = Listener()
    private let glass = Glass.shared
    private let bridge = Bridge.shared
    private var spoken = ""
    private var qaBuffer: [String] = []
    private var timer: Timer?
    private var cancellables = Set<AnyCancellable>()
    private var answerPage = 0

    var paragraphs: [String] {
        script.components(separatedBy: "\n\n").map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
    }

    init() {
        listener.silenceSeconds = 1.2
        listener.onPartial = { [weak self] t in self?.partial(t) }
        listener.onCommit = { [weak self] t in self?.commit(t) }
        glass.onConnected = { [weak self] in
            guard let self, self.running else { return }
            self.render()
        }
        glass.gestures.sink { [weak self] g in self?.gesture(g) }.store(in: &cancellables)
    }

    // MARK: 開始・停止

    func start() async {
        await listener.start()
        guard listener.isRunning else { return }
        running = true
        UIApplication.shared.isIdleTimerDisabled = true
        if startedAt == nil { startedAt = Date() }
        timer?.invalidate()
        timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.tick() }
        }
        render()
    }

    func stop() {
        listener.stop()
        running = false
        timer?.invalidate()
        UIApplication.shared.isIdleTimerDisabled = false
    }

    func reset() {
        index = 0
        startedAt = running ? Date() : nil
        spoken = ""
        mode = .talk
        render()
    }

    func setMode(_ m: Mode) {
        mode = m
        spoken = ""
        qaBuffer = []
        answerPage = 0
        render()
    }

    // MARK: 時間

    var elapsed: Int { startedAt.map { Int(Date().timeIntervalSince($0)) } ?? 0 }

    var clock: String {
        let e = elapsed, total = minutes * 60
        let sign = e > total ? "+" : ""
        let shown = e > total ? e - total : e
        return "\(sign)\(shown / 60):" + String(format: "%02d", shown % 60) + " / \(minutes):00"
    }

    private func tick() {
        guard mode == .talk else { return }
        glass.updateRow(7, footer)
    }

    private var footer: String {
        let pace: String = {
            guard paragraphs.count > 0, minutes > 0 else { return "" }
            let expected = Double(elapsed) / Double(minutes * 60) * Double(paragraphs.count)
            let diff = Double(index) - expected
            if diff < -0.8 { return " 巻いて" }
            if diff > 1.2 { return " ゆっくり" }
            return ""
        }()
        return "\(index + 1)/\(paragraphs.count)  \(clock)\(pace)"
    }

    // MARK: 表示

    func render() {
        switch mode {
        case .talk:
            let paras = paragraphs
            guard !paras.isEmpty else { glass.showRows(["原稿がありません"]); return }
            let text = paras[min(index, paras.count - 1)]
            var rows = Array(Glass.wrap(text, columns: Glass.columns).prefix(6))
            if index + 1 < paras.count {
                rows.append("▶ " + paras[index + 1])
            }
            while rows.count < 7 { rows.append("") }
            rows.append(footer)
            glass.showRows(rows)
        case .qa:
            if let a = answers.first {
                showAnswer(a)
            } else {
                glass.showRows(["質疑応答モード", "", "質問を聞き取ると", "答えの要点を出します", "", "ダブルタップ: 今の質問で考える", "", "長押し: 発表に戻る"])
            }
        }
    }

    private func showAnswer(_ a: Answer) {
        var rows = ["Q " + (a.summary.isEmpty ? a.question : a.summary)]
        if a.pending {
            rows += ["", "考えています…"]
        } else {
            let body = a.points.map { "・" + $0 }.joined(separator: "\n")
            let wrapped = Glass.wrap(body, columns: Glass.columns)
            let pageSize = 6
            let pages = max(1, Int(ceil(Double(wrapped.count) / Double(pageSize))))
            answerPage = min(answerPage, pages - 1)
            rows += wrapped.dropFirst(answerPage * pageSize).prefix(pageSize)
            while rows.count < 7 { rows.append("") }
            rows.append(pages > 1 ? "タップ:続き \(answerPage + 1)/\(pages)  長押し:発表" : "ダブル:再質問 長押し:発表")
        }
        glass.showRows(rows)
    }

    // MARK: 聞き取り

    private func partial(_ text: String) {
        guard mode == .talk, autoAdvance else { return }
        if covers(spoken + text, paragraphEnd()) { next(); listener.commitNow() }
    }

    private func commit(_ text: String) {
        switch mode {
        case .talk:
            spoken += text
            if autoAdvance, covers(spoken, paragraphEnd()) { next() }
        case .qa:
            qaBuffer.append(text)
            if qaBuffer.count > 8 { qaBuffer.removeFirst() }
            if autoDetectQuestion, Self.looksLikeQuestion(text) {
                Task { await answer(qaBuffer.suffix(3).joined(separator: " ")) }
            }
        }
    }

    /// 段落の末尾 12 文字
    private func paragraphEnd() -> String {
        let paras = paragraphs
        guard index < paras.count else { return "" }
        return String(paras[index].filter { !"、。,. 　\n「」！？!?".contains($0) }.suffix(12))
    }

    /// 話した言葉が段落の終わりを言い終えたか（誤変換があるので文字の 2-gram の一致率で見る）
    private func covers(_ said: String, _ end: String) -> Bool {
        guard end.count >= 4 else { return false }
        let a = NameMatcher.latin(String(said.suffix(40)))
        let b = NameMatcher.latin(end)
        guard b.count >= 4 else { return false }
        let grams = Set(zip(b, b.dropFirst()).map { "\($0)\($1)" })
        let saidGrams = Set(zip(a, a.dropFirst()).map { "\($0)\($1)" })
        let hit = grams.filter { saidGrams.contains($0) }.count
        return Double(hit) / Double(grams.count) >= 0.7
    }

    static func looksLikeQuestion(_ s: String) -> Bool {
        let t = s.trimmingCharacters(in: .whitespaces)
        if t.hasSuffix("?") || t.hasSuffix("？") { return true }
        let enders = ["ですか", "ますか", "でしょうか", "ませんか", "のですか", "んですか", "かな", "でしたか", "ましたか"]
        if enders.contains(where: { t.hasSuffix($0) || t.hasSuffix($0 + "。") }) { return true }
        let words = ["教えてください", "聞きたい", "質問", "どうやって", "なぜ", "どのくらい", "どれくらい", "いくら"]
        return words.contains { t.contains($0) }
    }

    func next() {
        guard index + 1 < paragraphs.count else { return }
        index += 1
        spoken = ""
        render()
    }

    func previous() {
        guard index > 0 else { return }
        index -= 1
        spoken = ""
        render()
    }

    // MARK: 回答ヒント

    func answer(_ question: String) async {
        let q = question.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return }
        if let first = answers.first, first.pending { return }
        mode = .qa
        answerPage = 0
        answers.insert(Answer(question: q, summary: "", points: [], pending: true), at: 0)
        render()
        let prompt = """
        あなたは発表者のカンペ係。発表者はスマートグラスで答えの要点を見ながら、自分の言葉で答える。
        【聞き取った質問（音声認識・誤変換あり）】
        \(q)

        【発表の原稿】
        \(script.prefix(4000))

        【プロジェクトの資料・想定問答】
        \(knowledge.prefix(6000))

        JSON で返して: {"summary":"質問を16字以内で","points":["答えの要点。1つ30字以内、3つまで。数字や固有名詞を優先"]}
        資料にない事実は作らない。分からないときは正直に言う言い回しを points に入れる。
        """
        do {
            let obj = try await bridge.askJSON(prompt, system: "JSON だけを返す。", fast: !useWeb, web: useWeb)
            let d = obj as? [String: Any] ?? [:]
            update(q, summary: d["summary"] as? String ?? "", points: d["points"] as? [String] ?? ["（答えを作れませんでした）"])
        } catch {
            update(q, summary: "", points: [error.localizedDescription])
        }
    }

    private func update(_ q: String, summary: String, points: [String]) {
        guard let i = answers.firstIndex(where: { $0.question == q && $0.pending }) else { return }
        answers[i].summary = summary
        answers[i].points = points
        answers[i].pending = false
        if mode == .qa, i == 0 { render() }
    }

    // MARK: グラスの操作

    private func gesture(_ g: GlassGesture) {
        switch (mode, g) {
        case (.talk, .tap): next()
        case (.talk, .double): previous()
        case (.talk, .hold): setMode(.qa)
        case (.qa, .tap):
            answerPage += 1
            if let a = answers.first, !a.pending {
                let pages = max(1, Int(ceil(Double(Glass.wrap(a.points.map { "・" + $0 }.joined(separator: "\n"), columns: Glass.columns).count) / 6)))
                if answerPage >= pages { answerPage = 0 }
            }
            render()
        case (.qa, .double):
            listener.commitNow()
            let q = qaBuffer.suffix(3).joined(separator: " ")
            Task { await answer(q.isEmpty ? listener.partial : q) }
        case (.qa, .hold): setMode(.talk)
        }
    }

    // MARK: サンプル

    static let sampleScript = """
    こんにちは。今日は、久しぶりに会った人の名前と話題を、スマート眼鏡がそっと教えてくれるアプリを作りました。

    「あの人、誰だっけ」と固まった経験はありませんか。名前は出ても、前回なにを話したかまで覚えている人は少ないはずです。

    使い方は簡単です。「お久しぶりです、佐藤さん」と話しかけるだけ。SABERA が合言葉を聞き取り、人物帳から佐藤さんを探して、レンズに出します。

    出てくるのは、どこで知り合ったか、前回の話題、そして X の最近の投稿から拾った雑談のネタです。要約は Claude が作ります。

    会話が終わったら、グラスをダブルタップ。話した内容を Claude が要点にまとめて、次に会うときのメモとして残します。

    相手を見たまま、スマホを出さずに思い出せる。それが SABERA だからできる体験です。ありがとうございました。
    """

    static let sampleKnowledge = """
    ・アプリ名: おひさし。SABERA 1 DAY HACKATHON 向けに作った。
    ・仕組み: グラスのマイク音声を iPhone の音声認識で文字にし、合言葉「お久しぶりです」「はじめまして」と名前を検出。
    ・名前の照合: 漢字・かなをローマ字に直して近さを測るので、認識の表記ゆれに強い。
    ・要約: Mac 上の Claude Code（claude -p）で作成。本番は Claude API に差し替え予定。
    ・X: 非公式の閲覧ツールで最近の投稿を取得。取れないときはウェブ検索で代用。
    ・プライバシー: 人物帳は端末内に保存。音声は録音せず、文字だけを使う。
    ・カメラは無い（SABERA の仕様）ので、顔認識ではなく声の合言葉で呼び出す。
    """
}
