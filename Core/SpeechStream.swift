import AVFoundation
import Foundation
import Speech

/// SFSpeechRecognizer に音声バッファを流し、区切りごとに「確定した 1 文」を返す。
/// 音声の出どころ（グラスのマイク / iPhone のマイク）は問わない。
@MainActor
final class SpeechStream {
    /// 認識途中の文（話している間、更新され続ける）
    var onPartial: ((String) -> Void)?
    /// 無音や認識の区切りで確定した 1 文
    var onCommit: ((String) -> Void)?
    var onError: ((String) -> Void)?

    private(set) var isRunning = false
    private var recognizer: SFSpeechRecognizer?
    private var task: SFSpeechRecognitionTask?
    private var generation = 0
    private var partial = ""
    private var idleTimer: Timer?
    private var restartTimer: Timer?
    private let box = Box()
    /// 無音がこの秒数続いたら 1 文として確定する
    var silenceSeconds: TimeInterval = 1.4
    /// 聞き取りのヒントにする言葉（人の名前・読みなど）。次の区切りから効く
    var hints: [String] = []
    /// 端末内認識がエラーで動かなかったら、通信での認識に切り替える
    private var requireOnDevice = true
    private var heardSinceBegin = false
    /// 診断用（画面に出す）。最後の認識エラー。
    var onDiagnostic: ((String) -> Void)?

    private final class Box: @unchecked Sendable {
        private let lock = NSLock()
        private var request: SFSpeechAudioBufferRecognitionRequest?
        func set(_ r: SFSpeechAudioBufferRecognitionRequest?) { lock.lock(); request = r; lock.unlock() }
        func append(_ buffer: AVAudioPCMBuffer) { lock.lock(); let r = request; lock.unlock(); r?.append(buffer) }
    }

    static func requestSpeechAuthorization() async -> Bool {
        await withCheckedContinuation { cont in
            SFSpeechRecognizer.requestAuthorization { cont.resume(returning: $0 == .authorized) }
        }
    }

    /// 開始できたら true。許可がない・認識が使えないときは onError を呼んで false。
    func start(locale: Locale) async -> Bool {
        stop()
        guard await Self.requestSpeechAuthorization() else {
            onError?("音声認識が許可されていません。設定アプリで許可してください。")
            return false
        }
        guard let recognizer = SFSpeechRecognizer(locale: locale), recognizer.isAvailable else {
            onError?("この言語の音声認識が使えません。")
            return false
        }
        self.recognizer = recognizer
        isRunning = true
        beginRequest()
        return true
    }

    /// どのスレッドからでも呼べる
    nonisolated func append(_ buffer: AVAudioPCMBuffer) {
        box.append(buffer)
    }

    /// 今の文を確定して、認識をやり直す（コマンドを実行したあと、同じ言葉を二重に拾わないため）
    func restartRecognition() {
        guard isRunning else { return }
        commit(restart: true)
    }

    /// 止める。flush が true なら途中の文も確定させる。
    func stop(flush: Bool = false) {
        if flush { commit(restart: false) }
        isRunning = false
        idleTimer?.invalidate(); idleTimer = nil
        restartTimer?.invalidate(); restartTimer = nil
        task?.cancel(); task = nil
        box.set(nil)
        generation += 1
        partial = ""
    }

    private func beginRequest() {
        guard let recognizer, isRunning else { return }
        task?.cancel()
        let request = SFSpeechAudioBufferRecognitionRequest()
        request.shouldReportPartialResults = true
        request.addsPunctuation = true
        request.contextualStrings = Array(hints.prefix(100))
        request.requiresOnDeviceRecognition = requireOnDevice && recognizer.supportsOnDeviceRecognition
        heardSinceBegin = false
        print("[Speech] begin onDevice=\(request.requiresOnDeviceRecognition) supportsOnDevice=\(recognizer.supportsOnDeviceRecognition)")
        box.set(request)
        generation += 1
        let gen = generation
        task = recognizer.recognitionTask(with: request) { [weak self] result, error in
            let text = result?.bestTranscription.formattedString
            let isFinal = result?.isFinal ?? false
            let failed = error != nil
            let errorText = error.map { e -> String in let ns = e as NSError; return "\(ns.domain) \(ns.code) \(ns.localizedDescription)" }
            Task { @MainActor in
                guard let self, gen == self.generation, self.isRunning else { return }
                if let errorText {
                    print("[Speech] error: \(errorText)")
                    self.onDiagnostic?("認識エラー: \(errorText)")
                    // 何も聞き取れないまま端末内認識が失敗したら、通信での認識に切り替える
                    if !self.heardSinceBegin, self.requireOnDevice {
                        self.requireOnDevice = false
                        print("[Speech] on-device failed -> server")
                    }
                }
                if let text, !text.isEmpty {
                    self.heardSinceBegin = true
                    print("[Speech] partial: \(text)")
                    self.partial = text
                    self.onPartial?(text)
                    self.scheduleIdle()
                }
                if isFinal || failed { self.commit(restart: true) }
            }
        }
        // 認識セッションは 1 分前後で切れるので、手前で作り直す
        restartTimer?.invalidate()
        restartTimer = Timer.scheduledTimer(withTimeInterval: 50, repeats: false) { [weak self] _ in
            Task { @MainActor in self?.commit(restart: true) }
        }
    }

    private func scheduleIdle() {
        idleTimer?.invalidate()
        idleTimer = Timer.scheduledTimer(withTimeInterval: silenceSeconds, repeats: false) { [weak self] _ in
            Task { @MainActor in self?.commit(restart: true) }
        }
    }

    private func commit(restart: Bool) {
        idleTimer?.invalidate(); idleTimer = nil
        let text = partial.trimmingCharacters(in: .whitespacesAndNewlines)
        partial = ""
        if !text.isEmpty { onCommit?(text) }
        if restart, isRunning { beginRequest() }
    }
}

/// iPhone のマイクから音を取る。他アプリの再生を止めないよう mixWithOthers で開き、止めたらセッションも閉じる。
@MainActor
final class PhoneMic {
    private var engine = AVAudioEngine()
    private(set) var isRunning = false

    func start(onBuffer: @escaping (AVAudioPCMBuffer) -> Void) async -> String? {
        guard await AVAudioApplication.requestRecordPermission() else {
            return "マイクが許可されていません。設定アプリで許可してください。"
        }
        do {
            let session = AVAudioSession.sharedInstance()
            try session.setCategory(.playAndRecord, mode: .default, options: [.mixWithOthers, .defaultToSpeaker])
            if let builtIn = session.availableInputs?.first(where: { $0.portType == .builtInMic }) {
                try? session.setPreferredInput(builtIn)
            }
            try session.setActive(true)
            engine.stop()
            engine = AVAudioEngine()
            let input = engine.inputNode
            input.removeTap(onBus: 0)
            let hardware = input.inputFormat(forBus: 0)
            guard hardware.sampleRate > 0, hardware.channelCount > 0 else { return "マイク入力が使えません。他のアプリが使用中かもしれません。" }
            input.installTap(onBus: 0, bufferSize: 2048, format: nil) { buffer, _ in onBuffer(buffer) }
            engine.prepare()
            try engine.start()
            isRunning = true
            return nil
        } catch {
            return "マイクを開始できませんでした。他のアプリがマイクを使っていないか確認してください。"
        }
    }

    func stop() {
        guard isRunning else { return }
        engine.stop()
        engine.inputNode.removeTap(onBus: 0)
        isRunning = false
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }
}
