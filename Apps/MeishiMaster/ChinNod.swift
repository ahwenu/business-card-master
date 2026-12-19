import Combine
import Foundation

/// 「顎を引いて元に戻す」動き（グラスの IMU）を見つける。ページ送りに使う。
/// 頭の上下の角度（pitch）が、ふだんの向きから一定以上動き、短い時間で戻ったら 1 回とみなす。
/// グラスによって上下の符号が違うので、向きは「どちらでも」か、設定で選べる。
@MainActor
final class ChinNod: ObservableObject {
    enum Direction: String, CaseIterable, Identifiable {
        case any = "上下どちらでも", minus = "角度が減る向き", plus = "角度が増える向き"
        var id: String { rawValue }
    }

    @Published var enabled = UserDefaults.standard.object(forKey: "ohisashi.nod.enabled") as? Bool ?? true {
        didSet { UserDefaults.standard.set(enabled, forKey: "ohisashi.nod.enabled"); sync() }
    }
    @Published var direction = Direction(rawValue: UserDefaults.standard.string(forKey: "ohisashi.nod.direction") ?? "") ?? .any {
        didSet { UserDefaults.standard.set(direction.rawValue, forKey: "ohisashi.nod.direction") }
    }
    /// 反応する角度（度）
    @Published var threshold = UserDefaults.standard.object(forKey: "ohisashi.nod.threshold") as? Double ?? 14 {
        didSet { UserDefaults.standard.set(threshold, forKey: "ohisashi.nod.threshold") }
    }
    /// 左を向いて正面に戻す → 一つ前の画面
    @Published var lookBackEnabled = UserDefaults.standard.object(forKey: "ohisashi.look.enabled") as? Bool ?? true {
        didSet { UserDefaults.standard.set(lookBackEnabled, forKey: "ohisashi.look.enabled"); sync() }
    }
    /// グラスによって左右の符号が逆なので、合わなければ反対にする
    @Published var invertYaw = UserDefaults.standard.bool(forKey: "ohisashi.look.invert") {
        didSet { UserDefaults.standard.set(invertYaw, forKey: "ohisashi.look.invert") }
    }
    /// 左を向いたとみなす角度（度）
    @Published var lookThreshold = UserDefaults.standard.object(forKey: "ohisashi.look.threshold") as? Double ?? 25 {
        didSet { UserDefaults.standard.set(lookThreshold, forKey: "ohisashi.look.threshold") }
    }
    @Published private(set) var lastLookBack: Date?

    /// 候補えらび中。上下左右に少し傾ける → その向きの候補（次の候補はグラスのタップ）
    enum Flick: String { case up = "上", down = "下", left = "左", right = "右", holdDown = "下に傾けたまま" }
    var choosing = false { didSet { if choosing != oldValue { chooseBase = nil; flickStart = nil; needsCenter = false; flickPeak = 0 } } }
    var onFlick: ((Flick) -> Void)?
    @Published private(set) var lastFlick: Flick?
    private var chooseBase: (pitch: Double, yaw: Double)?
    private var flickStart: (dir: Flick, at: Date, held: Bool)?
    private var needsCenter = false
    private var chooseReadyAt = Date.distantPast
    /// ふだんの頭の向き。頭が止まっている間だけゆっくり追いかける（候補えらびの正面に使う）
    private var rest: (pitch: Double, yaw: Double, at: Date)?
    /// 頭が止まり始めた時刻（候補が出た直後、頭が止まってから数え始める）
    private var stillSince: Date?
    /// 候補の向きを決めかけているときの、その向きへの傾き（度）。戻り始めたら取り消す
    private var flickPeak: Double = 0
    /// 候補えらびで上下を反対にする（グラスによって角度の向きが逆のため）
    @Published var invertPitch = UserDefaults.standard.bool(forKey: "ohisashi.pick.invertPitch") {
        didSet { UserDefaults.standard.set(invertPitch, forKey: "ohisashi.pick.invertPitch") }
    }
    /// 候補えらび中の、正面からの上下のずれ（度、上がプラス）。設定画面で向きを確かめる用
    @Published private(set) var pickPitch: Double = 0
    /// 正面からの左右のずれ（度、左がマイナス）
    @Published private(set) var yawDeviation: Double = 0
    var onLookBack: (() -> Void)?
    private var yawBase: Double?
    private var lookStart: Date?

