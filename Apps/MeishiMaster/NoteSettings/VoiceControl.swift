import AVFoundation
import Foundation
import Speech
import UIKit

/// 認識した音声コマンド
enum VoiceCommand: Equatable {
    case next           // 次の行へ
    case previous       // 前の行へ
    case play
    case pause
    case restart
    case home
    case fontLarger
    case fontSmaller
    case show(String)   // 「表示 ○○」
    case ask(String)    // 「質問 ○○」→ AI に聞く
    case usage          // Claude / Codex の残量を表示
    case mode(String)   // 機能（モード）の切り替え。値は Navigator の id
    case menu           // できることの一覧をグラスに出す
    case displayOff          // 「オフ」→ グラスの表示を消す
    case displayOn           // 「オン」→ グラスの表示を戻す
    case navigate(String)    // 「ナビ ○○」→ 行き先を検索して経路案内を始める
    case playMusic(String)   // 「○○ 流して」→ Apple Music で検索して再生
    case listSongs(String)   // 「○○ 曲一覧」→ アーティストの曲をグラスに並べる
    case musicPause          // 「音楽止めて」
    case musicNext           // 「次の曲」

    var label: String {
        switch self {
        case .next: return "次へ"
        case .previous: return "戻る"
        case .play: return "再生"
        case .pause: return "停止"
        case .restart: return "最初から"
        case .home: return "ホーム"
        case .fontLarger: return "文字を大きく"
        case .fontSmaller: return "文字を小さく"
        case .show(let text): return "表示「\(text)」"
        case .ask(let text): return "質問「\(text)」"
        case .usage: return "使用量"
        case .mode(let id): return "モード: " + (Navigator.mode(for: id)?.title ?? id)
        case .menu: return "メニュー"
        case .displayOff: return "表示オフ"
        case .displayOn: return "表示オン"
        case .navigate(let d): return "ナビ「\(d)」"
        case .playMusic(let q): return "音楽「\(q)」を再生"
        case .listSongs(let a): return "「\(a)」の曲一覧"
        case .musicPause: return "音楽を止める"
        case .musicNext: return "次の曲"
        }
    }

    /// 設定画面に出す一覧。先頭が代表語、残りは言い換え。
    static let phrases: [(command: VoiceCommand, words: [String])] = [
        (.next, ["次", "進んで", "ネクスト"]),
        (.previous, ["戻って", "前", "戻る"]),
        (.play, ["再生", "スタート", "開始", "再開"]),
        (.pause, ["停止", "止めて", "ストップ", "一時停止", "ポーズ"]),
        (.restart, ["最初から", "リスタート"]),
        (.home, ["ホーム", "終了", "閉じて", "消して"]),
        (.fontLarger, ["大きく", "拡大"]),
        (.fontSmaller, ["小さく", "縮小"]),
        (.menu, ["メニュー", "ヘルプ", "使い方", "何ができる"]),
        (.usage, ["使用量", "残量", "残り"]),
        (.show(""), ["表示", "出して"]),
        (.ask(""), ["質問", "教えて", "聞いて"]),
        (.displayOff, ["オフ", "表示オフ", "画面オフ"]),
        (.displayOn, ["オン", "表示オン", "画面オン"]),
    ]

    /// 本文のあとに言う（後置）コマンド。語の前にある部分が本文。
    static let suffixPhrases: [(kind: String, words: [String])] = [
        ("navi", ["ナビして", "案内して", "に行きたい", "へ行きたい", "まで行きたい", "まで案内"]),
        ("music", ["流して", "流せ", "かけて", "聞かせて"]),
        ("songs", ["曲一覧", "の曲"]),
    ]
}

struct VoiceEvent: Identifiable {
    let id = UUID()
    let command: VoiceCommand
}

/// 音声バッファの受け渡し口。オーディオスレッドから呼ばれるのでロックで守る。
private final class RequestBox: @unchecked Sendable {
    private let lock = NSLock()
    private var request: SFSpeechAudioBufferRecognitionRequest?
    func set(_ r: SFSpeechAudioBufferRecognitionRequest?) { lock.lock(); request = r; lock.unlock() }
    func append(_ buffer: AVAudioPCMBuffer) {
        lock.lock(); let r = request; lock.unlock()
        r?.append(buffer)
    }
}

