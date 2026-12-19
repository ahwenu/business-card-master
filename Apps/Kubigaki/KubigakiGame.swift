import Combine
import CoreGraphics
import Foundation
import UIKit

/// 首の向きをペン先にして一筆書きし、Claude に何の絵か当てさせる。
/// お題はかけている本人のレンズにだけ出る。周りの人は iPhone のミラーで描く様子を見て笑う。
@MainActor
final class KubigakiGame: ObservableObject {
    enum Phase: Equatable { case title, drawing, guessing, result }

    struct Round: Identifiable {
        let id = UUID()
        let theme: String
        var guesses: [String]
        var comment: String
        var hit: Bool
        var image: CGImage?
    }

    @Published private(set) var phase: Phase = .title
    @Published private(set) var theme = ""
    @Published private(set) var remaining = 60
    @Published private(set) var penDown = true
    @Published private(set) var rounds: [Round] = []
    @Published private(set) var score = 0
    @Published private(set) var picture: CGImage?
    @Published var sensitivity: Double = 4.5     // 1 度あたりの画素
    @Published var invertX = UserDefaults.standard.bool(forKey: "kubi.invertX") {
        didSet { UserDefaults.standard.set(invertX, forKey: "kubi.invertX") }
    }
    @Published var invertY = UserDefaults.standard.bool(forKey: "kubi.invertY") {
        didSet { UserDefaults.standard.set(invertY, forKey: "kubi.invertY") }
    }
    @Published var seconds = 60
    @Published var message = ""

    static let size = 192
    static let themes = ["ねこ", "家", "太陽", "魚", "メガネ", "コーヒーカップ", "傘", "星", "ハート", "木", "車", "雪だるま",
                         "富士山", "おにぎり", "ロケット", "花", "かたつむり", "UFO", "りんご", "うさぎ", "時計", "電球", "ギター", "クジラ"]

    private var strokes: [[CGPoint]] = []
    private var origin: (yaw: Double, pitch: Double)?
    private var cursor = CGPoint(x: size / 2, y: size / 2)
    private var lastSent = Date.distantPast
    private var dirty = false
    private var timer: Timer?
    private var startedAt = Date()
    private var cancellables = Set<AnyCancellable>()
    private let glass = Glass.shared

    init() {
        glass.pose.sink { [weak self] p in self?.pose(p) }.store(in: &cancellables)
        glass.gestures.sink { [weak self] g in self?.gesture(g) }.store(in: &cancellables)
        glass.onConnected = { [weak self] in self?.glass.startImu(); self?.render() }
    }

    func open() { glass.startImu(); render() }

    // MARK: 進行

