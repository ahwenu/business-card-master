import Combine
import ImageIO
import Foundation
import UIKit

/// 「お久しぶりです ○○さん」「はじめまして ○○さん」を聞き取り、その人の情報をグラスに出す。
@MainActor
final class RecallEngine: ObservableObject {
    enum Mode: String { case reunion = "お久しぶり", first = "はじめまして" }
    /// スマホを閉じてもグラスとつないだまま動かすか（設定）
    nonisolated static let keepInBackgroundKey = "meishi.keepInBackground"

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
    /// 「近い人」をえらんでいるところ。↑↓←→ に少し傾けて 1〜4 番、グラスのタップで次の 4 人
    struct Choice: Equatable {
        let heard: String
        let mode: Mode
        let people: [UUID]
        var offset = 0
        let token = UUID()
    }
    @Published private(set) var choice: Choice? { didSet { nod.choosing = choice != nil } }
    static let choiceArrows = ["↑", "↓", "←", "→"]
    @Published var autoRegisterFirstMeet = true
    /// 会話モード（OpenAI Realtime）中。待ち受け・音声操作はマイクを手放す
    @Published var conversing = false
    lazy var conversation = ConversationMode(engine: self)
    /// 顎を引いて戻す → ページ送り（グラスのタップと同じ）
    let nod = ChinNod()

    let listener = Listener()
    let store: PeopleStore
    private let glass = Glass.shared
    private let bridge = Bridge.shared
    private var page = 0
    private var sheetIndex = 0
    private var moreSheets = false
    private var manualPaging = false
    private var pendingCard: UUID?
    private var lookup: Task<Void, Never>?
    private var digest = ""
    private var cardID = UUID()
    private var memoLines: [String] = []

