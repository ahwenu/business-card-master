import Combine
import Foundation
import UIKit

/// 知ったかぶりを全力で支える。会話に出た「たぶん分からない言葉」を Claude が拾い、
/// 一言解説と、分かっている風に聞こえる相づちをレンズにそっと出す。
@MainActor
final class ShittakaEngine: ObservableObject {
    struct Term: Identifiable, Equatable {
        let id = UUID()
        let term: String
        let gloss: String
        let aizuchi: String
        var detail: String = ""
        let heard: String
        let at: Date
    }

    @Published private(set) var terms: [Term] = []
    @Published private(set) var running = false
    @Published private(set) var busy = false
    @Published var profile: String = UserDefaults.standard.string(forKey: "shittaka.profile") ?? "iOS エンジニア。医療・金融・法律・ハードウェアの専門用語や業界の略語は知らない。" {
        didSet { UserDefaults.standard.set(profile, forKey: "shittaka.profile") }
    }
    @Published var note = ""

    let listener = Listener()
    private let glass = Glass.shared
    private var buffer: [String] = []
    private var lastAsk = Date.distantPast
    private var cursor = 0
    private var detailShown = false
    private var timer: Timer?
    private var cancellables = Set<AnyCancellable>()

    init() {
        listener.silenceSeconds = 1.1
        listener.onCommit = { [weak self] t in self?.heard(t) }
        glass.gestures.sink { [weak self] g in self?.gesture(g) }.store(in: &cancellables)
        glass.onConnected = { [weak self] in self?.render() }
    }

    func start() async {
        await listener.start()
        guard listener.isRunning else { return }
        running = true
        UIApplication.shared.isIdleTimerDisabled = true
        timer?.invalidate()
        timer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.maybeAsk() }
        }
        render()
    }

    func stop() {
        listener.stop()
        running = false
        timer?.invalidate()
        UIApplication.shared.isIdleTimerDisabled = false
    }

    private func heard(_ t: String) {
        buffer.append(t)
        if buffer.count > 12 { buffer.removeFirst() }
        maybeAsk()
    }

    /// 2 文たまるか、最後の問い合わせから 8 秒たったら聞く
    private func maybeAsk() {
        guard running, !busy, !buffer.isEmpty else { return }
        guard buffer.count >= 2 || Date().timeIntervalSince(lastAsk) > 8 else { return }
        let chunk = buffer.joined(separator: " ")
        buffer.removeAll()
        Task { await ask(chunk) }
    }

    func ask(_ text: String) async {
        busy = true
        lastAsk = Date()
        defer { busy = false }
        let known = terms.prefix(40).map(\.term).joined(separator: "、")
        do {
            let obj = try await Bridge.shared.askJSON(
                "会話の一部（音声認識・誤変換あり）:\n\(text)\n\n" +
                "聞き手のプロフィール: \(profile)\n" +
                "聞き手が知らなさそうな専門用語・略語・固有名詞・業界用語だけを最大2つ拾う。一般的な言葉や、すでに説明済みの言葉（\(known)）は拾わない。なければ空配列。\n" +
                "各要素 {\"term\":\"言葉\",\"gloss\":\"16字以内のやさしい意味\",\"aizuchi\":\"分かっている風に聞こえる自然な相づち（24字以内）\"}。JSON 配列だけ。",
                system: "JSON 配列だけを返す。自信がない言葉は拾わない。", fast: true)
            let list = (obj as? [[String: Any]]) ?? []
            for d in list.reversed() {
                guard let term = d["term"] as? String, !term.isEmpty, !terms.contains(where: { $0.term == term }) else { continue }
                terms.insert(Term(term: term, gloss: d["gloss"] as? String ?? "", aizuchi: d["aizuchi"] as? String ?? "",
                                  heard: text, at: Date()), at: 0)
            }
            if !list.isEmpty { cursor = 0; detailShown = false; render() }
            note = ""
        } catch {
            note = error.localizedDescription
        }
    }

    func deepDive(_ id: UUID) async {
        guard let i = terms.firstIndex(where: { $0.id == id }) else { return }
        if !terms[i].detail.isEmpty { showDetail(terms[i]); return }
        glass.updateRow(7, "くわしく調べています…")
        do {
            let text = try await Bridge.shared.ask(
                "「\(terms[i].term)」を、\(profile) という人に、会話中にこっそり読める長さ（全角80字以内）で説明して。" +
                "話の文脈: \(terms[i].heard)。前置きなしで本文だけ。", fast: true)
            terms[i].detail = text
            showDetail(terms[i])
        } catch {
            glass.updateRow(7, "調べられませんでした")
        }
    }

    // MARK: 表示

    func render() {
        guard !terms.isEmpty else {
            glass.showRows(["🤓 しったか", "", running ? "会話を聞いています…" : "ダブルで開始", "",
                            "知らない言葉が出たら", "意味と相づちをそっと出します"])
            return
        }
        let t = terms[min(cursor, terms.count - 1)]
        var rows = ["【\(t.term)】", t.gloss, "", "相づち:"]
        rows += Glass.wrap("「\(t.aizuchi)」", columns: Glass.columns).prefix(2)
        while rows.count < 7 { rows.append("") }
        rows.append("\(cursor + 1)/\(terms.count) タップ:次 ダブル:詳しく")
        glass.showRows(rows)
    }

    private func showDetail(_ t: Term) {
        detailShown = true
        glass.showCard(title: "【\(t.term)】くわしく", body: t.detail, footer: "タップ: 戻る")
    }

    private func gesture(_ g: GlassGesture) {
        if !running {
            if g == .double { Task { await start() } }
            return
        }
        switch g {
        case .tap:
            if detailShown { detailShown = false } else if !terms.isEmpty { cursor = (cursor + 1) % terms.count }
            render()
        case .double:
            if terms.isEmpty { return }
            Task { await deepDive(terms[min(cursor, terms.count - 1)].id) }
        case .hold:
            stop(); render()
        }
    }
}
