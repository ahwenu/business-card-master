import Combine
import Foundation
import UIKit

/// 周りの会話を、選んだ世界観の台詞に Claude が吹き替えてレンズに出す。
/// 自分の動き（うなずき・見回す・じっとする）や声は、ナレーションになる。
@MainActor
final class BoukenEngine: ObservableObject {
    struct Style: Identifiable, Hashable {
        let id: String
        let title: String
        let me: String
        let others: String
        let instruction: String
    }

    struct Line: Identifiable {
        let id = UUID()
        let original: String
        var speaker: String
        var text: String
        var isNarration: Bool
        var pending: Bool
    }

    static let styles: [Style] = [
        Style(id: "rpg", title: "ドット絵 RPG", me: "ゆうしゃ", others: "むらびと",
              instruction: "昔のファミコン RPG の台詞。ひらがな多め、語尾は「〜じゃ」「〜ですぞ」など。話し手は 村人・商人・王様・旅の僧 などから内容に合う役を選ぶ"),
        Style(id: "jidai", title: "時代劇", me: "若様", others: "町人",
              instruction: "江戸の時代劇の台詞。「〜でござる」「かたじけない」など。話し手は 町人・お奉行・浪人・茶屋の娘 などから合う役を選ぶ"),
        Style(id: "jikkyo", title: "スポーツ実況", me: "選手", others: "解説",
              instruction: "熱いスポーツ実況アナウンサーが、今の発言を実況する一言。話し手は 実況・解説・審判 のどれか"),
        Style(id: "shitsuji", title: "執事とお嬢様", me: "お嬢様", others: "執事",
              instruction: "上品な執事がお嬢様に伝える口調に言い換える。話し手は 執事・メイド・ばあや のどれか"),
        Style(id: "sf", title: "宇宙船ブリッジ", me: "艦長", others: "通信士",
              instruction: "SF 宇宙船のブリッジの報告口調。話し手は 通信士・航海士・AI のどれか"),
    ]

    @Published var style: Style = BoukenEngine.styles[0]
    @Published private(set) var lines: [Line] = []
    @Published private(set) var running = false
    @Published private(set) var hp = 52
    @Published private(set) var level = 3
    @Published private(set) var exp = 0
    @Published var narrate = true
    @Published var note = ""

    let listener = Listener()
    private let glass = Glass.shared
    private var queue: [(UUID, String, Bool)] = []
    private var working = false
    private var utteranceLoud = 0.0
    private var yawHistory: [(Date, Double)] = []
    private var pitchHistory: [(Date, Double)] = []
    private var lastMove = Date()
    private var lastNarration = Date()
    private var levelBase = 0.05
    private var levels: [Double] = []
    private var timer: Timer?
    private var cancellables = Set<AnyCancellable>()

    init() {
        listener.silenceSeconds = 1.0
        listener.onCommit = { [weak self] t in self?.heard(t) }
        listener.onLevel = { [weak self] v in self?.voice(v) }
        glass.pose.sink { [weak self] p in self?.pose(p) }.store(in: &cancellables)
        glass.gestures.sink { [weak self] g in self?.gesture(g) }.store(in: &cancellables)
        glass.onConnected = { [weak self] in self?.glass.startImu(); self?.render() }
    }