    /// 最後に反応した時刻（画面で確かめる用）
    @Published private(set) var lastNod: Date?
    /// 最後に見えた、ふだんの向きからのずれ（度）
    @Published private(set) var deviation: Double = 0

    var onNod: (() -> Void)?

    private let glass = Glass.shared
    private var cancellables = Set<AnyCancellable>()
    private var baseline: (pitch: Double, yaw: Double)?
    private var dipStart: Date?
    private var dipSign: Double = 0
    private var dipYaw: Double = 0
    private var cooldownUntil = Date.distantPast
    private var lastPoseAt = Date.distantPast

    init() {
        glass.pose.sink { [weak self] p in self?.update(p) }.store(in: &cancellables)
        glass.$isConnected.sink { [weak self] connected in
            // 接続直後はコマンドが通らないことがあるので少し待つ
            guard connected else { return }
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) { self?.sync() }
        }.store(in: &cancellables)
    }

    func sync() {
        guard glass.isConnected else { return }
        if enabled || lookBackEnabled { glass.startImu() } else { glass.stopImu() }
        baseline = nil
        yawBase = nil
        lookStart = nil
        dipStart = nil
    }

    /// 候補えらびで反応する角度（度）。少し傾けただけで決まるよう、ページ送りより小さい
    @Published var pickThreshold = UserDefaults.standard.object(forKey: "ohisashi.pick.threshold") as? Double ?? 7 {
        didSet { UserDefaults.standard.set(pickThreshold, forKey: "ohisashi.pick.threshold") }
    }

    /// 候補えらび。正面から少し傾けた時点で、その向きの候補に決める（戻すのを待たない）。
    /// 揺れで誤って決まらないよう、同じ向きに 0.1 秒傾いたままなら 1 回。決めたあとは正面に戻るまで次は出さない。
    /// 頭が止まっている（角速度が小さい）間だけ、ふだんの向きを追いかける
    private func trackRest(_ p: HeadPose, _ now: Date) {
        let still = p.spin < 25
        if still { if stillSince == nil { stillSince = now } } else { stillSince = nil }
        guard still, !(choosing && flickStart != nil) else { return }
        if let r = rest, now.timeIntervalSince(r.at) < 2 {
            rest = (r.pitch + Self.angle(p.pitch, r.pitch) * 0.08, r.yaw + Self.angle(p.yaw, r.yaw) * 0.08, now)
        } else {
            rest = (p.pitch, p.yaw, now)
        }
    }

    /// 顎を引く向き（下）の符号。設定で「角度が増える向き」なら +、それ以外は -。「上下を反対にする」で入れ替える
    private var downSign: Double {
        let base: Double = direction == .plus ? 1 : -1
        return invertPitch ? -base : base
    }

    /// 候補えらび。正面から少し傾けた時点で、その向きの候補に決める（戻すのを待たない）。
    /// ・正面は「頭が止まっていたときの向き」。候補が出た瞬間の向きは使わない（名前を言いながら上を向いていると、戻しただけで「下」になるため）
    /// ・頭が 0.25 秒止まってから数え始める
    /// ・同じ向きに 0.12 秒、戻らずに傾き続けたら 1 回。途中で戻り始めたり逆向きになったら取り消す
    /// ・決めたあとは正面に戻るまで次は出さない
    private func updateChoose(_ p: HeadPose, _ now: Date) {
        guard let base = chooseBase else {
            if let r = rest, now.timeIntervalSince(r.at) < 1.5 {
                chooseBase = (r.pitch, r.yaw)
            } else if p.spin < 25 {
                chooseBase = (p.pitch, p.yaw)
            } else {
                return   // 頭が動いている間は正面を決めない
            }
            chooseReadyAt = now.addingTimeInterval(0.35)   // 候補が出た直後の動きは数えない
            return
        }
        let dp = Self.angle(p.pitch, base.pitch)
        let rawYaw = Self.angle(p.yaw, base.yaw)
        let dy = invertYaw ? -rawYaw : rawYaw
        let pitchLimit = pickThreshold
        let yawLimit = pickThreshold * 1.5           // 左右は上下より大きく動きやすいので少し広く
        let center = abs(dp) < pitchLimit * 0.5 && abs(dy) < yawLimit * 0.5
        pickPitch = dp * downSign

        if needsCenter {
            if center { needsCenter = false }
            else if let f = flickStart, now.timeIntervalSince(f.at) > 3 {
                // 戻らない → 今の向きを正面にする
                needsCenter = false
                chooseBase = (p.pitch, p.yaw)
            }
            return
        }
        guard now >= chooseReadyAt, now >= cooldownUntil else { return }

        let dir: Flick?
        let amount: Double
        if abs(dy) >= yawLimit, abs(dy) / yawLimit > abs(dp) / pitchLimit {
            // 実機（グラスをかけた状態）で確かめた向き: 角度の符号は見た目と逆になる
            dir = dy < 0 ? .right : .left
            amount = abs(dy)
        } else if abs(dp) >= pitchLimit {
            dir = dp * downSign > 0 ? .up : .down
            amount = abs(dp)
        } else {
            dir = nil
            amount = 0
        }
        guard let dir else {
            flickStart = nil
            flickPeak = 0
            // 正面にいて頭が止まっていれば、正面をゆっくり追いかける
            if center, p.spin < 25 { chooseBase = (base.pitch + dp * 0.05, base.yaw + rawYaw * 0.05) }
            return
        }
        if let f = flickStart, f.dir == dir {
            if amount < flickPeak - 2 {
                // 傾きが戻り始めた → 振り返しの揺れなので取り消す
                flickStart = nil
                flickPeak = 0
                return
            }
            flickPeak = max(flickPeak, amount)
            if now.timeIntervalSince(f.at) >= 0.12 {
                flickStart = (dir, now, true)
                flickPeak = 0
                needsCenter = true
                fire(dir, now)
            }
        } else {
            // 頭が止まっていない状態から急に逆向きへ振れた直後は、勢いの反動のことがあるので新しく数え直す
            flickStart = (dir, now, false)
            flickPeak = amount
        }
    }

    private func fire(_ f: Flick, _ now: Date) {
        cooldownUntil = now.addingTimeInterval(0.6)
        lastFlick = f
        onFlick?(f)
    }

    /// 左を向いて、2.5 秒以内に正面へ戻ったら 1 回
    private func updateLook(_ p: HeadPose, _ now: Date) {
        guard let base = yawBase else { yawBase = p.yaw; return }
        let raw = Self.angle(p.yaw, base)
        let dy = invertYaw ? -raw : raw
        yawDeviation = dy
        if let start = lookStart {
            if now.timeIntervalSince(start) > 2.5 {
                lookStart = nil
                yawBase = p.yaw      // 戻らなかった → 今の向きを正面にする
            } else if abs(dy) < 8 {
                lookStart = nil
                if now >= cooldownUntil {
                    cooldownUntil = now.addingTimeInterval(0.9)
                    lastLookBack = now
                    onLookBack?()
                }
            }
            return
        }
        if dy <= -lookThreshold {
            lookStart = now
            dipStart = nil
        } else if abs(dy) < 8 {
            // 正面はゆっくり追いかける
            yawBase = base + raw * 0.03
        } else if abs(dy) > lookThreshold * 2 {
            yawBase = p.yaw   // 大きく右を向いたまま → そちらを正面にする
        }
    }

    private static func angle(_ a: Double, _ b: Double) -> Double {
        var d = a - b
        if d > 180 { d -= 360 }
        if d < -180 { d += 360 }
        return d
    }

    private func update(_ p: HeadPose) {
        guard enabled || lookBackEnabled else { return }
        let now = Date()
        // しばらく途切れたら、ふだんの向きを取り直す
        if now.timeIntervalSince(lastPoseAt) > 1 { baseline = nil; dipStart = nil; yawBase = nil; lookStart = nil }
        lastPoseAt = now
        trackRest(p, now)
        if choosing { updateChoose(p, now); return }
        if lookBackEnabled { updateLook(p, now) }
        guard enabled, lookStart == nil else { return }
        guard let base = baseline else { baseline = (p.pitch, p.yaw); return }
        let dp = Self.angle(p.pitch, base.pitch)
        deviation = dp

        if let start = dipStart {
            let elapsed = now.timeIntervalSince(start)
            let turned = abs(Self.angle(p.yaw, dipYaw))
            if elapsed > 1.6 || turned > 18 {
                // 戻らない・首を横に振った → うなずきではない。今の向きをふだんの向きにする
                dipStart = nil
                baseline = (p.pitch, p.yaw)
            } else if abs(dp) < threshold * 0.4 {
                dipStart = nil
                if now >= cooldownUntil {
                    cooldownUntil = now.addingTimeInterval(0.9)
                    lastNod = now
                    onNod?()
                }
            }
            return
        }

        let allowed: Bool
        switch direction {
        case .any: allowed = true
        case .minus: allowed = dp < 0
        case .plus: allowed = dp > 0
        }
        if abs(dp) >= threshold, allowed {
            dipStart = now
            dipSign = dp > 0 ? 1 : -1
            dipYaw = p.yaw
        } else if abs(dp) < threshold * 0.5 {
            // ふだんの向きはゆっくり追いかける（姿勢がじわじわ変わっても大丈夫なように）
            baseline = (base.pitch + dp * 0.05, base.yaw + Self.angle(p.yaw, base.yaw) * 0.05)
        }
    }
}

