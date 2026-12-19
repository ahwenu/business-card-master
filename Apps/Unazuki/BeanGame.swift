import Combine
import CoreGraphics
import Foundation
import SaberaAppSDK
import UIKit

/// 首を左右に振ってカップを動かし、落ちてくる珈琲豆を受け止める。石に当たるとライフが減る。
/// うなずくとスタート。グラスの IMU（ヨー・ピッチ）で操作する。
@MainActor
final class BeanGame: ObservableObject {
    enum Phase: Equatable { case title, calibrating, playing, over }
    enum Kind { case bean, stone, gold }
    struct Drop { var lane: Int; var row: Int; var kind: Kind }

    static let lanes = 3
    static let rows = 6
    static let roundSeconds = 45

    @Published private(set) var phase: Phase = .title
    @Published private(set) var score = 0
    @Published private(set) var lives = 3
    @Published private(set) var lane = 1
    @Published private(set) var remaining = roundSeconds
    @Published private(set) var best = UserDefaults.standard.integer(forKey: "game.best")
    @Published private(set) var yawOffset: Double = 0
    @Published var invert = UserDefaults.standard.bool(forKey: "game.invert") {
        didSet { UserDefaults.standard.set(invert, forKey: "game.invert") }
    }
    @Published var smooth = false
    @Published var sensitivity: Double = 10

    private var drops: [Drop] = []
    private var timer: Timer?
    private var startedAt = Date()
    private var tickCount = 0
    private var centerYaw: Double?
    private var calib: [Double] = []
    private var lastPitch: [Double] = []
    private var flash = ""
    private var cancellables = Set<AnyCancellable>()
    private let glass = Glass.shared
    private var animating = false

    static let frameW = 128, frameH = 96

    init() {
        glass.pose.sink { [weak self] p in self?.pose(p) }.store(in: &cancellables)
        glass.gestures.sink { [weak self] g in self?.gesture(g) }.store(in: &cancellables)
        glass.onConnected = { [weak self] in
            guard let self else { return }
            self.glass.startImu()
            if self.phase == .playing { self.prepareCanvas() }
            self.render()
        }
    }

    // MARK: 操作

    func open() {
        glass.startImu()
        phase = .title
        render()
    }

    func startRound() {
        phase = .calibrating
        calib = []
        centerYaw = nil
        render()
        // 0.8 秒ぶんの向きを平均して正面とする（IMU が来ないときは 0）
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { [weak self] in
            guard let self else { return }
            self.centerYaw = self.calib.isEmpty ? 0 : self.calib.reduce(0, +) / Double(self.calib.count)
            self.begin()
        }
    }

    private func begin() {
        score = 0; lives = 3; lane = 1; drops = []; tickCount = 0
        remaining = Self.roundSeconds
        startedAt = Date()
        phase = .playing
        prepareCanvas()
        scheduleTick()
    }

    private func prepareCanvas() {
        animating = false
        glass.showRows(["豆 \(score)"] + Self.textField(drops: drops, lane: lane).map { smooth ? "" : $0 })
        if smooth, let cm = glass.commandManager, glass.isConnected {
            cm.startCanvasAnimation(x: Int32((576 - Self.frameW) / 2), y: 96, width: Int32(Self.frameW), height: Int32(Self.frameH), intervalMs: 150)
            animating = true
        }
    }

    private func scheduleTick() {
        timer?.invalidate()
        // だんだん速くなる。文字表示は通信が追いつくよう遅めに止める
        let progress = Double(Self.roundSeconds - remaining) / Double(Self.roundSeconds)
        let interval = max(smooth ? 0.3 : 0.38, 0.6 - 0.25 * progress)
        timer = Timer.scheduledTimer(withTimeInterval: interval, repeats: false) { [weak self] _ in
            Task { @MainActor in self?.tick() }
        }
    }