    func newRound() {
        theme = Self.themes.filter { t in !rounds.suffix(5).contains { $0.theme == t } }.randomElement() ?? "ねこ"
        strokes = [[]]
        origin = nil
        penDown = true
        cursor = CGPoint(x: Self.size / 2, y: Self.size / 2)
        picture = nil
        phase = .drawing
        startedAt = Date()
        remaining = seconds
        message = ""
        glass.showRows(["お題: \(theme)", "", "首を動かして描いてください", "（正面を覚えました）"])
        timer?.invalidate()
        timer = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.tick() }
        }
    }

    private func tick() {
        guard phase == .drawing else { return }
        remaining = max(0, seconds - Int(Date().timeIntervalSince(startedAt)))
        if remaining == 0 { Task { await guess() }; return }
        // 画像は重いので 0.7 秒おきにまとめて送る
        if dirty, Date().timeIntervalSince(lastSent) > 0.7 { sendPicture() }
    }

    func togglePen() {
        penDown.toggle()
        if penDown { strokes.append([cursor]) }
        dirty = true
    }

    func undo() {
        guard phase == .drawing else { return }
        if strokes.count > 1 { strokes.removeLast() } else { strokes = [[]] }
        dirty = true
    }

    // MARK: IMU → ペン

    private func pose(_ p: HeadPose) {
        guard phase == .drawing else { return }
        guard let o = origin else { origin = (p.yaw, p.pitch); return }
        var dy = p.yaw - o.yaw
        if dy > 180 { dy -= 360 }
        if dy < -180 { dy += 360 }
        let dp = p.pitch - o.pitch
        let half = Double(Self.size) / 2
        let x = half + (invertX ? -dy : dy) * sensitivity
        let y = half + (invertY ? dp : -dp) * sensitivity
        let next = CGPoint(x: min(Double(Self.size - 3), max(3, x)), y: min(Double(Self.size - 3), max(3, y)))
        guard hypot(next.x - cursor.x, next.y - cursor.y) > 0.8 else { return }
        cursor = next
        if penDown {
            if strokes.isEmpty { strokes = [[]] }
            strokes[strokes.count - 1].append(next)
        }
        dirty = true
        picture = draw(cursor: true)
    }

    // MARK: 描画

    private func draw(cursor showCursor: Bool) -> CGImage? {
        Pixels.canvas(Self.size, Self.size) { ctx in
            ctx.setStrokeColor(gray: 0.25, alpha: 1)
            ctx.setLineWidth(1)
            ctx.stroke(CGRect(x: 0.5, y: 0.5, width: Double(Self.size - 1), height: Double(Self.size - 1)))
            ctx.setStrokeColor(gray: 1, alpha: 1)
            ctx.setLineWidth(4)
            ctx.setLineCap(.round); ctx.setLineJoin(.round)
            for s in strokes where s.count > 1 {
                ctx.addLines(between: s)
                ctx.strokePath()
            }
            if showCursor {
                ctx.setLineWidth(1.5)
                if penDown {
                    ctx.setFillColor(gray: 1, alpha: 1)
                    ctx.fillEllipse(in: CGRect(x: cursor.x - 4, y: cursor.y - 4, width: 8, height: 8))
                } else {
                    ctx.strokeEllipse(in: CGRect(x: cursor.x - 6, y: cursor.y - 6, width: 12, height: 12))
                }
            }
        }
    }

    private func sendPicture() {
        guard let img = draw(cursor: true) else { return }
        picture = img
        glass.mirrorImage = img
        dirty = false
        lastSent = Date()
        guard let cm = glass.commandManager, glass.isConnected else { return }
        cm.sendCanvasImage(id: 0, x: 8, y: 84, width: Int32(Self.size), height: Int32(Self.size), grayscale: Pixels.gray(img))
        glass.patchRows(["お題: \(theme)  残り\(remaining)秒",
                         penDown ? "ペン: 下ろす（タップで上げる）" : "ペン: 上げ中（タップで下ろす）"])
    }

    // MARK: Claude に当てさせる

    func guess() async {
        guard phase == .drawing else { return }
        timer?.invalidate()
        phase = .guessing
        let img = draw(cursor: false)
        picture = img
        glass.mirrorImage = img
        glass.updateRow(0, "Claude が見ています…")
        glass.updateRow(1, "")
        guard let img, let png = Pixels.pngBase64(img) else { return }
        var round = Round(theme: theme, guesses: [], comment: "", hit: false, image: img)
        do {
            let json = try await Bridge.shared.post("/vision", [
                "png": png,
                "prompt": "これは人が『首の動き』だけで描いた一筆書きの絵（線はガタガタ、途中でつながっている）。何の絵か、確信度の高い順に3つ日本語の単語で当てて。JSON {\"guesses\":[\"\",\"\",\"\"],\"comment\":\"絵への一言ツッコミ（20字以内・やさしく面白く）\"} だけを返す。",
            ], timeout: 150)
            let text = json["text"] as? String ?? ""
            let d = Self.parseJSON(text)
            round.guesses = (d["guesses"] as? [String]) ?? []
            round.comment = d["comment"] as? String ?? ""
        } catch {
            round.comment = error.localizedDescription
        }
        round.hit = round.guesses.prefix(3).contains { Self.same($0, theme) }
        if round.hit { score += round.guesses.first.map { Self.same($0, theme) } == true ? 3 : 1 }
        rounds.insert(round, at: 0)
        phase = .result
        showResult(round)
    }

    private func showResult(_ r: Round) {
        var rows = [r.hit ? "◎ 当たり！ お題: \(r.theme)" : "× はずれ… お題: \(r.theme)"]
        if r.guesses.isEmpty { rows.append("（答えが返りませんでした）") }
        for (i, g) in r.guesses.prefix(3).enumerated() { rows.append("\(i + 1). \(g)") }
        if !r.comment.isEmpty { rows += Glass.wrap("「\(r.comment)」", columns: Glass.columns).prefix(2) }
        while rows.count < 7 { rows.append("") }
        rows.append("得点 \(score)  タップ: 次のお題")
        glass.showRows(rows)
    }

    static func same(_ a: String, _ b: String) -> Bool {
        let x = a.trimmingCharacters(in: .whitespaces), y = b
        return x.contains(y) || y.contains(x) || NameMatcher.similarity(x, y) >= 0.8
    }

    static func parseJSON(_ text: String) -> [String: Any] {
        guard let s = text.firstIndex(of: "{"), let e = text.lastIndex(of: "}"), s < e,
              let data = String(text[s...e]).data(using: .utf8),
              let d = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return [:] }
        return d
    }

    // MARK: 操作

    private func gesture(_ g: GlassGesture) {
        switch (phase, g) {
        case (.title, _), (.result, .tap): newRound()
        case (.drawing, .tap): togglePen()
        case (.drawing, .double): Task { await guess() }
        case (.drawing, .hold): undo()
        case (.result, .hold): phase = .title; render()
        default: break
        }
    }

    func render() {
        switch phase {
        case .title:
            glass.mirrorImage = nil
            glass.showRows(["✎ くびがき", "", "首をペンにして描く一筆書き", "お題はあなたのレンズにだけ", "Claude が何の絵か当てます", "",
                            "タップ: ペン上げ下げ / ダブル: 完成", "タップでスタート  得点 \(score)"])
        case .result:
            if let r = rounds.first { showResult(r) }
        case .drawing:
            glass.showRows(["お題: \(theme)", ""])
            sendPicture()
        default: break
        }
    }
}
