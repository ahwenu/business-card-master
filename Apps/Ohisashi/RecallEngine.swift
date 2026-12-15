import Combine
import Foundation
import UIKit

/// 「お久しぶりです ○○さん」「はじめまして ○○さん」を聞き取り、その人の情報をグラスに出す。
@MainActor
final class RecallEngine: ObservableObject {
    enum Mode: String { case reunion = "お久しぶり", first = "はじめまして" }

    enum State: Equatable {
        case idle
        case waitingName(Mode)      // 合言葉は聞こえたが名前がまだ
        case showing(UUID, Mode)
        case recording(UUID)        // 会話メモを取っている
    }

    @Published private(set) var state: State = .idle
    @Published private(set) var status = "待機中"
    @Published private(set) var lastHeard = ""
    @Published private(set) var candidates: [PeopleStore.Match] = []
    @Published var autoRegisterFirstMeet = true

    let listener = Listener()
    let store: PeopleStore
    private let glass = Glass.shared
    private let bridge = Bridge.shared
    private var page = 0
    private var memoLines: [String] = []
    private var lastTrigger: (UUID, Date)?
    private var waitTimer: Timer?
    private var cancellables = Set<AnyCancellable>()

    static let reunionWords = ["お久しぶり", "おひさしぶり", "お久し振り", "久しぶり", "ひさしぶり", "おひさ"]
    static let firstWords = ["はじめまして", "初めまして", "始めまして", "はじめまして"]
    static let honorifics = ["さん", "サン", "くん", "君", "ちゃん", "様", "さま", "先生", "氏"]

    init(store: PeopleStore) {
        self.store = store
        listener.silenceSeconds = 1.0
        listener.onPartial = { [weak self] t in self?.heard(t, final: false) }
        listener.onCommit = { [weak self] t in self?.heard(t, final: true) }
        glass.gestures.sink { [weak self] g in self?.gesture(g) }.store(in: &cancellables)
        glass.onConnected = { [weak self] in self?.showIdle() }
    }

    // MARK: 開始・停止

    func start() async {
        await listener.start()
        if listener.isRunning {
            UIApplication.shared.isIdleTimerDisabled = true
            showIdle()
        }
    }

    func stop() {
        listener.stop()
        UIApplication.shared.isIdleTimerDisabled = false
        state = .idle
        status = "停止中"
        glass.close()
    }

    func showIdle() {
        guard !isBusyOnGlass else { return }
        state = .idle
        status = "「お久しぶりです ○○さん」を待っています"
        glass.showRows(["おひさし  待機中", "", "「お久しぶりです ○○さん」", "「はじめまして ○○さん」", "で相手の情報を出します"])
    }

    private var isBusyOnGlass: Bool {
        if case .recording = state { return true }
        return false
    }

    // MARK: 聞き取り

    /// 認識途中の文でも判定する（敬称まで聞こえたらすぐ出す）。確定した文では敬称がなくても判定する。
    private func heard(_ text: String, final: Bool) {
        lastHeard = text
        if case .recording = state {
            if final { memoLines.append(text); glass.updateRow(6, "📝 " + text) }
            return
        }
        let flat = Self.flatten(text)

        if case .waitingName(let mode) = state {
            // 合言葉のあと、名前だけ遅れて聞こえた
            let name = Self.extractName(after: flat) ?? (final ? Self.trimTail(flat) : nil)
            if let name, !name.isEmpty { trigger(mode: mode, name: name) }
            return
        }

        guard let (mode, range) = Self.findWake(flat) else { return }
        let after = String(flat[range.upperBound...])
        let before = String(flat[..<range.lowerBound])
        if let name = Self.extractName(after: after) ?? Self.nameBefore(before) {
            trigger(mode: mode, name: name)
        } else if final {
            let rest = Self.trimTail(after)
            if !rest.isEmpty {
                trigger(mode: mode, name: rest)
            } else {
                awaitName(mode)
            }
        }
    }

    private func awaitName(_ mode: Mode) {
        state = .waitingName(mode)
        status = "\(mode.rawValue)… 名前を聞いています"
        glass.showRows(["\(mode.rawValue)…", "", "お名前を聞いています"])
        waitTimer?.invalidate()
        waitTimer = Timer.scheduledTimer(withTimeInterval: 7, repeats: false) { [weak self] _ in
            Task { @MainActor in
                guard let self, case .waitingName = self.state else { return }
                self.showIdle()
            }
        }
    }