    private func tick() {
        guard phase == .playing else { return }
        tickCount += 1
        remaining = max(0, Self.roundSeconds - Int(Date().timeIntervalSince(startedAt)))
        flash = ""
        // 落とす
        for i in drops.indices { drops[i].row += 1 }
        for d in drops where d.row == Self.rows - 1 {
            if d.lane == lane {
                switch d.kind {
                case .bean: score += 1; flash = "+1"
                case .gold: score += 5; flash = "+5 ★"
                case .stone: lives -= 1; flash = "いたっ"
                }
            }
        }
        drops.removeAll { $0.row >= Self.rows - 1 }
        // 出す（同じ列に重ならないように）
        if tickCount % 2 == 0 || Double.random(in: 0...1) < 0.35 {
            let l = Int.random(in: 0..<Self.lanes)
            let r = Double.random(in: 0...1)
            let stoneRate = 0.25 + 0.2 * Double(Self.roundSeconds - remaining) / Double(Self.roundSeconds)
            let kind: Kind = r < 0.06 ? .gold : (r < 0.06 + stoneRate ? .stone : .bean)
            if !drops.contains(where: { $0.lane == l && $0.row == 0 }) { drops.append(Drop(lane: l, row: 0, kind: kind)) }
        }
        if lives <= 0 || remaining <= 0 { finish(); return }
        render()
        scheduleTick()
    }

    private func finish() {
        timer?.invalidate()
        phase = .over
        if animating { glass.commandManager?.stopCanvasAnimation(); animating = false }
        if score > best { best = score; UserDefaults.standard.set(score, forKey: "game.best") }
        render()
    }

    func move(_ delta: Int) {
        lane = min(Self.lanes - 1, max(0, lane + delta))
        if phase == .playing { render() }
    }

    // MARK: IMU

    private func pose(_ p: HeadPose) {
        if phase == .calibrating { calib.append(p.yaw); return }
        // うなずき（下を向いて戻る）でスタート
        lastPitch.append(p.pitch)
        if lastPitch.count > 12 { lastPitch.removeFirst() }
        if phase == .title || phase == .over, let mx = lastPitch.max(), let mn = lastPitch.min(), mx - mn > 18 {
            lastPitch = []
            startRound()
            return
        }
        guard phase == .playing, let center = centerYaw else { return }
        var d = p.yaw - center
        if d > 180 { d -= 360 }
        if d < -180 { d += 360 }
        if invert { d = -d }
        yawOffset = d
        let newLane = d < -sensitivity ? 0 : (d > sensitivity ? 2 : 1)
        if newLane != lane { lane = newLane; render() }
    }

    private func gesture(_ g: GlassGesture) {
        switch (phase, g) {
        case (.title, _), (.over, _): startRound()
        case (.playing, .hold): finish()
        default: break
        }
    }

    // MARK: 描画

    func render() {
        switch phase {
        case .title:
            glass.mirrorImage = nil
            glass.showRows(["☕ くびふりラン", "", "首を左右に振ってカップを動かし", "落ちてくる珈琲豆をキャッチ", "▲ 石はよける  ★ 金の豆は+5", "", "うなずくか タップでスタート", "ベスト \(best) 粒"])
        case .calibrating:
            glass.showRows(["", "", "  正面を向いてください…"])
        case .playing:
            let header = "豆 \(score)  " + String(repeating: "♥", count: max(0, lives)) + "  残り\(remaining)秒 \(flash)"
            if animating, let img = Self.frame(drops: drops, lane: lane), let cm = glass.commandManager {
                glass.mirrorImage = img
                glass.patchRows([header])
                cm.sendCanvasAnimationFrame(width: Int32(Self.frameW), height: Int32(Self.frameH), grayscale: Self.grayscale(img))
            } else {
                glass.mirrorImage = nil
                glass.patchRows([header] + Self.textField(drops: drops, lane: lane))
            }
        case .over:
            glass.mirrorImage = nil
            let rank = score >= 40 ? "バリスタ級" : (score >= 25 ? "常連さん" : (score >= 10 ? "見習い" : "またどうぞ"))
            glass.showRows(["GAME OVER", "", "キャッチした豆: \(score) 粒", "称号: \(rank)", "ベスト: \(best) 粒", "", "うなずくか タップでもう一回"])
        }
    }