    /// 「はじめまして／お久しぶりです ○○さん」で名刺を出した人との会話を、次の合言葉まで自動で記録する
    struct Capture: Codable {
        let personID: UUID
        var lines: [String] = []
        var startedAt = Date()
    }
    @Published private(set) var capture: Capture? { didSet { persistCapture() } }
    private static let captureKey = "meishi.autoCapture"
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
        nod.onNod = { [weak self] in self?.nodded() }
        nod.onLookBack = { [weak self] in self?.lookedBack() }
        nod.onFlick = { [weak self] f in self?.flicked(f) }
        // 前回、記録の途中でアプリが終わっていたら、その分を名刺一覧に残す
        if let data = UserDefaults.standard.data(forKey: Self.captureKey),
           let saved = try? JSONDecoder().decode(Capture.self, from: data) {
            capture = saved
            Task { await flushCapture() }
        }
        glass.onConnected = { [weak self] in
            guard let self else { return }
            if let id = self.pendingCard, case .showing(id, let mode) = self.state,
               !self.manualPaging, self.store.person(id) != nil {
                self.show(id, mode: mode, fromBook: true)
            } else if self.glass.mirror.isEmpty { self.showIdle() }
            else { self.glass.showRows(self.glass.mirror, portrait: self.glass.portrait) }
        }
    }

    // MARK: 開始・停止

    var beforeListening: ((Listener.Source) async -> Void)?
    var afterListening: ((Bool) async -> Void)?
    func start() async {
        guard !listener.isRunning else { return }
        await beforeListening?(listener.source)
        listener.hints = speechHints
        await listener.start()
        await afterListening?(listener.isRunning)
        if listener.isRunning {
            UIApplication.shared.isIdleTimerDisabled = true
            showIdle()
        }
    }

    func stop() {
        lookup?.cancel()
        listener.stop()
        Task { await flushCapture() }
        UIApplication.shared.isIdleTimerDisabled = false
        state = .idle
        status = "停止中"
        showIdle()
    }

    /// 待ち受けも会話モードもしていないか（このときはタイトル画面を出す）
    var showsTitle: Bool { !listener.isRunning && !conversing && choice == nil && state == .idle }

    private lazy var titleImage: CGImage? = {
        let image = TitleLens.glassImage()
        #if DEBUG
        // 動作確認用: グラスに送るタイトル画像を Documents/glass-title.png に残す
        if let image, let png = UIImage(cgImage: image).pngData() {
            try? png.write(to: FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0].appendingPathComponent("glass-title.png"))
        }
        print("[Title] glass image", image.map { "\($0.width)x\($0.height)" } ?? "nil")
        #endif
        return image
    }()

    func showIdle() {
        guard !isBusyOnGlass else { return }
        lookup?.cancel()
        choice = nil
        if !listener.isRunning {
            state = .idle
            status = "「待ち受け」か「会話モード」で始めます"
            if let titleImage { glass.showSplash(titleImage) }
            return
        }
        state = .idle
        status = "「お久しぶりです ○○さん」を待っています"
        glass.showRows(["名刺マスター  待機中", "", "「お久しぶりです ○○さん」", "「はじめまして ○○さん」", "で相手の情報を出します"])
    }

    private var isBusyOnGlass: Bool {
        if conversing { return true }
        if case .recording = state { return true }
        return false
    }

    // MARK: 聞き取り

    /// 認識途中の文でも判定する（敬称まで聞こえたらすぐ出す）。確定した文では敬称がなくても判定する。
    private func heard(_ text: String, final: Bool) {
        lastHeard = text
        if !conversing, ConversationMode.isStartPhrase(text) {
            if case .recording = state {} else {
                Task { await conversation.start() }
                return
            }
        }
        if case .recording = state {
            if final { memoLines.append(text); glass.updateRow(6, "📝 " + text) }
            return
        }
        let flat = Self.flatten(text)
        // 合言葉でない確定した文は、記録中の人との会話として残す
        let waiting: Bool = { if case .waitingName = state { return true }; return false }()
        if final, capture != nil, !waiting, Self.findWake(flat) == nil, !ConversationMode.isStartPhrase(text) {
            let line = text.trimmingCharacters(in: .whitespacesAndNewlines)
            if !line.isEmpty { capture?.lines.append(line) }
        }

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
        choice = nil
        if let best = matches.first, best.score >= 0.8 {
            if let (id, at) = lastTrigger, id == best.person.id, Date().timeIntervalSince(at) < 20 { return }
            lastTrigger = (best.person.id, Date())
            listener.commitNow()
            beginCapture(best.person.id)
            show(best.person.id, mode: mode)
        } else if mode == .first, autoRegisterFirstMeet, (matches.first?.score ?? 0) < 0.55 {
            listener.commitNow()
            registerFirstMeet(name, mode: mode)
        } else {
            listener.commitNow()
            lookup?.cancel()
            cardID = UUID()
            state = .idle
            status = "「\(name)」は名刺一覧にいません"
            if matches.isEmpty {
                glass.showRows(["？ \(name)さん", "名刺一覧に見つかりません"])
                scheduleReturnToIdle(after: 8)
            } else {
                choice = Choice(heard: name, mode: mode, people: matches.prefix(12).map(\.person.id))
                renderChoice()
            }
        }
    }

    /// 聞き取った名前で、はじめましての人を名刺一覧に登録する（候補をえらばずに新しい人として登録するときも）
    func registerFirstMeet(_ name: String, mode: Mode = .first) {
            choice = nil
            lookup?.cancel()
            digest = ""
            var p = Person(name: name)
            p.met = "\(Person.dateFormatter.string(from: Date())) に初対面"
            p.lastMet = Date()
            store.upsert(p)
            lastTrigger = (p.id, Date())
            beginCapture(p.id)
            state = .showing(p.id, mode)
            page = 0
            status = "はじめまして: \(name)さんを登録しました"
            glass.showRows(["● \(name)さん  はじめまして", "名刺一覧に登録しました", "",
                            "ダブルタップで会話メモ開始", "終わったらもう一度ダブルタップ", "", "", "長押し: 閉じる"])
    }

    // MARK: 表示

    private func show(_ id: UUID, mode: Mode, fromBook: Bool = false) {
        guard let p = store.person(id) else { return }
        state = .showing(id, mode)
        page = 0
        status = "\(p.displayName)さんを表示中"
        lookup?.cancel()
        cardID = UUID()
        digest = ""
        manualPaging = false
        pendingCard = glass.isConnected ? nil : id
        sheetIndex = 0
        renderCard(p, mode: mode, briefPending: p.xDigestAt == nil && (!fromBook || !p.x.isEmpty))
        #if !targetEnvironment(simulator)
        if fromBook || (!glass.isPaused && glass.hasRegisteredGlass) {
            glass.connectForCard()
        }
        #endif
        let token = cardID
        if !p.x.isEmpty {
            let deadline = ContinuousClock.now + .seconds(5)
            lookup = Task { await interests(p, token: token, deadline: deadline) }
        } else {
            if !fromBook { Task { await enrich(id, mode: mode) } }
        }
    }

    // 同じアカウントの先読みと名刺表示は一つのリクエストを共有する。
    private struct Summary {
        let text: String
        let claude: Bool
    }
    private var pending: [String: Task<Summary?, Never>] = [:]

    // 本人の公開プロフィール画像だけを取得する。名刺一覧の名前やメモは送らない。
    private var iconRequests: [String: Task<CGImage?, Never>] = [:]

    private func iconURL(_ handle: String) -> URL? {
        guard handle.range(of: "^[a-zA-Z0-9_]{1,15}$", options: .regularExpression) != nil else { return nil }
        return URL.cachesDirectory.appending(path: "ohisashi-x-" + handle.lowercased() + ".png")
    }

    private func cachedIcon(_ handle: String) -> CGImage? {
        if let png = store.people.first(where: { $0.x.lowercased() == handle.lowercased() })?.xProfile?.png,
           let image = UIImage(data: png)?.cgImage { return image }
        guard let url = iconURL(handle) else { return nil }
        return UIImage(contentsOfFile: url.path)?.cgImage
    }

    private func loadIcon(_ handle: String) async -> CGImage? {
        let key = handle.lowercased()
        guard let file = iconURL(key) else { return nil }
        if let date = store.people.first(where: { $0.x.lowercased() == key })?.xProfile?.imageDate,
           Date().timeIntervalSince(date) < 86400, let image = cachedIcon(key) { return image }
        if let running = iconRequests[key] { return await running.value }
        let task = Task<CGImage?, Never> { [store] in
            struct Profile: Decodable {
                struct Account: Decodable { let screen_name: String; let avatar_url: URL; let name: String; let description: String? }
                let user: Account
            }
            do {
                let session = URLSession.shared
                guard let url = URL(string: "https://api.fxtwitter.com/" + key) else { return nil }
                let (data, _) = try await session.data(for: URLRequest(url: url, timeoutInterval: 6))
                let account = try JSONDecoder().decode(Profile.self, from: data).user
                guard account.screen_name.lowercased() == key else { return nil }
                for p in store.people where p.x.lowercased() == key {
                    store.update(p.id) {
                        $0.xProfile = Person.XProfile(name: account.name, bio: account.description ?? "",
                                                     png: $0.xProfile?.png, imageDate: $0.xProfile?.imageDate)
                    }
                }
                let avatar = account.avatar_url
                guard avatar.scheme == "https",
                      avatar.host == "pbs.twimg.com", avatar.path.hasPrefix("/profile_images/") else { return nil }
                let bigger = avatar.absoluteString.replacingOccurrences(of: "_normal.", with: "_bigger.")
                let (bytes, response) = try await session.data(for: URLRequest(url: URL(string: bigger) ?? avatar, timeoutInterval: 6))
                guard response.mimeType?.hasPrefix("image/") == true, bytes.count <= 2_000_000,
                      let source = CGImageSourceCreateWithData(bytes as CFData, nil),
                      let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                        kCGImageSourceCreateThumbnailFromImageAlways: true,
                        kCGImageSourceCreateThumbnailWithTransform: true,
                        kCGImageSourceThumbnailMaxPixelSize: 80
                      ] as CFDictionary), image.width == image.height else { return nil }
                if let png = UIImage(cgImage: image).pngData() {
                    try? png.write(to: file, options: .atomic)
                    for p in store.people where p.x.lowercased() == key {
                        store.update(p.id) {
                            $0.xProfile?.png = png
                            $0.xProfile?.imageDate = Date()
                        }
                    }
                }
                return image
            } catch { return nil }
        }
        iconRequests[key] = task
        defer { iconRequests[key] = nil }
        return await task.value
    }

    func prefetchIcons() async {
        var seen = Set<String>()
        for p in store.people {
            guard !Task.isCancelled else { return }
            if !p.x.isEmpty, seen.insert(p.x.lowercased()).inserted { _ = await loadIcon(p.x) }
        }
    }

    func prefetch() async {
        var seen = Set<String>()
        for person in store.people {
            if Task.isCancelled { return }
            let key = person.x.lowercased()
            guard !key.isEmpty, seen.insert(key).inserted,
                  store.people.contains(where: { $0.x.lowercased() == key && !$0.hasFreshSummary }) else { continue }
            _ = await fetchSummary(person.x)
        }
    }

    private func fetchSummary(_ handle: String) async -> Summary? {
        let key = handle.lowercased()
        if let task = pending[key] { return await task.value }
        let task = Task<Summary?, Never> { [bridge, store] in
            guard let response = try? await bridge.post("/x/interests", ["handle": handle], timeout: 110),
                  let count = response["count"] as? Int, count > 0,
                  let text = response["digest"] as? String, !text.isEmpty else { return nil }
            let summary = Summary(text: "直近の公開投稿 \(count)件\n" + text,
                                  claude: response["source"] as? String == "claude")
            if summary.claude {
                for p in store.people where p.x.lowercased() == key {
                    store.update(p.id) { $0.xDigest = summary.text; $0.xDigestAt = Date() }
                }
            }
            return summary
        }
        pending[key] = task
        defer { pending[key] = nil }
        return await task.value
    }

    private func interests(_ person: Person, token: UUID, deadline: ContinuousClock.Instant) async {
        let cached = person.xDigestAt != nil && !person.xDigest.isEmpty
        let response = cached ? nil : await fetchSummary(person.x)
        try? await Task.sleep(until: deadline, clock: .continuous)
        guard !Task.isCancelled, token == cardID, case .showing(let id, _) = state,
              id == person.id, let current = store.person(id), current.x == person.x else { return }
        if current.hasFreshSummary {
            digest = current.xDigest
        } else if cached {
            digest = current.xDigest.replacingOccurrences(of: "直近の公開投稿", with: "前回の公開投稿")
        } else if let response {
            digest = response.text
        } else {
            digest = "Xの要約を取得できません"
            if page == 0 { glass.updateRow(6, digest) }
            if page == 2 { showX(current) }
            return
        }
        if (page == 0 && !manualPaging) || (page == 2 && sheetIndex == 0) {
            page = 2
            showX(current)
        }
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
        let image = cachedIcon(p.x)
        glass.showRows(rows, portrait: image)
        if image == nil, !p.x.isEmpty {
            let token = cardID
            Task {
                guard let loaded = await loadIcon(p.x), token == cardID, page == 0,
                      state == .showing(p.id, mode), store.person(p.id)?.x == p.x,
                      glass.mirror == rows.map({ Glass.clip($0, columns: Glass.columns) }) else { return }
                glass.showRows(rows, portrait: loaded)
            }
        }
    }

    /// X 未登録の人は名刺と会話メモを Claude で要約する（1 日以内の要約は使い回す）
    private func enrich(_ id: UUID, mode: Mode) async {
        guard let p = store.person(id) else { return }
        if let at = p.briefAt, Date().timeIntervalSince(at) < 86_400, !p.brief.isEmpty {
            renderCard(p, mode: mode, briefPending: false)
            return
        }
        do {
            let person = p.exportForAI

            let json = try await bridge.post("/person/brief", ["person": person, "mode": mode == .reunion ? "reunion" : "first"], timeout: 150)
            let lines = (json["lines"] as? [String]) ?? []
            guard store.person(id)?.x.isEmpty == true else { return }
            store.update(id) { $0.brief = lines; $0.briefAt = Date() }
            guard case .showing(let showing, _) = state, showing == id, page == 0, let fresh = store.person(id) else { return }
            renderCard(fresh, mode: mode, briefPending: false)
        } catch {
            guard case .showing(let showing, _) = state, showing == id, page == 0 else { return }
            glass.updateRow(6, "（要約なし: Mac 未接続）")
        }
    }

    private func detailLines(_ p: Person) -> [String] {
        var fields: [String] = []
        func add(_ label: String, _ value: String) {
            if !value.isEmpty { fields.append(label + " " + value) }
        }
        add("名前", p.name)
        add("読み", p.reading)
        add("呼び方", p.aliases.joined(separator: "、"))
        add("所属", p.org)
        add("役割", p.role)
        add("出会い", p.met)
        if let d = p.lastMet { add("前回", Person.dateFormatter.string(from: d)) }
        add("話題", p.topics.joined(separator: "、"))
        add("メモ", p.notes)
        add("要約", p.brief.joined(separator: "、"))
        for memo in p.memos.reversed() { add(Person.dateFormatter.string(from: memo.date), memo.summary) }
        return fields
    }

    private func section(_ p: Person) -> (String, [String]) {
        switch page {
        case 1: return ("人物情報", detailLines(p))
        case 2:
            let text = digest.isEmpty ? (p.hasFreshSummary ? p.xDigest : "Xを確認中…") : digest
            return ("X @" + p.x, [text])
        default:
            let profile = p.xProfile
            return ("Xプロフィール", ["@" + p.x, profile?.name ?? p.name, profile?.bio ?? "自己紹介を取得できません"])
        }
    }

    private func nextSection(_ p: Person) -> Int {
        switch page {
        case 0: return 1
        case 1: return p.x.isEmpty ? 0 : 2
        case 2: return p.xProfile == nil ? 0 : 3
        default: return 0
        }
    }

    private func renderSection(_ p: Person) {
        let (title, fields) = section(p)
        let lines = Glass.wrap(fields.joined(separator: "\n"), columns: Glass.columns)
        let capacity = Glass.maxRows - 2
        let total = max(1, (lines.count + capacity - 1) / capacity)
        sheetIndex = min(sheetIndex, total - 1)
        let start = sheetIndex * capacity
        let body = Array(lines.dropFirst(start).prefix(capacity))
        let next = sheetIndex + 1 < total ? "次へ" : ["名刺", "詳細", "X", "紹介"][nextSection(p)]
        let number = total > 1 ? " \(sheetIndex + 1)/\(total)" : ""
        let header = Glass.clip(title, columns: Glass.columns - Double(number.count) * 0.55) + number
        var rows = [header] + body
        while rows.count < Glass.maxRows - 1 { rows.append("") }
        rows.append("タップ:\(next)  長押し:閉じる")
        glass.showRows(rows, portrait: page == 3 ? cachedIcon(p.x) : nil)
        moreSheets = sheetIndex + 1 < total
    }

    private func showX(_ p: Person) {
        sheetIndex = 0
        renderSection(p)
    }

    func selectPerson(_ id: UUID) {
        guard !isBusyOnGlass else { return }
        waitTimer?.invalidate()
        show(id, mode: .reunion, fromBook: true)

    }

    func removedPeople(_ ids: [UUID]) {
        if case .showing(let id, _) = state, ids.contains(id) { showIdle() }
    }

    // MARK: グラスの操作

    func firstPage() {
        guard case .showing(let id, let mode) = state, let person = store.person(id) else { return }
        manualPaging = true
        page = 0
        sheetIndex = 0
        renderCard(person, mode: mode, briefPending: false)
    }

    func previousPage() {
        guard case .showing(let id, _) = state, let person = store.person(id) else { return }
        manualPaging = true
        if sheetIndex > 0 { sheetIndex -= 1 }
        else if page > 1 { page -= 1; sheetIndex = Int.max }
        else { firstPage(); return }
        renderSection(person)
    }

    func gesture(_ g: GlassGesture) {
        if conversing { conversation.gesture(g); return }
        handleGesture(g)
    }

    /// 顎を引いて戻したとき。名刺を出しているならページを送る
    private func nodded() {
        if conversing { conversation.nextPage(); return }
        pageCard()
    }

    /// 待ち受けの聞き取りに渡すヒント。辞書の読み → 名刺一覧の読み・名前・呼び名の順（多すぎると効かないので 100 まで）
    var speechHints: [String] {
        var out: [String] = []
        func add(_ s: String) {
            let t = s.trimmingCharacters(in: .whitespaces)
            guard !t.isEmpty, t.count <= 20, !out.contains(t) else { return }
            out.append(t)
        }
        for w in conversation.words { add(w.reading); add(w.spelling) }
        let people = store.reachable.sorted { ($0.lastMet ?? .distantPast) > ($1.lastMet ?? .distantPast) }
        for p in people { add(p.reading); add(p.name) }
        for p in people { p.aliases.forEach(add) }
        return Array(out.prefix(100))
    }

    // MARK: 近い人をえらぶ

    private func renderChoice() {
        guard let c = choice else { return }
        let page = Array(c.people.dropFirst(c.offset).prefix(4))
        var rows = ["？ \(c.heard)さん  近い人は？"]
        for (i, id) in page.enumerated() {
            rows.append("\(Self.choiceArrows[i]) \(store.person(id)?.displayName ?? "")")
        }
        rows.append("")
        if c.people.count > 4 {
            let pages = (c.people.count + 3) / 4
            rows.append("タップ: 次の候補 \(c.offset / 4 + 1)/\(pages)")
        }
        rows.append("少し傾ける: えらぶ 長押し: 閉じる")
        status = "近い人をえらんでいます（\(c.heard)）"
        glass.showRows(rows)
        // しばらく何もしなければ待ち受けに戻る
        let token = c.token, offset = c.offset
        DispatchQueue.main.asyncAfter(deadline: .now() + 15) { [weak self] in
            guard let self, self.choice?.token == token, self.choice?.offset == offset else { return }
            self.showIdle()
        }
    }

    /// 候補を 1 つえらぶ（0〜3 = ↑↓←→）
    func pickChoice(_ slot: Int) {
        guard let c = choice else { return }
        let page = Array(c.people.dropFirst(c.offset).prefix(4))
        guard page.indices.contains(slot) else { return }
        choice = nil
        lastTrigger = (page[slot], Date())
        beginCapture(page[slot])
        show(page[slot], mode: c.mode)
    }

    /// 次の 4 人（最後まで行ったら最初に戻る）
    func nextChoices() {
        guard var c = choice, c.people.count > 4 else { return }
        c.offset = c.offset + 4 < c.people.count ? c.offset + 4 : 0
        choice = c
        renderChoice()
    }

    private func flicked(_ f: ChinNod.Flick) {
        guard choice != nil, !conversing else { return }
        switch f {
        case .up: pickChoice(0)
        case .down: pickChoice(1)
        case .left: pickChoice(2)
        case .right: pickChoice(3)
        case .holdDown: nextChoices()
        }
    }

    /// 左を向いて正面に戻したとき。一つ前のページへ、名刺の最初のページなら待ち受け画面へ戻る
    private func lookedBack() {
        if conversing { conversation.previousPage(); return }
        backOne()
    }

    /// 一つ前の画面に戻る。戻れたら true
    @discardableResult
    func backOne() -> Bool {
        switch state {
        case .showing:
            if page == 0 && sheetIndex == 0 { showIdle() } else { previousPage() }
            return true
        case .waitingName:
            showIdle()
            return true
        default:
            return false
        }
    }

    /// 名刺のページを 1 つ送る（タップと同じ）。名刺を出していなければ何もしない
    @discardableResult
    func pageCard() -> Bool {
        guard case .showing = state else { return false }
        handleGesture(.tap)
        return true
    }

    private func handleGesture(_ g: GlassGesture) {
        if choice != nil {
            switch g {
            case .tap: nextChoices()
            case .double: pickChoice(0)
            case .hold: showIdle()
            }
            return
        }
        switch state {
        case .showing(let id, let mode):
            guard let p = store.person(id) else { return }
            switch g {
            case .tap:
                manualPaging = true
                if page != 0 && moreSheets {
                    sheetIndex += 1
                } else {
                    page = nextSection(p)
                    sheetIndex = 0
                }
                if page == 0 { renderCard(p, mode: mode, briefPending: false) }
                else { renderSection(p) }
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

    // MARK: 会話の自動記録

    /// 合言葉で名刺を出した人の記録を始める。前の人の記録があれば先に名刺一覧へ保存する
    private func beginCapture(_ id: UUID) {
        if capture?.personID == id { return }
        let previous = capture
        capture = Capture(personID: id)
        if let previous { Task { await saveCapture(previous) } }
    }

    /// 記録中の会話を名刺一覧に保存して終える
    func flushCapture() async {
        guard let c = capture else { return }
        capture = nil
        await saveCapture(c)
    }

    private func saveCapture(_ c: Capture) async {
        let transcript = c.lines.joined(separator: "\n")
        guard transcript.count >= 8, store.person(c.personID) != nil else { return }
        let summary = await summarizeAndSave(c.personID, transcript: transcript)
        if let p = store.person(c.personID) {
            status = "\(p.displayName)さんとの会話を名刺一覧に残しました" + (summary == nil ? "（要約なし）" : "")
        }
    }

    private func persistCapture() {
        if let capture, let data = try? JSONEncoder().encode(capture) {
            UserDefaults.standard.set(data, forKey: Self.captureKey)
        } else {
            UserDefaults.standard.removeObject(forKey: Self.captureKey)
        }
    }

    /// 文字起こしを Claude で要約して名刺一覧に足す。Mac につながらなければ文字起こしのまま残して nil を返す
    @discardableResult
    private func summarizeAndSave(_ id: UUID, transcript: String) async -> String? {
        guard let p = store.person(id) else { return nil }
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
                person.lastMet = Date()
                person.briefAt = nil
            }
            return summary
        } catch {
            store.update(id) {
                $0.memos.append(ConversationMemo(date: Date(), summary: String(transcript.prefix(300))))
                $0.lastMet = Date()
            }
            return nil
        }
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

#if DEBUG && targetEnvironment(simulator)
extension RecallEngine {
    func verifyCard() async {
        let args = ProcessInfo.processInfo.arguments
        if args.contains("-primeCard") {
            bridge.baseURL = "http://127.0.0.1:8787"
            store.registerFamitsu()
            return
        }
        guard args.contains("-verifyCard") else { return }
        bridge.baseURL = "http://127.0.0.1:8787"
        guard let p = store.people.first(where: { $0.x == "famitsu" }), p.hasFreshSummary else { return }
        if let icon = cachedIcon(p.x) {
            let long = String(repeating: "あ", count: 16)
            glass.showRows([long, long, "", ""], portrait: icon)
            assert(glass.portraitRow == 2 && glass.portrait != nil)
            glass.showRows(Array(repeating: long, count: 8), portrait: icon)
            assert(glass.portrait == nil && glass.mirror.allSatisfy { $0 == long })
            glass.showRows(["画像なし"])
            assert(glass.portrait == nil)
        }
        simulate("お久しぶりですファミ通さん")
        let start = Date()
        try? await Task.sleep(for: .seconds(4))
        let initial = glass.mirror.contains("ゲーム情報サイト") && glass.portrait != nil
        await lookup?.value
        let elapsed = Date().timeIntervalSince(start)
        let result = glass.mirror.joined(separator: "|")
        let passed = initial && glass.portrait == nil && elapsed >= 4.99 && elapsed < 5.5 && digest == p.xDigest && page == 2 && result.contains("話題：") && !result.contains("START") && !result.contains("END")
        if args.contains("-verifyPages") {
            selectPerson(p.id)
            assert(glass.portrait != nil)
            gesture(.tap)
            assert(page == 1 && glass.mirror.contains("所属 ゲーム情報サイト"))
            while page == 1 { gesture(.tap) }
            assert(page == 2)
            while page == 2 { gesture(.tap) }
            assert(page == 3)
            var actual = ""
            while page == 3 {
                actual += glass.mirror.dropFirst().dropLast().joined()
                gesture(.tap)
            }
            assert(actual.contains((p.xProfile?.bio ?? "").replacingOccurrences(of: "\n", with: "")))
            assert(page == 0)
            gesture(.hold)
            assert(state == .idle)
        }
        let report = "pass=\(passed) seconds=\(elapsed) \(result)"
        try? report.write(to: URL.documentsDirectory.appending(path: "verification.txt"), atomically: true, encoding: .utf8)
    }
}
#endif

#if DEBUG && !targetEnvironment(simulator)
extension RecallEngine {
    func presentRegisteredCard() async {
        guard ProcessInfo.processInfo.arguments.contains("-presentFamitsu"),
              let p = store.people.first(where: { $0.x.lowercased() == "famitsu" }) else { return }
        let file = URL.documentsDirectory.appending(path: "glass-check.txt")
        var log = ""
        func record(_ step: String) {
            let level = (glass.commandManager?.batteryLevel.value_ as? NSNumber)?.intValue ?? -1
            log += "\(step) connected=\(glass.isConnected) registered=\(glass.hasRegisteredGlass) connecting=\(glass.connecting) selecting=\(glass.isSelecting) paused=\(glass.isPaused) battery=\(level) portrait=\(glass.portrait != nil) page=\(page) error=\(glass.lastError ?? "-")\n"
            try? log.write(to: file, atomically: true, encoding: .utf8)
        }
        try? await Task.sleep(for: .seconds(2))
        record("starting")
        selectPerson(p.id)
        for _ in 0..<60 {
            if glass.isConnected { break }
            try? await Task.sleep(for: .seconds(1))
            record("waiting")
        }
        guard glass.isConnected else { return }
        glass.commandManager?.requestSystemStatus()
        record("sent")
        try? await Task.sleep(for: .seconds(3))
        record("card")
        try? await Task.sleep(for: .seconds(4))
        record("summary")
    }
}
#endif