    func start() async {
        await listener.start()
        guard listener.isRunning else { return }
        glass.startImu()
        running = true
        UIApplication.shared.isIdleTimerDisabled = true
        lastMove = Date(); lastNarration = Date()
        narration("\(style.me)は たびだちの じゅんびを ととのえた。")
        timer?.invalidate()
        timer = Timer.scheduledTimer(withTimeInterval: 5, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.idleCheck() }
        }
    }

    func stop() {
        listener.stop()
        running = false
        timer?.invalidate()
        UIApplication.shared.isIdleTimerDisabled = false
    }

    // MARK: 声

    private func voice(_ v: Double) {
        levels.append(v)
        if levels.count > 400 { levels.removeFirst(100) }
        // 静かなときの音の大きさ（下から 30%）を基準にする
        if levels.count % 50 == 0 {
            let s = levels.sorted()
            levelBase = max(0.02, s[Int(Double(s.count) * 0.3)])
        }
        utteranceLoud = max(utteranceLoud, v)
    }

    private func heard(_ text: String) {
        // グラスのマイクは本人の声が大きく入る。大きければ自分の発言とみなす
        let mine = listener.source == .glass && utteranceLoud > levelBase * 6
        utteranceLoud = 0
        let id = UUID()
        let line = Line(original: text, speaker: mine ? style.me : style.others, text: text, isNarration: false, pending: true)
        lines.insert(line, at: 0)
        if lines.count > 80 { lines.removeLast() }
        pendingIDs[id] = line.id
        queue.append((id, text, mine))
        Task { await work() }
        if mine { gainExp(2) }
    }

    private var pendingIDs: [UUID: UUID] = [:]

    private func work() async {
        guard !working else { return }
        working = true
        defer { working = false }
        while !queue.isEmpty {
            let (qid, text, mine) = queue.removeFirst()
            // 溜まりすぎたら古いものは吹き替えずに出す
            if queue.count > 3 { finish(qid, speaker: mine ? style.me : style.others, text: text); continue }
            do {
                let obj = try await Bridge.shared.askJSON(
                    "スマートグラスの字幕を吹き替える。世界観: \(style.instruction)\n" +
                    (mine ? "話し手は主人公（\(style.me)）本人。\n" : "") +
                    "元の発言（音声認識・誤変換あり）: \(text)\n" +
                    "意味は変えずに世界観の台詞へ。全角40字以内。JSON {\"speaker\":\"役名\",\"line\":\"台詞\"} だけ。",
                    system: "JSON だけを返す。", fast: true)
                let d = obj as? [String: Any] ?? [:]
                finish(qid, speaker: mine ? style.me : (d["speaker"] as? String ?? style.others), text: d["line"] as? String ?? text)
                note = ""
            } catch {
                note = error.localizedDescription
                finish(qid, speaker: mine ? style.me : style.others, text: text)
            }
        }
    }

    private func finish(_ qid: UUID, speaker: String, text: String) {
        guard let lid = pendingIDs.removeValue(forKey: qid), let i = lines.firstIndex(where: { $0.id == lid }) else { return }
        lines[i].speaker = speaker
        lines[i].text = text
        lines[i].pending = false
        showWindow(lines[i])
    }

    // MARK: 動き → ナレーション

    private func pose(_ p: HeadPose) {
        guard running, narrate else { return }
        let now = Date()
        if p.spin > 25 { lastMove = now }
        pitchHistory.append((now, p.pitch)); yawHistory.append((now, p.yaw))
        pitchHistory.removeAll { now.timeIntervalSince($0.0) > 1.2 }
        yawHistory.removeAll { now.timeIntervalSince($0.0) > 1.5 }
        guard now.timeIntervalSince(lastNarration) > 12 else { return }
        let pitches = pitchHistory.map(\.1), yaws = yawHistory.map(\.1)
        if let mx = pitches.max(), let mn = pitches.min(), mx - mn > 14, p.spin < 200 {
            narration(["\(style.me)は ふかく うなずいた！ こうかんどが 1 あがった。",
                       "\(style.me)は うなずいた。 あいては きぶんが よさそうだ。"].randomElement()!)
            gainExp(3)
        } else if let mx = yaws.max(), let mn = yaws.min(), mx - mn > 50 {
            narration("\(style.me)は あたりを みまわした。 しかし なにも みつからなかった。")
        }
    }

    private func idleCheck() {
        guard running, narrate else { return }
        let now = Date()
        if now.timeIntervalSince(lastMove) > 40, now.timeIntervalSince(lastNarration) > 40 {
            narration("\(style.me)は じっと している… MPが 3 かいふくした。")
        } else if now.timeIntervalSince(lastNarration) > 90 {
            let events = ["まものの けはいは ない。", "どこからか コーヒーの かおりが する。", "\(style.me)の おなかが なった。",
                          "かいぎしつの ぬしが こちらを みている。"]
            narration(events.randomElement()!)
        }
    }

    private func narration(_ text: String) {
        lastNarration = Date()
        let l = Line(original: "", speaker: "", text: text, isNarration: true, pending: false)
        lines.insert(l, at: 0)
        showWindow(l)
    }

    private func gainExp(_ n: Int) {
        exp += n
        if exp >= level * 10 {
            exp = 0
            level += 1
            hp += 7
            narration("\(style.me)の レベルが \(level) に あがった！")
        }
    }

    // MARK: 表示

    private func showWindow(_ l: Line) {
        var rows = ["Lv\(level)  HP \(hp)  E\(exp)"]
        rows.append("┏━━━━━━━━━━━━━┓")
        if !l.isNarration { rows.append("  \(l.speaker)「") }
        rows += Glass.wrap(l.text, columns: Glass.columns - 2).prefix(l.isNarration ? 4 : 3).map { "  " + $0 }
        while rows.count < 6 { rows.append("") }
        rows.append("┗━━━━━━━━━━━━━┛")
        rows.append(l.isNarration ? "" : "　　　　　　　　　　▼")
        glass.showRows(rows)
    }

    func render() {
        if let l = lines.first { showWindow(l) } else {
            glass.showRows(["⚔ ぼうけん字幕", "", "まわりの会話が", "\(style.title) の台詞になります", "", "タップ: 世界観を変える", "長押し: 前の台詞"])
        }
    }

    private var back = 0

    private func gesture(_ g: GlassGesture) {
        switch g {
        case .tap:
            let i = (Self.styles.firstIndex(of: style) ?? 0) + 1
            style = Self.styles[i % Self.styles.count]
            narration("せかいが \(style.title) に かわった！")
        case .hold:
            let spoken = lines.filter { !$0.isNarration && !$0.pending }
            guard !spoken.isEmpty else { return }
            back = (back + 1) % spoken.count
            showWindow(spoken[back])
        case .double:
            if running { stop() } else { Task { await start() } }
        }
    }
}