import SwiftUI

/// 設定画面に出す「顎でページ送り」の項目
struct NodSettingsSection: View {
    @ObservedObject var nod: ChinNod

    var body: some View {
        Section {
            Toggle("顎を引いて戻すとページ送り", isOn: $nod.enabled)
            if nod.enabled {
                Picker("反応する向き", selection: $nod.direction) {
                    ForEach(ChinNod.Direction.allCases) { Text($0.rawValue).tag($0) }
                }
                Stepper("反応する角度 \(Int(nod.threshold))°", value: $nod.threshold, in: 8...30, step: 2)
                HStack {
                    Text("今のずれ \(Int(nod.deviation))°").monospacedDigit()
                    Spacer()
                    if let t = nod.lastNod {
                        Text("反応 \(t.formatted(date: .omitted, time: .standard))").foregroundStyle(Brew.caramel)
                    }
                }
                .font(.caption)
            }
            Stepper("候補をえらぶ傾き \(Int(nod.pickThreshold))°", value: $nod.pickThreshold, in: 4...16, step: 1)
            Toggle("候補えらびの上下を反対にする", isOn: $nod.invertPitch)
            if let f = nod.lastFlick {
                Text("最後にえらんだ向き: \(f.rawValue)（上を向いて「下」と出たら、上のスイッチをオン）")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Toggle("左を向いて戻ると一つ前へ", isOn: $nod.lookBackEnabled)
            if nod.lookBackEnabled {
                Toggle("左右を反対にする", isOn: $nod.invertYaw)
                Stepper("左を向く角度 \(Int(nod.lookThreshold))°", value: $nod.lookThreshold, in: 15...45, step: 5)
                HStack {
                    Text("今の左右 \(Int(nod.yawDeviation))°（左がマイナス）").monospacedDigit()
                    Spacer()
                    if let t = nod.lastLookBack {
                        Text("戻る \(t.formatted(date: .omitted, time: .standard))").foregroundStyle(Brew.caramel)
                    }
                }
                .font(.caption)
            }
        } header: { Text("頭の動きで操作") } footer: {
            Text("名刺（名刺 → 詳細 → X → 紹介）と、会話モードの長い答えのページを送ります。グラスのつるのタップでも送れます（会話モードで AI が話している途中のタップは、さえぎる）。左を向いて正面に戻すと、一つ前のページ・画面に戻ります。右を向いたときに反応するなら「左右を反対にする」をオンにしてください。上を向いて戻すのにも反応するときは、向きを選んでください。")
        }
    }
}
