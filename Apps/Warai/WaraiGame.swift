import AudioToolbox
import Combine
import Foundation
import UIKit

/// 笑ってはいけないメガネ。レンズにだけ Claude のネタが次々に出る。
/// 頭が小刻みに揺れる（IMU）か、吹き出す声（グラスのマイク）を拾うとアウト。周りの人は iPhone で仕掛ける。
@MainActor
final class WaraiGame: ObservableObject {
    enum Phase: Equatable { case title, loading, calibrating, playing, out }

    @Published private(set) var phase: Phase = .title
    @Published private(set) var current = ""
    @Published private(set) var danger: Double = 0      // 0〜1。1 でアウト
    @Published private(set) var survived = 0
    @Published private(set) var best = UserDefaults.standard.integer(forKey: "warai.best")
    @Published private(set) var shown: [String] = []
    @Published var genre = "ダジャレとシュールな一言"
    @Published var interval: Double = 7
    @Published var strictness: Double = 0.5            // 0 ゆるい 〜 1 きびしい
    @Published var useMic = true
    @Published var note = ""

    let listener = Listener()
    private var queue: [String] = []
    private var custom: [String] = []
    private var startedAt = Date()
    private var lastJoke = Date()
    private var timer: Timer?
    private var baseSpin: [Double] = []
    private var baseLevel: [Double] = []
    private var spinBase = 20.0, levelBase = 0.05
    private var lastYaw: Double?
    private var cancellables = Set<AnyCancellable>()
    private let glass = Glass.shared

    static let genres = ["ダジャレとシュールな一言", "謎の業務連絡", "架空のことわざ", "ありえない豆知識", "会場あるある（ハッカソン）"]

    static let fallback = [
        "布団が吹っ飛んだ（3回目）", "本日の会議は、会議をしない会議です", "【速報】ペンギン、ついに経理部へ",
        "メガネを探しているメガネの人", "猫の手も借りたい。猫の都合は聞いていない", "電池が切れたので電池を買いに行く電池",
        "社長がWi-Fiのパスワードを歌い始めました", "このメッセージは3秒後に照れます", "鯖江の眼鏡、眼鏡をかける",
        "お客様の中に、カレーの分かる方は", "ただいま、心の電波が圏外です", "締め切りが、こちらを見ています",
    ]

    init() {
        glass.pose.sink { [weak self] p in self?.pose(p) }.store(in: &cancellables)
        glass.gestures.sink { [weak self] g in self?.gesture(g) }.store(in: &cancellables)
        glass.onConnected = { [weak self] in self?.glass.startImu(); self?.render() }
        listener.onLevel = { [weak self] v in self?.voice(v) }
    }

    func open() { glass.startImu(); render() }

    /// 仕掛け人が iPhone から差し込むネタ（次に出る）
    func inject(_ text: String) {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty else { return }
        custom.append(t)
        if phase == .playing, Date().timeIntervalSince(lastJoke) > 2 { nextJoke() }
    }

    // MARK: 進行