    private func trigger(mode: Mode, name: String) {
        waitTimer?.invalidate()
        let matches = store.match(name)
        candidates = Array(matches.prefix(3))
        if let best = matches.first, best.score >= 0.8 {
            if let (id, at) = lastTrigger, id == best.person.id, Date().timeIntervalSince(at) < 20 { return }
            lastTrigger = (best.person.id, Date())
            listener.commitNow()
            show(best.person.id, mode: mode)
        } else if mode == .first, autoRegisterFirstMeet {
            listener.commitNow()
            var p = Person(name: name)
            p.met = "\(Person.dateFormatter.string(from: Date())) に初対面"
            p.lastMet = Date()
            store.upsert(p)
            lastTrigger = (p.id, Date())
            state = .showing(p.id, mode)
            page = 0
            status = "はじめまして: \(name)さんを登録しました"
            glass.showRows(["● \(name)さん  はじめまして", "人物帳に登録しました", "",
                            "ダブルタップで会話メモ開始", "終わったらもう一度ダブルタップ", "", "", "長押し: 閉じる"])
        } else {
            listener.commitNow()
            status = "「\(name)」は人物帳にいません"
            var rows = ["？ \(name)さん", "人物帳に見つかりません"]
            if !candidates.isEmpty {
                rows.append("近い人:")
                rows += candidates.prefix(2).map { "・\($0.person.displayName)" }
            }
            glass.showRows(rows)
            scheduleReturnToIdle(after: 8)
        }
    }

    // MARK: 表示

    private func show(_ id: UUID, mode: Mode) {
        guard let p = store.person(id) else { return }
        state = .showing(id, mode)
        page = 0
        status = "\(p.displayName)さんを表示中"
        renderCard(p, mode: mode, briefPending: true)
        Task { await enrich(id, mode: mode) }
    }

    private func renderCard(_ p: Person, mode: Mode, briefPending: Bool) {
        var rows: [String] = []
        let head = "● \(p.displayName)さん" + (p.sinceText.map { "  \($0)" } ?? "")
        rows.append(head)
        let orgLine = [p.org, p.role].filter { !$0.isEmpty }.joined(separator: " / ")
        rows.append(orgLine.isEmpty ? (p.met.isEmpty ? "" : p.met) : orgLine)
        // Claude の要約があれば使う。なければ手元のメモから
        let body: [String]
        if !p.brief.isEmpty {
            body = p.brief
        } else {
            var local: [String] = []
            if !p.met.isEmpty, !orgLine.isEmpty { local.append(p.met) }
            local += p.topics.map { "・" + $0 }
            if let memo = p.memos.last { local.append("前回: " + memo.summary) }
            if local.isEmpty, !p.notes.isEmpty { local.append(p.notes) }
            body = local
        }
        rows += Glass.wrap(body.joined(separator: "\n"), columns: Glass.columns).prefix(5)
        while rows.count < 7 { rows.append("") }
        rows = Array(rows.prefix(7))
        if briefPending {
            rows[6] = p.x.isEmpty ? "Claude で要約中…" : "X と要約を確認中…"
        }
        rows.append("タップ:詳しく ダブル:メモ 長押し:閉")
        glass.showRows(rows)
    }

    /// Claude で要約し直し、X の最近の投稿も踏まえる（1 日以内の要約は使い回す）
    private func enrich(_ id: UUID, mode: Mode) async {
        guard let p = store.person(id) else { return }
        if let at = p.briefAt, Date().timeIntervalSince(at) < 86_400, !p.brief.isEmpty {
            renderCard(p, mode: mode, briefPending: false)
            return
        }
        do {
            var person = p.exportForAI
            if !p.x.isEmpty { person["x"] = p.x }
            let json = try await bridge.post("/person/brief", ["person": person, "mode": mode == .reunion ? "reunion" : "first"], timeout: 150)
            let lines = (json["lines"] as? [String]) ?? []
            let x = json["x"] as? String ?? ""
            store.update(id) { $0.brief = lines; $0.briefAt = Date(); if !x.isEmpty { $0.xDigest = x } }
            guard case .showing(let showing, _) = state, showing == id, page == 0, let fresh = store.person(id) else { return }
            renderCard(fresh, mode: mode, briefPending: false)
        } catch {
            guard case .showing(let showing, _) = state, showing == id, page == 0 else { return }
            glass.updateRow(6, "（要約なし: Mac 未接続）")
        }
    }

    private func showDetail(_ p: Person) {
        var parts: [String] = ["● \(p.displayName)さん 詳細"]
        if !p.met.isEmpty { parts.append("出会い: " + p.met) }
        if let d = p.lastMet { parts.append("前回: " + Person.dateFormatter.string(from: d)) }
        if !p.notes.isEmpty { parts.append(p.notes) }
        for m in p.memos.suffix(2).reversed() { parts.append("\(Person.dateFormatter.string(from: m.date)) \(m.summary)") }
        glass.showCard(title: parts[0], body: parts.dropFirst().joined(separator: "\n"), footer: "タップ:X  長押し:閉")
    }

    private func showX(_ p: Person) {
        let body = p.xDigest.isEmpty ? (p.x.isEmpty ? "X のアカウント未登録" : "X の情報はまだありません") : p.xDigest
        glass.showCard(title: "X @\(p.x)", body: body, footer: "タップ:戻る  長押し:閉")
    }

    // MARK: グラスの操作

    private func gesture(_ g: GlassGesture) {
        switch state {
        case .showing(let id, let mode):
            guard let p = store.person(id) else { return }
            switch g {
            case .tap:
                page = (page + 1) % 3
                switch page {
                case 1: showDetail(p)
                case 2: showX(p)
                default: renderCard(p, mode: mode, briefPending: false)
                }
            case .double: startMemo(id)
            case .hold: showIdle()
            }
        case .recording(let id):
            if g == .double || g == .hold { Task { await finishMemo(id) } }
        case .waitingName:
            if g == .hold { showIdle() }
        case .idle:
            if g == .hold { showIdle() }
        }
    }