/// iPhone のマイクで常時聞き取り、ウェイクワードのあとに続く語をコマンドとして発火する。
@MainActor
final class VoiceController: NSObject, ObservableObject {
    @Published private(set) var conversing = false
    @Published private(set) var speaking = false
    #if PREVIEW_STUB && targetEnvironment(simulator)
    var testFrames = 0
    #endif
    private var temporaryMic = false
    private let speaker = AVSpeechSynthesizer()
    private var turnTimer: Task<Void, Never>?
    private var speechTask: Task<Void, Never>?
    private var reading: AVSpeechUtterance?
    var onTurn: ((String) -> Void)?
    var onConversationEnd: (() -> Void)?

    func beginConversation() {
        guard !conversing else { return }
        conversing = true
        temporaryMic = !isEnabled
        agentTimer?.invalidate()
        agentTask?.cancel()
        settleTimer?.invalidate()
        pendingShowText = nil
        isAwake = false
        awakeTimer?.invalidate()
        errorMessage = nil
        if temporaryMic { isEnabled = true }
        else { resetTurn() }
    }

    func endConversation() {
        guard conversing else { return }
        conversing = false
        turnTimer?.cancel()
        speechTask?.cancel()
        speaker.stopSpeaking(at: .immediate)
        reading = nil
        speaking = false
        onConversationEnd?()
        if temporaryMic && isEnabled { isEnabled = false }
        else if isListening && isEnabled { resetTurn() }
        temporaryMic = false
    }

    private func resetTurn() {
        turnTimer?.cancel()
        transcript = ""
        onFire?()
        if audioEngine.isRunning { beginRecognition() }
    }

    func say(_ text: String) {
        guard conversing, !text.isEmpty else { return }
        turnTimer?.cancel()
        speechTask?.cancel()
        speaker.stopSpeaking(at: .immediate)
        speaking = true
        let line = AVSpeechUtterance(string: text)
        line.voice = AVSpeechSynthesisVoice(language: "ja-JP")
        #if PREVIEW_STUB && targetEnvironment(simulator)
        if ProcessInfo.processInfo.arguments.contains("-verifyTalk") {
            speaker.write(line) { [weak self] buffer in
                guard let pcm = buffer as? AVAudioPCMBuffer else { return }
                let frames = pcm.frameLength
                Task { @MainActor in
                    guard let self else { return }
                    self.testFrames += Int(frames)
                    if frames == 0 { self.speaking = false }
                }
            }
            return
        }
        #endif
        reading = line
        speaker.delegate = self
        speaker.speak(line)
    }

