import Combine
import Foundation
import UIKit

/// 会話の「空気」をメーターにする。
/// 手元で: 自分の話す割合・沈黙・口を挟むチャンス。Claude で: 場の雰囲気・緊張・盛り上がり・次の一手。
@MainActor
final class KuukiEngine: ObservableObject {
    struct Reading {
        var mood = "―"
        var heat = 0
        var tension = 0
        var advice = ""
        var topic = ""
        var at = Date.distantPast
    }

    @Published private(set) var running = false
    @Published private(set) var mySeconds = 0.0
    @Published private(set) var otherSeconds = 0.0
    @Published private(set) var silence = 0.0
    @Published private(set) var chance = false
    @Published private(set) var reading = Reading()
    @Published private(set) var reading_busy = false
    @Published private(set) var transcript: [(mine: Bool, text: String, at: Date)] = []
    @Published var autoRead = true
    @Published var readEvery: Double = 45
    @Published var note = ""

    let listener = Listener()
    private let glass = Glass.shared
    private var levels: [Double] = []
    private var levelBase = 0.04
    private var lastVoiceAt = Date.distantPast
    private var lastSpeakerMine = false
    private var utterLoud = 0.0
    private var timer: Timer?
    private var cancellables = Set<AnyCancellable>()

    var myRatio: Double {
        let t = mySeconds + otherSeconds
        return t < 5 ? 0 : mySeconds / t
    }

    init() {
        listener.silenceSeconds = 1.0
        listener.onLevel = { [weak self] v in self?.voice(v) }
        listener.onCommit = { [weak self] t in self?.heard(t) }
        glass.gestures.sink { [weak self] g in self?.gesture(g) }.store(in: &cancellables)
        glass.onConnected = { [weak self] in self?.render() }
    }

    func start() async {
        await listener.start()
        guard listener.isRunning else { return }
        running = true
        UIApplication.shared.isIdleTimerDisabled = true
        mySeconds = 0; otherSeconds = 0; transcript = []; reading = Reading()
        reading.at = Date()
        timer?.invalidate()
        timer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.tick() }
        }
        render(full: true)
    }

    func stop() {
        listener.stop()
        running = false
        timer?.invalidate()
        UIApplication.shared.isIdleTimerDisabled = false
    }

    // MARK: 音

    /// マイクのバッファ（約 20〜40ms）ごと。大きい声は自分、それ以外の声は相手とみなす
    private func voice(_ v: Double) {
        levels.append(v)
        if levels.count > 600 { levels.removeFirst(200) }
        if levels.count % 60 == 0 {
            let s = levels.sorted()
            levelBase = max(0.015, s[Int(Double(s.count) * 0.3)])
        }
        let dt = 0.04
        if v > levelBase * 6, listener.source == .glass {
            mySeconds += dt; lastVoiceAt = Date(); lastSpeakerMine = true; utterLoud = max(utterLoud, v)
        } else if v > levelBase * 2.2 {
            otherSeconds += dt; lastVoiceAt = Date(); lastSpeakerMine = false
        }
    }

    private func heard(_ text: String) {
        let mine = listener.source == .glass && utterLoud > levelBase * 6
        utterLoud = 0
        transcript.append((mine, text, Date()))
        if transcript.count > 120 { transcript.removeFirst(20) }
    }

    private func tick() {
        guard running else { return }
        silence = Date().timeIntervalSince(lastVoiceAt)
        // 相手が話し終えて 1.2〜6 秒の沈黙 = 口を挟むチャンス
        chance = !lastSpeakerMine && silence > 1.2 && silence < 6 && lastVoiceAt != .distantPast
        if autoRead, !reading_busy, Date().timeIntervalSince(reading.at) > readEvery, transcript.count >= 2 {
            Task { await readAir() }
        }
        render(full: false)
    }

    // MARK: Claude で空気を読む

    func readAir() async {
        guard !reading_busy else { return }
        reading_busy = true
        defer { reading_busy = false }
        let recent = transcript.filter { Date().timeIntervalSince($0.at) < 180 }.suffix(30)
        guard !recent.isEmpty else { reading.at = Date(); return }
        let log = recent.map { ($0.mine ? "自分: " : "相手: ") + $0.text }.joined(separator: "\n")
        do {
            let obj = try await Bridge.shared.askJSON(
                "スマートグラスをかけた人（自分）の会話を聞いている。話者の区別は声の大きさによる推定で、誤認識もある。\n" +
                "自分の話す割合: \(Int(myRatio * 100))%\n\n\(log)\n\n" +
                "場の空気を読み、JSON で返して: {\"mood\":\"雰囲気を6字以内（例: 和やか/ぎこちない/白熱）\",\"heat\":盛り上がり0-100,\"tension\":緊張0-100," +
                "\"advice\":\"自分が次にとるとよい行動を16字以内（例: 相手に質問を返す）\",\"topic\":\"話を広げられる話題を16字以内\"}",
                system: "JSON だけを返す。会話にないことは推測しすぎない。", fast: true)
            let d = obj as? [String: Any] ?? [:]
            reading = Reading(mood: d["mood"] as? String ?? "―", heat: d["heat"] as? Int ?? 0, tension: d["tension"] as? Int ?? 0,
                              advice: d["advice"] as? String ?? "", topic: d["topic"] as? String ?? "", at: Date())
            note = ""
        } catch {
            reading.at = Date()
            note = error.localizedDescription
        }
        render(full: false)
    }

    // MARK: 表示

    static func bar(_ v: Int) -> String {
        let n = max(0, min(6, Int((Double(v) / 100 * 6).rounded())))
        return String(repeating: "■", count: n) + String(repeating: "□", count: 6 - n)
    }

    func render(full: Bool = true) {
        guard running else {
            glass.showRows(["🌡 空気メーター", "", "会話の空気をレンズに出します", "・自分の話しすぎ", "・口を挟むチャンス", "・Claude の空気読み", "", "ダブル: 開始"])
            return
        }
        let ratio = Int(myRatio * 100)
        let talk = ratio == 0 ? "あなた ―" : "あなた \(ratio)%" + (ratio > 65 ? " 話しすぎ注意" : (ratio < 20 ? " もっと話そう" : ""))
        let silenceText = silence > 60 ? "" : String(format: "沈黙 %.0f秒", silence)
        let rows = [
            "空気: \(reading.mood)",
            "盛り上がり " + Self.bar(reading.heat),
            "緊張　　　 " + Self.bar(reading.tension),
            talk,
            chance ? "▶ 今どうぞ！ \(silenceText)" : silenceText,
            reading.advice.isEmpty ? "" : "→ " + reading.advice,
            reading.topic.isEmpty ? "" : "話題: " + reading.topic,
            reading_busy ? "空気を読んでいます…" : "ダブル: いま空気を読む",
        ]
        if full { glass.showRows(rows) } else { glass.patchRows(rows) }
    }

    private func gesture(_ g: GlassGesture) {
        switch g {
        case .double:
            if running { Task { await readAir() } } else { Task { await start() } }
        case .hold:
            if running { stop(); render() }
        case .tap:
            render(full: true)
        }
    }
}