    // MARK: 会話メモ

    func startMemo(_ id: UUID) {
        guard let p = store.person(id) else { return }
        memoLines = []
        state = .recording(id)
        status = "\(p.displayName)さんとの会話をメモ中"
        glass.showRows(["● 会話メモ中", "\(p.displayName)さん", "", "話した内容を Claude が", "要点にまとめて残します", "", "", "ダブルタップ: 終了して保存"])
    }

    func finishMemo(_ id: UUID) async {
        let transcript = memoLines.joined(separator: "\n")
        memoLines = []
        state = .showing(id, .reunion)
        store.update(id) { $0.lastMet = Date() }
        guard !transcript.isEmpty else {
            glass.showRows(["会話メモ", "聞き取れた内容がありませんでした"])
            scheduleReturnToIdle(after: 4)
            return
        }
        glass.showRows(["会話メモ", "Claude がまとめています…"])
        status = "会話メモをまとめています"
        guard let p = store.person(id) else { return }
        do {
            let obj = try await bridge.askJSON(
                "次は \(p.displayName)さんとの会話の文字起こし（自分と相手の声が混ざっている、誤変換あり）。\n" +
                "人物メモに残す要点を JSON で返して: {\"summary\":\"60字以内の要約\",\"topics\":[\"次に会ったとき使える話題\"],\"facts\":[\"相手について新しく分かった事実\"]}\n\n" + transcript,
                system: "JSON だけを返す。文字起こしにないことは書かない。", fast: true)
            let d = obj as? [String: Any] ?? [:]
            let summary = d["summary"] as? String ?? transcript.prefix(60).description
            let topics = d["topics"] as? [String] ?? []
            let facts = d["facts"] as? [String] ?? []
            store.update(id) { person in
                person.memos.append(ConversationMemo(date: Date(), summary: summary))
                for t in topics where !person.topics.contains(t) { person.topics.append(t) }
                if !facts.isEmpty { person.notes += (person.notes.isEmpty ? "" : "\n") + facts.joined(separator: "\n") }
                person.briefAt = nil
            }
            glass.showCard(title: "✓ メモを保存しました", body: summary, footer: "長押し: 閉じる")
            status = "会話メモを保存しました"
        } catch {
            store.update(id) { $0.memos.append(ConversationMemo(date: Date(), summary: String(transcript.prefix(120)))) }
            glass.showCard(title: "メモを保存（要約なし）", body: String(transcript.prefix(80)), footer: "長押し: 閉じる")
            status = "Mac につながらないので、文字起こしのまま保存しました"
        }
    }

    private func scheduleReturnToIdle(after seconds: TimeInterval) {
        let snapshot = state
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds) { [weak self] in
            guard let self, self.state == snapshot else { return }
            self.showIdle()
        }
    }

    /// 画面から試すとき用
    func simulate(_ text: String) {
        heard(text, final: true)
    }

    // MARK: 文字列の解析

    static func flatten(_ s: String) -> String {
        s.filter { !" 　、。,.!！?？「」\n".contains($0) }
    }

    static func findWake(_ flat: String) -> (Mode, Range<String.Index>)? {
        var best: (Mode, Range<String.Index>)?
        for (mode, words) in [(Mode.reunion, reunionWords), (Mode.first, firstWords)] {
            for w in words {
                if let r = flat.range(of: w, options: .backwards) {
                    if best == nil || r.lowerBound > best!.1.lowerBound { best = (mode, r) }
                }
            }
        }
        return best
    }

    /// 「です」「ですね」などを除いたあと、敬称の手前までを名前とする
    static func extractName(after raw: String) -> String? {
        var s = raw
        for prefix in ["ですね", "です", "でございます", "ぶりです", "りです", "ね", "よ"] where s.hasPrefix(prefix) {
            s.removeFirst(prefix.count)
        }
        for h in honorifics {
            if let r = s.range(of: h) {
                let name = String(s[..<r.lowerBound])
                if !name.isEmpty, name.count <= 12 { return name }
            }
        }
        return nil
    }

    /// 「田中さん、お久しぶりです」のように名前が先に来たとき
    static func nameBefore(_ before: String) -> String? {
        for h in honorifics {
            if let r = before.range(of: h, options: .backwards) {
                let head = String(before[..<r.lowerBound])
                let name = String(head.suffix(8))
                if !name.isEmpty { return name }
            }
        }
        return nil
    }

    static func trimTail(_ s: String) -> String {
        var t = s
        for prefix in ["ですね", "です", "でございます"] where t.hasPrefix(prefix) { t.removeFirst(prefix.count) }
        for suffix in ["ですね", "です", "ですか", "ね", "よ"] where t.hasSuffix(suffix) { t.removeLast(suffix.count) }
        return String(t.prefix(10))
    }
}
