import AVFoundation
import Foundation

/// グラス（既定）か iPhone のマイクで聞き取り、文字にする。
@MainActor
final class Listener: ObservableObject {
    enum Source: String, CaseIterable, Identifiable {
        case glass = "グラスのマイク", phone = "iPhone のマイク"
        var id: String { rawValue }
    }

    @Published var source: Source = Source(rawValue: UserDefaults.standard.string(forKey: "listener.source") ?? "") ?? .glass {
        didSet { UserDefaults.standard.set(source.rawValue, forKey: "listener.source"); if isRunning { Task { await restart() } } }
    }
    @Published private(set) var isRunning = false
    @Published private(set) var partial = ""
    @Published private(set) var log: [String] = []
    @Published var error: String?
    /// 声の大きさ（0〜1 くらい。RMS）。グラスのマイクなら、かけている本人の声が大きく出る
    @Published private(set) var level: Double = 0
    var onLevel: ((Double) -> Void)?

    var onPartial: ((String) -> Void)?
    var onCommit: ((String) -> Void)?

    private let speech = SpeechStream()
    private let phoneMic = PhoneMic()
    private let glass = Glass.shared

    /// 聞き取りのヒント（人物帳の名前・読み・辞書の言葉）
    var hints: [String] {
        get { speech.hints }
        set { speech.hints = newValue }
    }

    var silenceSeconds: TimeInterval {
        get { speech.silenceSeconds }
        set { speech.silenceSeconds = newValue }
    }

    init() {
        speech.onPartial = { [weak self] t in self?.partial = t; self?.onPartial?(t) }
        speech.onCommit = { [weak self] t in
            guard let self else { return }
            self.partial = ""
            self.log.append(t)
            if self.log.count > 200 { self.log.removeFirst(self.log.count - 200) }
            self.onCommit?(t)
        }
        speech.onError = { [weak self] e in self?.error = e }
    }

    func start() async {
        guard !isRunning else { return }
        error = nil
        guard await speech.start(locale: Locale(identifier: "ja-JP")) else { return }
        switch source {
        case .glass:
            guard glass.isConnected else {
                error = "グラスが未接続です。iPhone のマイクに切り替えるか、先に接続してください。"
                speech.stop(); return
            }
            let s = speech
            glass.onMicBuffer = { [weak self] buf in
                s.append(buf)
                let v = Self.rms(buf)
                Task { @MainActor in self?.setLevel(v) }
            }
            glass.startMic()
        case .phone:
            let s = speech
            if let e = await phoneMic.start(onBuffer: { [weak self] buf in
                s.append(buf)
                let v = Self.rms(buf)
                Task { @MainActor in self?.setLevel(v) }
            }) {
                error = e; speech.stop(); return
            }
        }
        isRunning = true
    }

    func stop() {
        guard isRunning else { return }
        speech.stop(flush: true)
        glass.onMicBuffer = nil
        glass.stopMic()
        phoneMic.stop()
        isRunning = false
        partial = ""
    }

    private func setLevel(_ v: Double) {
        level = level * 0.6 + v * 0.4
        onLevel?(v)
    }

    nonisolated static func rms(_ buf: AVAudioPCMBuffer) -> Double {
        let n = Int(buf.frameLength)
        guard n > 0 else { return 0 }
        var sum = 0.0
        if let p = buf.int16ChannelData?[0] {
            for i in 0..<n { let v = Double(p[i]) / 32768; sum += v * v }
        } else if let p = buf.floatChannelData?[0] {
            for i in 0..<n { let v = Double(p[i]); sum += v * v }
        }
        return min(1, sqrt(sum / Double(n)) * 4)
    }

    func restart() async { stop(); await start() }

    /// 今の文をここで確定させて、聞き直す
    func commitNow() { speech.restartRecognition() }

    /// 直近 n 文
    func recent(_ n: Int) -> String { log.suffix(n).joined(separator: "\n") }
}