    private func finishedReading(_ id: ObjectIdentifier) {
        guard let reading, ObjectIdentifier(reading) == id else { return }
        self.reading = nil
        speechTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(350))
            guard !Task.isCancelled, let self else { return }
            self.resetTurn()
            self.speaking = false
        }
    }

    private func conversationInput(_ raw: String) {
        guard !speaking else { return }
        let line = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !line.isEmpty else { return }
        turnTimer?.cancel()
        turnTimer = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(1100))
            guard let self, !Task.isCancelled, self.conversing, !self.speaking else { return }
            self.turnTimer = nil
            self.resetTurn()
            self.onTurn?(line)
        }
    }

    @Published var isEnabled = false {
        didSet {
            if !temporaryMic { UserDefaults.standard.set(isEnabled, forKey: enabledKey) }
            isEnabled ? start() : stop()
        }
    }
    /// グラスのマイクでも「ペルソナ」を待つ（グラスの画面が何であっても、アプリが裏でも受け付ける）
    @Published var glassWakeEnabled: Bool = UserDefaults.standard.object(forKey: "com.ahwenu.sabera.ohisashi.voice.glassWake") as? Bool ?? true {
        didSet { UserDefaults.standard.set(glassWakeEnabled, forKey: "com.ahwenu.sabera.ohisashi.voice.glassWake") }
    }
    @Published var wakeWords: String {
        didSet { UserDefaults.standard.set(wakeWords, forKey: wakeKey) }
    }
    @Published private(set) var isListening = false
    @Published private(set) var isAwake = false
    @Published private(set) var transcript = ""
    @Published private(set) var lastEvent: VoiceEvent?
    /// ウェイクワードを聞き取った瞬間（カットイン用）
    @Published private(set) var wakeEvent: UUID?
    /// コマンドが来ないまま待機が終わった瞬間（カットインを閉じる用）
    @Published private(set) var wakeTimedOut: UUID?
    @Published var errorMessage: String?

    /// AI エージェントでの解釈（ハイブリッドの後段）。キーワードに当たらなかった発話だけをここへ回す。
    /// CommandRouter が差し込む。`isAgentEnabled` が false の間は従来どおり。
    var isAgentEnabled: () -> Bool = { false }
    var interpretWithAgent: ((String) async -> [VoiceCommand]?)?
    private var agentTimer: Timer?
    private var agentTask: Task<Void, Never>?

    private let enabledKey = "com.ahwenu.sabera.ohisashi.voice.enabled"
    private let wakeKey = "com.ahwenu.sabera.ohisashi.voice.wakeWords"

    private let recognizer = SFSpeechRecognizer(locale: Locale(identifier: "ja-JP"))
    private var inputAttached = false
    private var audioEngine = AVAudioEngine()
    private var request: SFSpeechAudioBufferRecognitionRequest?
    private var task: SFSpeechRecognitionTask?
    private var restartTimer: Timer?
    private var settleTimer: Timer?
    private var awakeTimer: Timer?
    private var pendingShowText: String?
    private var pendingKind = "show"
    private var generation = 0
    private var retryTimer: Timer?
    private var foregroundObserver: NSObjectProtocol?
    private var backgroundObserver: NSObjectProtocol?
    private let requestBox = RequestBox()

    private let startingKey = "com.ahwenu.sabera.ohisashi.voice.starting"

    override init() {
        wakeWords = UserDefaults.standard.string(forKey: "com.ahwenu.sabera.ohisashi.voice.wakeWords") ?? "ペルソナ"
        super.init()
        let defaults = UserDefaults.standard
        if defaults.bool(forKey: startingKey) {
            // 前回、音声の開始中に落ちた。ループしないよう今回は OFF で起動する
            defaults.set(false, forKey: startingKey)
            defaults.set(false, forKey: enabledKey)
            errorMessage = "前回、音声操作の開始中にアプリが終了したため、音声操作を OFF にしました。もう一度 ON にしてください。"
            return
        }
        if defaults.bool(forKey: enabledKey) {
            isEnabled = true
            start()
        }
        foregroundObserver = NotificationCenter.default.addObserver(forName: UIApplication.didBecomeActiveNotification,
                                                                    object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.isEnabled, !self.isListening else { return }
                self.startSession()
            }
        }
        backgroundObserver = NotificationCenter.default.addObserver(forName: UIApplication.didEnterBackgroundNotification,
                                                                    object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.suspendForBackground() }
        }
    }

    var isAvailable: Bool { recognizer?.isAvailable ?? false }

    // MARK: 開始・停止

    func start() {
        if sharedPhone { isListening = true; return }
        #if PREVIEW_STUB && targetEnvironment(simulator)
        if ProcessInfo.processInfo.arguments.contains("-verifyTalk") { return }
        #endif
        Task { await requestPermissionsAndStart() }
    }

    private func requestPermissionsAndStart() async {
        let speech = await withCheckedContinuation { cont in
            SFSpeechRecognizer.requestAuthorization { cont.resume(returning: $0) }
        }
        guard speech == .authorized else {
            fail("音声認識の許可がありません。設定アプリで許可してください。")
            return
        }
        let mic = await AVAudioApplication.requestRecordPermission()
        guard mic else {
            fail("マイクの許可がありません。設定アプリで許可してください。")
            return
        }
        startSession()
    }

    // When name recognition owns the phone mic, share its transcript.
    var sharedPhone = false {
        didSet {
            guard oldValue != sharedPhone, isEnabled else { return }
            if sharedPhone { tearDownSession(); isListening = true }
            else { isListening = false; start() }
        }
    }
    private func startSession() {
        guard !sharedPhone, isEnabled else { return }
        #if PREVIEW_STUB && targetEnvironment(simulator)
        if ProcessInfo.processInfo.arguments.contains("-verifyTalk") { return }
        #endif
        guard isEnabled, let recognizer, recognizer.isAvailable else {
            fail("この端末では日本語の音声認識が使えません")
            return
        }
        // バックグラウンドでは iPhone のマイクを開かない（他アプリの再生を邪魔しないため）。
        // 裏にいる間のグラス操作は、グラスのマイク（GlassRemote）が受け持つ。
        guard UIApplication.shared.applicationState == .active else { return }
        tearDownSession()
        do {
            let audioSession = AVAudioSession.sharedInstance()
            // 他アプリの音を止めたり下げたりしない: mixWithOthers で混在させ、duckOthers は使わない。
            // Bluetooth(HFP) を入力に許可すると 16kHz の BT マイクが選ばれ、エンジンが -10868 で起動できないので内蔵マイク固定。
            try audioSession.setCategory(.playAndRecord, mode: .default, options: [.mixWithOthers, .defaultToSpeaker])
            if let builtIn = audioSession.availableInputs?.first(where: { $0.portType == .builtInMic }) {
                try? audioSession.setPreferredInput(builtIn)
            }
            try audioSession.setActive(true)

            UserDefaults.standard.set(true, forKey: startingKey)
            // 前回の経路設定を引きずらないよう、エンジンは作り直す（認識の再起動ではエンジンを触らない）
            audioEngine.stop()
            audioEngine = AVAudioEngine()
            let input = audioEngine.inputNode
            input.removeTap(onBus: 0)
            // 形式はノード自身のものに任せる（明示すると実機で "format mismatch" 例外になる）
            let hardware = input.inputFormat(forBus: 0)
            print("[Voice] input format: \(hardware) route=\(audioSession.currentRoute.inputs.map(\.portType.rawValue))")
            guard hardware.sampleRate > 0, hardware.channelCount > 0 else {
                throw NSError(domain: "SaberaNote.Voice", code: 1,
                              userInfo: [NSLocalizedDescriptionKey: "マイク入力が使えません（他のアプリが使用中の可能性）"])
            }
            let box = requestBox
            input.installTap(onBus: 0, bufferSize: 1024, format: nil) { buffer, _ in
                box.append(buffer)
            }
            inputAttached = true
            audioEngine.prepare()
            try audioEngine.start()
            UserDefaults.standard.set(false, forKey: startingKey)

            beginRecognition()
            isListening = true
            errorMessage = nil
        } catch {
            UserDefaults.standard.set(false, forKey: startingKey)
            let ns = error as NSError
            print("[Voice] start failed: \(ns.domain) \(ns.code) \(ns.localizedDescription) userInfo=\(ns.userInfo)")
            // 560557684 (!int) = 他のオーディオを中断できない: 背面・画面ロック・通話・Siri 中。一時的なので OFF にせず待って再試行
            let transient = ns.code == 560557684 || ns.code == 561017449 || UIApplication.shared.applicationState != .active
            if transient {
                isListening = false
                errorMessage = nil
                scheduleRetry()
            } else {
                print("[Voice] fatal: \(ns.domain) \(ns.code)")
                fail("マイクを開始できませんでした。他のアプリがマイクを使っていないか確認して、もう一度オンにしてください。")
            }
        }
    }

    /// 認識だけを作り直す。エンジンと音声セッションには触れないので、他アプリの音に影響しない。
    private func beginRecognition() {
        guard let recognizer else { return }
        task?.cancel()
        task = nil
        request?.endAudio()
        let request = SFSpeechAudioBufferRecognitionRequest()
        request.shouldReportPartialResults = true
        if recognizer.supportsOnDeviceRecognition {
            request.requiresOnDeviceRecognition = true
        }
        request.addsPunctuation = false
        self.request = request
        requestBox.set(request)

        generation += 1
        let gen = generation
        task = recognizer.recognitionTask(with: request) { [weak self] result, error in
            Task { @MainActor in
                guard let self, gen == self.generation else { return }
                self.handle(result: result, error: error)
            }
        }
        // 認識セッションは 1 分前後で切れるので、手前で作り直す
        restartTimer?.invalidate()
        restartTimer = Timer.scheduledTimer(withTimeInterval: 50, repeats: false) { [weak self] _ in
            Task { @MainActor in self?.restartIfNeeded() }
        }
    }

    /// バックグラウンドに入ったらマイクを閉じる。戻ったら didBecomeActive で再開する。
    private func suspendForBackground() {
        endConversation()
        guard isEnabled else { return }
        retryTimer?.invalidate(); retryTimer = nil
        tearDownSession()
        isListening = false
        isAwake = false
        if !sharedPhone { try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation) }
    }

    private func scheduleRetry(after seconds: TimeInterval = 5) {
        retryTimer?.invalidate()
        retryTimer = Timer.scheduledTimer(withTimeInterval: seconds, repeats: false) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.isEnabled, !self.isListening else { return }
                self.startSession()
            }
        }
    }

    func stop() {
        endConversation()
        agentTimer?.invalidate(); agentTimer = nil
        retryTimer?.invalidate(); retryTimer = nil
        tearDownSession()
        isListening = false
        isAwake = false
        transcript = ""
        if !sharedPhone { try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation) }
    }

    private func tearDownSession() {
        generation += 1
        restartTimer?.invalidate(); restartTimer = nil
        settleTimer?.invalidate(); settleTimer = nil
        task?.cancel(); task = nil
        request?.endAudio(); request = nil
        requestBox.set(nil)
        if audioEngine.isRunning { audioEngine.stop() }
        if inputAttached { audioEngine.inputNode.removeTap(onBus: 0); inputAttached = false }
        pendingShowText = nil
    }

    private func restartIfNeeded() {
        guard isEnabled else { return }
        if audioEngine.isRunning {
            beginRecognition()
        } else {
            startSession()
        }
    }

    private func fail(_ message: String) {
        errorMessage = message
        isListening = false
        isEnabled = false
    }

    // MARK: 認識結果

    private func handle(result: SFSpeechRecognitionResult?, error: Error?) {
        if error != nil {
            // 無音タイムアウトやセッション終了は作り直すだけ
            if isEnabled { restartIfNeeded() }
            return
        }
        guard let result else { return }
        guard !speaking else { return }
        let text = result.bestTranscription.formattedString
        transcript = text
        process(text)
        if result.isFinal { restartIfNeeded() }
    }

    private var normalizedWakeWords: [String] {
        wakeWords
            .split(whereSeparator: { $0 == "," || $0 == "、" || $0 == " " || $0 == "　" })
            .map { Self.normalize(String($0)) }
            .filter { !$0.isEmpty }
    }

    /// ひらがな→カタカナ、空白・句読点を除去して比較しやすくする
    static func normalize(_ text: String) -> String {
        let katakana = (text.applyingTransform(.hiraganaToKatakana, reverse: false) ?? text).lowercased()
        return katakana
            .replacingOccurrences(of: "ー", with: "")
            .filter { !$0.isWhitespace && !$0.isPunctuation }
    }

    private func process(_ rawText: String) {
        if conversing { conversationInput(rawText); return }
        let text = Self.normalize(rawText)
        let after: String
        if let wake = normalizedWakeWords.first(where: { text.contains($0) }),
           let range = text.range(of: wake, options: .backwards) {
            after = String(text[range.upperBound...])
        } else if isAwake {
            // 受付中なら、ウェイクワードなしの次の言葉をそのままコマンドとして聞く
            // （グラスのマイクは無音で認識が区切れるため、「ペルソナ」と続きが別の文になる）
            after = text
        } else {
            return
        }
        if !isAwake {
            isAwake = true
            wakeEvent = UUID()
            awakeTimer?.invalidate()
            awakeTimer = Timer.scheduledTimer(withTimeInterval: 8, repeats: false) { [weak self] _ in
                Task { @MainActor in
                    guard let self, self.isAwake else { return }
                    self.isAwake = false
                    self.wakeTimedOut = UUID()
                }
            }
        }
        guard !after.isEmpty else { return }
        if ["会話開始", "会話を始めて", "音声会話", "話そう"].contains(where: { after == Self.normalize($0) }) {
            beginConversation()
            lastEvent = VoiceEvent(command: .mode("ai"))
            return
        }
        let wakeRaw = wakeWords
            .split(whereSeparator: { $0 == "," || $0 == "、" || $0 == " " || $0 == "　" })
            .map(String.init)
            .first(where: { rawText.contains($0) })
        let contentStart: String.Index = {
            if let wakeRaw, let r = rawText.range(of: wakeRaw, options: .backwards) { return r.upperBound }
            return rawText.startIndex
        }()
        switch interpret(after: after, rawText: rawText, contentStart: contentStart) {
        case .command(let command):
            fire(command)
        case .pending(let kind, let content):
            // 「表示 ○○」「質問 ○○」は本文が言い終わるのを待つ
            agentTimer?.invalidate()
            pendingShowText = content
            pendingKind = kind
            settleTimer?.invalidate()
            settleTimer = Timer.scheduledTimer(withTimeInterval: 1.5, repeats: false) { [weak self] _ in
                Task { @MainActor in self?.flushPendingShow() }
            }
        case .none:
            scheduleAgent(String(rawText[contentStart...]))
        }
    }

    /// キーワードに当たらなかった発話を、言い終わるのを待って AI に回す。
    /// 認識は途中結果が何度も来るので、1.5 秒変わらなくなってから 1 回だけ呼ぶ。
    private func scheduleAgent(_ text: String) {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, agentTask == nil, isAgentEnabled(), interpretWithAgent != nil else { return }
        awakeTimer?.invalidate()   // 待機の時間切れより、AI の解釈を優先する
        agentTimer?.invalidate()
        agentTimer = Timer.scheduledTimer(withTimeInterval: 1.5, repeats: false) { [weak self] _ in
            Task { @MainActor in self?.runAgent(text) }
        }
    }

    private func runAgent(_ text: String) {
        guard agentTask == nil, let interpret = interpretWithAgent else { return }
        isAwake = false   // 解釈の間に届く続きの言葉で、二重に実行しない
        agentTask = Task { [weak self] in
            let commands = await interpret(text)
            guard let self else { return }
            self.agentTask = nil
            guard !Task.isCancelled else { return }
            guard let commands, !commands.isEmpty else {
                self.wakeTimedOut = UUID()   // 何もしないので、カットインを閉じる
                return
            }
            for command in commands { self.publish(command) }
            self.restartIfNeeded()
        }
    }

    private enum Interpretation {
        case command(VoiceCommand)
        case pending(kind: String, content: String)
        case none
    }

    /// ウェイクワードより後ろの語からコマンドを決める。iPhone のマイクとグラスのマイクで共用する。
    private func interpret(after: String, rawText: String, contentStart: String.Index) -> Interpretation {
        // グラスの表示のオン／オフ（「ペルソナ、オフ」「ペルソナ、オン」。語尾だけで判定して「オフィス」等を避ける）
        if ["オフ", "off", "表示オフ", "画面オフ", "ディスプレイオフ"].contains(where: { after.hasSuffix($0) }) { return .command(.displayOff) }
        if ["オン", "on", "表示オン", "画面オン", "ディスプレイオン"].contains(where: { after.hasSuffix($0) }) { return .command(.displayOn) }

        if after.contains("表示設定") { return .command(.mode("display")) }
        // 本文なしの固定語（音楽）
        if ["次ノ曲", "スキップ"].contains(where: { after.contains($0) }) { return .command(.musicNext) }
        if ["音楽止メテ", "音楽ストップ", "曲止メテ", "音楽停止"].contains(where: { after.contains($0) }) { return .command(.musicPause) }

        // 本文のあとに命令語が来るもの（「○○ 流して」「○○ 曲一覧」）
        for (kind, words) in VoiceCommand.suffixPhrases {
            for word in words {
                let normalized = Self.normalize(word)
                guard after.hasSuffix(normalized),
                      let cmdRange = rawText.range(of: word, options: .backwards),
                      contentStart <= cmdRange.lowerBound else { continue }
                let content = String(rawText[contentStart..<cmdRange.lowerBound])
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                    .trimmingCharacters(in: CharacterSet(charactersIn: "、,。を"))
                guard !content.isEmpty else { continue }
                switch kind {
                case "music": return .command(.playMusic(content))
                case "navi": return .command(.navigate(Self.cleanDestination(content)))
                default: return .command(.listSongs(content))
                }
            }
        }

        // 「表示 ○○」「質問 ○○」
        for (kind, words) in [("show", ["表示", "出して"]), ("ask", ["質問", "教えて", "聞いて"])] {
            for word in words where after.contains(Self.normalize(word)) {
                guard let rawRange = rawText.range(of: word, options: .backwards) else { continue }
                let content = String(rawText[rawRange.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
                return .pending(kind: kind, content: content)
            }
        }

        // 「ナビ 東京駅」: ナビの後ろに行き先があれば、検索して案内を始める（行き先がなければ画面切り替え）
        for word in ["ナビゲーション", "ナビ", "道案内"] where after.contains(Self.normalize(word)) {
            guard let rawRange = rawText.range(of: word, options: .backwards) else { continue }
            let content = Self.cleanDestination(String(rawText[rawRange.upperBound...]))
            if !content.isEmpty { return .pending(kind: "navi", content: content) }
        }

        for (command, words) in VoiceCommand.phrases {
            switch command {
            case .show, .ask, .navigate, .playMusic, .listSongs, .musicNext, .musicPause, .displayOff, .displayOn: continue
            default: break
            }
            if words.contains(where: { after.contains(Self.normalize($0)) }) {
                return .command(command)
            }
        }

        // モード切り替え: 「翻訳」「翻訳モード」「モード 翻訳」のどれでも通す
        for mode in Navigator.modes where mode.id != "usage" {
            if mode.words.contains(where: { after.contains(Self.normalize($0)) }) {
                return .command(.mode(mode.id))
            }
        }
        return .none
    }

    /// 行き先の言葉から、助詞や記号を落とす（「東京駅まで」→「東京駅」）
    static func cleanDestination(_ text: String) -> String {
        var t = text.trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: "、,。を は"))
        for suffix in ["まで", "へ", "に"] where t.hasSuffix(suffix) && t.count > suffix.count + 1 {
            t = String(t.dropLast(suffix.count))
            break
        }
        return t.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// ウェイクワードなしで、話された 1 文をコマンドとして実行する（グラスのマイク用）。
    /// どのコマンドにも当たらなければ AI への質問として扱う。
    func executeSpoken(_ rawText: String) {
        let text = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        switch interpret(after: Self.normalize(text), rawText: text, contentStart: text.startIndex) {
        case .command(let command):
            lastEvent = VoiceEvent(command: command)
        case .pending(let kind, let content):
            guard !content.isEmpty else { return }
            switch kind {
            case "ask": lastEvent = VoiceEvent(command: .ask(content))
            case "navi": lastEvent = VoiceEvent(command: .navigate(content))
            default: lastEvent = VoiceEvent(command: .show(content))
            }
        case .none:
            // キーワードに当たらなかった: エージェントがオンなら AI に解釈させ、だめなら従来どおり質問として扱う
            guard isAgentEnabled(), let interpret = interpretWithAgent else {
                lastEvent = VoiceEvent(command: .ask(text))
                return
            }
            Task { [weak self] in
                let commands = await interpret(text)
                guard let self else { return }
                if let commands, !commands.isEmpty {
                    for command in commands { self.lastEvent = VoiceEvent(command: command) }
                } else {
                    self.lastEvent = VoiceEvent(command: .ask(text))
                }
            }
        }
    }

    private func flushPendingShow() {
        guard let content = pendingShowText, !content.isEmpty else {
            pendingShowText = nil
            return
        }
        pendingShowText = nil
        switch pendingKind {
        case "ask": fire(.ask(content))
        case "navi": fire(.navigate(content))
        default: fire(.show(content))
        }
    }

    /// 外部の音声（グラスのマイク・文字起こし）から来た文字を、iPhone のマイクと同じ手順で解釈する
    func ingest(_ rawText: String) {
        guard isEnabled, !speaking else { return }
        transcript = rawText
        process(rawText)
    }

    /// ウェイクワードを含む文か（文字起こしからコマンドの語を除くために使う）
    func containsWakeWord(_ rawText: String) -> Bool {
        let text = Self.normalize(rawText)
        return normalizedWakeWords.contains { text.contains($0) }
    }

    /// コマンドが実行されたとき（グラスのマイク側が認識をやり直すために使う）
    var onFire: (() -> Void)?
    private var lastFireAt = Date.distantPast

    /// コマンドを発火する。iPhone とグラスの両方のマイクが同じ言葉を拾っても、二重に実行しない。
    @discardableResult
    private func publish(_ command: VoiceCommand) -> Bool {
        if let last = lastEvent?.command, last == command, Date().timeIntervalSince(lastFireAt) < 2 { return false }
        lastFireAt = Date()
        onFire?()
        lastEvent = VoiceEvent(command: command)
        return true
    }

    private func fire(_ command: VoiceCommand) {
        agentTimer?.invalidate()
        guard publish(command) else { return }
        isAwake = false
        awakeTimer?.invalidate()
        // 認識バッファをリセットして、同じ語で二重に発火しないようにする
        restartIfNeeded()
    }
}

extension VoiceController: AVSpeechSynthesizerDelegate {
    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
        let id = ObjectIdentifier(utterance)
        Task { @MainActor [weak self] in self?.finishedReading(id) }
    }

    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didCancel utterance: AVSpeechUtterance) {
        let id = ObjectIdentifier(utterance)
        Task { @MainActor [weak self] in self?.finishedReading(id) }
    }
}