    /// 文字だけで描く盤面（6 行）
    static func textField(drops: [Drop], lane: Int) -> [String] {
        var out: [String] = []
        for r in 0..<(rows - 1) {
            var line = "｜"
            for l in 0..<lanes {
                let d = drops.first { $0.lane == l && $0.row == r }
                let sym: String = {
                    switch d?.kind {
                    case .bean: return "●"
                    case .stone: return "▲"
                    case .gold: return "★"
                    case nil: return "　"
                    }
                }()
                line += "　" + sym + "　｜"
            }
            out.append(line)
        }
        var cup = "｜"
        for l in 0..<lanes { cup += (l == lane ? "　凵　" : "　　　") + "｜" }
        out.append(cup)
        return out
    }

    /// 128×96 のグレースケール画像（なめらか表示とミラー用）
    static func frame(drops: [Drop], lane: Int) -> CGImage? {
        let w = frameW, h = frameH
        guard let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w,
                                  space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return nil }
        ctx.setFillColor(gray: 0, alpha: 1)
        ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))
        // y を上から数えるため反転
        ctx.translateBy(x: 0, y: CGFloat(h)); ctx.scaleBy(x: 1, y: -1)
        let laneW = CGFloat(w) / CGFloat(lanes)
        ctx.setStrokeColor(gray: 0.35, alpha: 1)
        ctx.setLineWidth(1)
        for l in 1..<lanes {
            ctx.move(to: CGPoint(x: laneW * CGFloat(l), y: 0)); ctx.addLine(to: CGPoint(x: laneW * CGFloat(l), y: CGFloat(h)))
        }
        ctx.strokePath()
        let rowH = CGFloat(h) / CGFloat(rows)
        for d in drops {
            let cx = laneW * (CGFloat(d.lane) + 0.5), cy = rowH * (CGFloat(d.row) + 0.5)
            ctx.setFillColor(gray: 1, alpha: 1)
            switch d.kind {
            case .bean:
                ctx.fillEllipse(in: CGRect(x: cx - 6, y: cy - 4, width: 12, height: 8))
                ctx.setStrokeColor(gray: 0, alpha: 1); ctx.setLineWidth(1.5)
                ctx.move(to: CGPoint(x: cx - 4, y: cy)); ctx.addLine(to: CGPoint(x: cx + 4, y: cy)); ctx.strokePath()
            case .stone:
                ctx.move(to: CGPoint(x: cx, y: cy - 6)); ctx.addLine(to: CGPoint(x: cx + 7, y: cy + 6)); ctx.addLine(to: CGPoint(x: cx - 7, y: cy + 6))
                ctx.closePath(); ctx.setFillColor(gray: 0.55, alpha: 1); ctx.fillPath()
            case .gold:
                ctx.fillEllipse(in: CGRect(x: cx - 7, y: cy - 7, width: 14, height: 14))
            }
        }
        // カップ
        let cx = laneW * (CGFloat(lane) + 0.5), top = CGFloat(h) - rowH + 2
        ctx.setFillColor(gray: 1, alpha: 1)
        ctx.fill(CGRect(x: cx - 12, y: top, width: 24, height: rowH - 4))
        ctx.setFillColor(gray: 0, alpha: 1)
        ctx.fill(CGRect(x: cx - 9, y: top, width: 18, height: rowH - 8))
        ctx.setStrokeColor(gray: 1, alpha: 1); ctx.setLineWidth(2)
        ctx.strokeEllipse(in: CGRect(x: cx + 10, y: top + 3, width: 7, height: 7))
        return ctx.makeImage()
    }

    static func grayscale(_ img: CGImage) -> KotlinByteArray {
        let w = img.width, h = img.height
        var bytes = [UInt8](repeating: 0, count: w * h)
        if let ctx = CGContext(data: &bytes, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w,
                               space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue) {
            ctx.draw(img, in: CGRect(x: 0, y: 0, width: w, height: h))
        }
        return KotlinByteArray.from(bytes)
    }
}