    func start() async {
        phase = .loading
        glass.showRows(["", "ネタを仕込んでいます…"])
        await refill()
        phase = .calibrating
        baseSpin = []; baseLevel = []
        glass.showRows(["", "", "  真顔でお待ちください…", "", "  （3 秒）"])
        if useMic, !listener.isRunning { await listener.start() }
        try? await Task.sleep(for: .seconds(3))
        spinBase = max(12, percentile(baseSpin, 0.9))
        levelBase = max(0.03, percentile(baseLevel, 0.9))
        danger = 0
        shown = []
        startedAt = Date()
        phase = .playing
        nextJoke()
        timer?.invalidate()
        timer = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.tick() }
        }
    }

    private func refill() async {
        let recent = shown.suffix(20).joined(separator: " / ")
        do {
            let obj = try await Bridge.shared.askJSON(
                "「笑ってはいけない」ゲーム用に、スマートグラスに1つずつ表示するネタを12個。ジャンル: \(genre)。" +
                "1つ全角24字以内。だんだん強くなる順。下品・差別・実在人物いじりは禁止。前に出たもの（\(recent)）とかぶらない。JSON 配列だけ。",
                system: "JSON 配列だけを返す。", fast: true)
            let list = (obj as? [Any] ?? []).compactMap { $0 as? String }.filter { !$0.isEmpty }
            queue += list.isEmpty ? Self.fallback.shuffled() : list
            note = list.isEmpty ? "Claude のネタが空だったので手持ちのネタで" : ""
        } catch {
            queue += Self.fallback.shuffled()
            note = "Mac につながらないので手持ちのネタで遊びます"
        }
    }

    private func nextJoke() {
        lastJoke = Date()
        let joke: String
        if !custom.isEmpty { joke = "📣 " + custom.removeFirst() }
        else if !queue.isEmpty { joke = queue.removeFirst() }
        else { joke = Self.fallback.randomElement()!; Task { await refill() } }
        if queue.count == 3 { Task { await refill() } }
        current = joke
        shown.append(joke)
        render()
    }

    private func tick() {
        guard phase == .playing else { return }
        survived = Int(Date().timeIntervalSince(startedAt))
        danger = max(0, danger - 0.015)   // 落ち着けば下がる
        if Date().timeIntervalSince(lastJoke) > interval { nextJoke() } else { glass.updateRow(0, header) }
        if danger >= 1 { out() }
    }

    private func out() {
        timer?.invalidate()
        phase = .out
        if survived > best { best = survived; UserDefaults.standard.set(best, forKey: "warai.best") }
        AudioServicesPlaySystemSound(1521)
        UINotificationFeedbackGenerator().notificationOccurred(.error)
        render()
    }

    func stop() {
        timer?.invalidate()
        listener.stop()
        phase = .title
        render()
    }

    // MARK: 検出

    private func pose(_ p: HeadPose) {
        if phase == .calibrating { baseSpin.append(p.spin); return }
        guard phase == .playing else { return }
        // 笑うと頭が小刻みに揺れる。基準より大きい回転が続くほど危険度が上がる
        let thr = spinBase * (2.6 - 1.4 * strictness)
        if p.spin > thr { danger += 0.035 * min(3, p.spin / thr) }
    }

    private func voice(_ v: Double) {
        if phase == .calibrating { baseLevel.append(v); return }
        guard phase == .playing, useMic else { return }
        let thr = levelBase * (4.0 - 2.0 * strictness)
        if v > thr { danger += 0.05 * min(3, v / thr) }
    }

    private func percentile(_ xs: [Double], _ q: Double) -> Double {
        guard !xs.isEmpty else { return 0 }
        let s = xs.sorted()
        return s[min(s.count - 1, Int(Double(s.count) * q))]
    }

    // MARK: 表示

    private var header: String {
        let bars = Int((min(1, danger) * 6).rounded())
        return "生存 \(survived)秒  " + String(repeating: "■", count: bars) + String(repeating: "□", count: 6 - bars)
    }

    func render() {
        switch phase {
        case .title:
            glass.showRows(["😐 笑ってはいけないメガネ", "", "レンズにネタが出続けます", "頭が揺れたり吹き出したらアウト",
                            "まわりの人は iPhone から", "ネタを差し込めます", "", "タップでスタート  ベスト \(best)秒"])
        case .playing:
            let body = Glass.wrap(current, columns: Glass.columns - 1).prefix(4)
            var rows = [header, ""]
            rows += body.map { "  " + $0 }
            glass.showRows(rows)
        case .out:
            glass.showRows(["", "  ＿人人人人人＿", "  ＞　アウト　＜", "  ￣Y^Y^Y^Y^Y￣", "", "  生存 \(survived) 秒（ベスト \(best)秒）",
                            "  敗因: \(shown.last.map { String($0.prefix(12)) } ?? "")", "  タップでもう一回"])
        default: break
        }
    }

    private func gesture(_ g: GlassGesture) {
        switch (phase, g) {
        case (.title, _), (.out, .tap): Task { await start() }
        case (.playing, .hold): stop()
        default: break
        }
    }
}
