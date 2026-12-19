import AVFoundation
import Foundation

/// OpenAI Realtime API への WebSocket。イベント（JSON）を送り、届いたイベントをそのまま渡す。
@MainActor
final class RealtimeSocket {
    var onEvent: (([String: Any]) -> Void)?
    var onClose: ((String?) -> Void)?

    private var task: URLSessionWebSocketTask?
    private let urlSession = URLSession(configuration: .default)

    var isOpen: Bool { task != nil }

    func connect(model: String, key: String) {
        close()
        var comps = URLComponents(string: "wss://api.openai.com/v1/realtime")!
        comps.queryItems = [URLQueryItem(name: "model", value: model)]
        var req = URLRequest(url: comps.url!)
        req.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        let t = urlSession.webSocketTask(with: req)
        t.maximumMessageSize = 16 * 1024 * 1024
        task = t
        t.resume()
        receive(t)
    }

    private func receive(_ t: URLSessionWebSocketTask) {
        t.receive { [weak self] result in
            Task { @MainActor in
                guard let self, self.task === t else { return }
                switch result {
                case .success(let message):
                    let data: Data?
                    switch message {
                    case .string(let s): data = s.data(using: .utf8)
                    case .data(let d): data = d
                    @unknown default: data = nil
                    }
                    if let data, let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] {
                        self.onEvent?(obj)
                    }
                    self.receive(t)
                case .failure(let error):
                    self.task = nil
                    self.onClose?(error.localizedDescription)
                }
            }
        }
    }

    func send(_ event: [String: Any]) {
        guard let task, let data = try? JSONSerialization.data(withJSONObject: event),
              let text = String(data: data, encoding: .utf8) else { return }
        task.send(.string(text)) { _ in }
    }

    func close() {
        task?.cancel(with: .normalClosure, reason: nil)
        task = nil
    }
}

/// 会話の音。マイク（iPhone かグラス）を 24kHz PCM16 にして渡し、AI の声（24kHz PCM16）を鳴らす。
final class TalkAudio {
    /// 送る形式（Realtime API の audio/pcm）
    static let sendFormat = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 24_000, channels: 1, interleaved: true)!
    private static let playFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 24_000, channels: 1, interleaved: false)!

    /// 24kHz PCM16 のマイク音（音声スレッドから呼ばれる）
    var onPCM: ((Data) -> Void)?
    /// 声の大きさ 0〜1（音声スレッドから呼ばれる）
    var onLevel: ((Double) -> Void)?
    /// true のあいだはマイク音を送らない
    var muted = false

    private var engine = AVAudioEngine()
    private let player = AVAudioPlayerNode()
    private var phoneConverter: AVAudioConverter?
    private var glassConverter: AVAudioConverter?
    private var usingPhoneMic = false

    func start(phoneMic: Bool) async throws {
        if phoneMic {
            guard await AVAudioApplication.requestRecordPermission() else {
                throw TalkError("マイクが許可されていません。設定アプリで許可してください。")
            }
        }
        let session = AVAudioSession.sharedInstance()
        if phoneMic {
            // voiceChat でエコーキャンセル（スピーカーの AI の声を拾わない）
            try session.setCategory(.playAndRecord, mode: .voiceChat, options: [.defaultToSpeaker, .allowBluetoothA2DP])
        } else {
            try session.setCategory(.playback, mode: .spokenAudio, options: [])
        }
        try session.setActive(true)

        engine.stop()
        engine = AVAudioEngine()
        engine.attach(player)
        engine.connect(player, to: engine.mainMixerNode, format: Self.playFormat)
        usingPhoneMic = phoneMic
        if phoneMic {
            let input = engine.inputNode
            try? input.setVoiceProcessingEnabled(true)
            let format = input.outputFormat(forBus: 0)
            guard format.sampleRate > 0, format.channelCount > 0 else {
                throw TalkError("マイク入力が使えません。他のアプリが使用中かもしれません。")
            }
            phoneConverter = AVAudioConverter(from: format, to: Self.sendFormat)
            input.installTap(onBus: 0, bufferSize: 2048, format: format) { [weak self] buffer, _ in
                guard let self, let conv = self.phoneConverter else { return }
                self.forward(buffer, conv)
            }
        }
        engine.prepare()
        try engine.start()
        player.play()
    }

    func stop() {
        if usingPhoneMic { engine.inputNode.removeTap(onBus: 0) }
        player.stop()
        engine.stop()
        phoneConverter = nil
        glassConverter = nil
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }

    /// グラスのマイク音（16kHz PCM16）を受け取る
    func feedGlass(_ buffer: AVAudioPCMBuffer) {
        if glassConverter == nil { glassConverter = AVAudioConverter(from: buffer.format, to: Self.sendFormat) }
        guard let conv = glassConverter else { return }
        forward(buffer, conv)
    }

    private func forward(_ buffer: AVAudioPCMBuffer, _ conv: AVAudioConverter) {
        onLevel?(Listener.rms(buffer))
        guard !muted, let data = Self.convert(buffer, conv) else { return }
        onPCM?(data)
    }

    private static func convert(_ buffer: AVAudioPCMBuffer, _ conv: AVAudioConverter) -> Data? {
        let ratio = sendFormat.sampleRate / buffer.format.sampleRate
        let capacity = AVAudioFrameCount(Double(buffer.frameLength) * ratio) + 64
        guard let out = AVAudioPCMBuffer(pcmFormat: sendFormat, frameCapacity: capacity) else { return nil }
        var fed = false
        var error: NSError?
        conv.convert(to: out, error: &error) { _, status in
            if fed { status.pointee = .noDataNow; return nil }
            fed = true
            status.pointee = .haveData
            return buffer
        }
        guard error == nil, out.frameLength > 0, let p = out.int16ChannelData?[0] else { return nil }
        return Data(bytes: p, count: Int(out.frameLength) * 2)
    }

    /// AI の声（24kHz PCM16）を鳴らす
    func play(_ pcm16: Data) {
        let frames = pcm16.count / 2
        guard frames > 0, engine.isRunning,
              let buf = AVAudioPCMBuffer(pcmFormat: Self.playFormat, frameCapacity: AVAudioFrameCount(frames)),
              let dst = buf.floatChannelData?[0] else { return }
        buf.frameLength = AVAudioFrameCount(frames)
        pcm16.withUnsafeBytes { raw in
            let src = raw.bindMemory(to: Int16.self)
            for i in 0..<frames { dst[i] = Float(Int16(littleEndian: src[i])) / 32768 }
        }
        player.scheduleBuffer(buf, completionHandler: nil)
        if !player.isPlaying { player.play() }
    }

    /// 話している途中の声を止める（割り込まれたとき）
    func stopPlayback() {
        player.stop()
        if engine.isRunning { player.play() }
    }
}

struct TalkError: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}
