import AVFoundation
import Combine
import Foundation
import SaberaAppSDK
import SaberaIOSBridge
import UIKit

/// iOS では Activity 相当が要らないので空のコンテキストを渡す。
final class IOSPlatformContext: PlatformContext {}

/// グラスのタッチ操作
enum GlassGesture: String { case tap = "タップ", double = "ダブルタップ", hold = "長押し" }

/// 頭の向き（IMU）。度。
struct HeadPose {
    var pitch: Double; var yaw: Double; var time: Int64
    /// 角速度の大きさ（dps）。首を振る・笑って揺れるなどの勢い
    var spin: Double = 0
    /// 加速度の大きさ（mg）。静止で約 1000
    var accel: Double = 1000
}

/// 4 つのアプリで共通に使う、グラスとの接続・表示・マイク・IMU の窓口。
@MainActor
final class Glass: ObservableObject {
    static let shared = Glass()

    @Published private(set) var isConnected = false
    @Published private(set) var isSelecting = false
    @Published private(set) var isPaused = false
    @Published private(set) var deviceName = "未接続"
    @Published var lastError: String?
    @Published private(set) var micOn = false
    @Published private(set) var lastGesture: String?
    /// グラスに今出している文字（iPhone の画面でも同じものを見せる。発表時のミラー用）
    @Published private(set) var mirror: [String] = []
    /// グラスに今出している絵（ゲーム用）
    @Published var mirrorImage: CGImage?

    let gestures = PassthroughSubject<GlassGesture, Never>()
    let pose = PassthroughSubject<HeadPose, Never>()
    /// グラスのマイク音（16kHz PCM16 mono）を AVAudioPCMBuffer にしたもの
    var onMicBuffer: ((AVAudioPCMBuffer) -> Void)?

    private(set) var commandManager: CommandManager?
    private var client: GlassClient?
    private let manager = GlassManager.companion.shared
    private let context = IOSPlatformContext()
    private var observers: [FlowObserver] = []
    private var connectionObserver: FlowObserver?
    private var pausedObserver: FlowObserver?
    /// 接続した直後に呼ぶ（各アプリのトップ画面を出すなど）
    var onConnected: (() -> Void)?

    static let pcmFormat = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 16_000, channels: 1, interleaved: true)!

    /// アプリ起動時に 1 回だけ呼ぶ
    static func bootstrap() {
        #if DEBUG
        GlassesSDK.shared.setProd(isProd: false)
        #else
        GlassesSDK.shared.setProd(isProd: true)
        #endif
        GlassesSDK.shared.setDevicePersistence(persistence: UserDefaultsDevicePersistence())
        SaberaIOS.initialize(productImage: UIImage(systemName: "eyeglasses")!)
        _ = Glass.shared
    }

    private init() {
        let c = FlowObserver(onValue: { [weak self] value in
            Task { @MainActor in self?.update(client: value as? GlassClient) }
        }, onError: { [weak self] e in Task { @MainActor in self?.lastError = e.localizedDescription } })
        connectionObserver = c
        c.collect(manager.connectedDevice)
        let p = FlowObserver(onValue: { [weak self] value in
            guard let flag = (value as? KotlinBoolean)?.boolValue else { return }
            Task { @MainActor in self?.isPaused = flag }
        })
        pausedObserver = p
        p.collect(manager.isConnectionPaused)
    }

    // MARK: 接続

    func connect() {
        if isPaused { resume(); return }
        guard !isSelecting else { return }
        isSelecting = true
        lastError = nil
        manager.showAutomaticSelectionDialog(context: context) { [weak self] _, error in
            Task { @MainActor in
                self?.isSelecting = false
                if let error { self?.lastError = error.localizedDescription }
            }
        }
    }

    func disconnect() {
        guard let client else { return }
        manager.disconnect(glassClient: client) { _ in }
    }

    /// 別のアプリに接続を譲る（ペアリングは残る）
    func pause() {
        guard let client else { return }
        stopMic(); stopImu()
        manager.pauseConnection(glassClient: client) { _, error in
            Task { @MainActor in if let error { self.lastError = error.localizedDescription } }
        }
    }

    func resume() {
        manager.resumeConnection { _, error in
            Task { @MainActor in if let error { self.lastError = error.localizedDescription } }
        }
    }

    private func update(client newClient: GlassClient?) {
        observers.forEach { $0.cancel() }
        observers.removeAll()
        client = newClient
        commandManager = newClient?.createCommandManager()
        isConnected = newClient != nil
        deviceName = newClient?.deviceName ?? "未接続"
        micOn = false
        guard let cm = commandManager else { return }

        watch(cm.connected) { [weak self] v in
            guard let flag = (v as? KotlinBoolean)?.boolValue else { return }
            self?.isConnected = flag
        }
        watch(cm.gestureEvents) { [weak self] v in
            guard let g = v as? GestureType else { return }
            let mapped: GlassGesture?
            switch g {
            case .singleTap: mapped = .tap
            case .doubleTap: mapped = .double
            case .hold: mapped = .hold
            default: mapped = nil
            }
            if let mapped {
                self?.lastGesture = mapped.rawValue
                self?.gestures.send(mapped)
            }
        }
        watch(cm.micAudio) { [weak self] v in
            guard let bytes = v as? KotlinByteArray, let buf = Self.pcmBuffer(bytes.toData()) else { return }
            self?.onMicBuffer?(buf)
        }
        watch(cm.imuData) { [weak self] v in
            guard let d = v as? CommandManagerImuData else { return }
            let spin = sqrt(Double(d.gyroXDps * d.gyroXDps + d.gyroYDps * d.gyroYDps + d.gyroZDps * d.gyroZDps))
            let ax = Double(d.accelXMilliG), ay = Double(d.accelYMilliG), az = Double(d.accelZMilliG)
            self?.pose.send(HeadPose(pitch: Double(d.pitchDegrees), yaw: Double(d.yawDegrees), time: d.timestampMs,
                                     spin: spin, accel: sqrt(ax * ax + ay * ay + az * az)))
        }
        cm.syncTime()
        onConnected?()
    }

    private func watch(_ flow: Kotlinx_coroutines_coreFlow, _ body: @escaping @MainActor (Any?) -> Void) {
        let o = FlowObserver(onValue: { v in Task { @MainActor in body(v) } })
        observers.append(o)
        o.collect(flow)
    }

    // MARK: マイク・IMU

    func startMic() {
        guard let cm = commandManager, isConnected else { return }
        cm.startMicStreaming()
        micOn = true
    }

    func stopMic() {
        guard micOn else { return }
        commandManager?.stopMicStreaming()
        micOn = false
    }

    func startImu() { commandManager?.startImuData() }
    func stopImu() { commandManager?.stopImuData() }

    nonisolated static func pcmBuffer(_ data: Data) -> AVAudioPCMBuffer? {
        let frames = AVAudioFrameCount(data.count / 2)
        guard frames > 0, let buf = AVAudioPCMBuffer(pcmFormat: pcmFormat, frameCapacity: frames) else { return nil }
        buf.frameLength = frames
        data.withUnsafeBytes { raw in
            if let src = raw.baseAddress, let dst = buf.int16ChannelData?[0] {
                memcpy(dst, src, Int(frames) * 2)
            }
        }
        return buf
    }

    // MARK: 表示

    /// 1 行の高さ（px）。グラスの文字は 1 行あたり全角で約 17 文字。
    static let rowHeight = 44
    static let columns = 16.5
    static let maxRows = 8

    /// キャンバスに行を並べて出す。1 回の送信に入る量に限りがあるので、1 行ずつ送る。
    func showRows(_ rows: [String], startY: Int = 0) {
        let fitted = rows.prefix(Self.maxRows).map { Self.clip($0, columns: Self.columns) }
        mirror = Array(fitted)
        guard let cm = commandManager, isConnected else { return }
        for (i, row) in fitted.enumerated() {
            let el = CommandManagerCanvasElement(id: Int32(i), x: 8, y: Int32(startY + i * Self.rowHeight),
                                                 width: 560, height: Int32(Self.rowHeight - 2),
                                                 text: Self.clipBytes(row, 160))
            if i == 0 { cm.sendCanvas(elements: [el]) } else { cm.sendCanvasElements(elements: [el]) }
        }
    }

    /// 1 行だけ差し替える（他はそのまま）
    func updateRow(_ index: Int, _ text: String) {
        let clipped = Self.clip(text, columns: Self.columns)
        while mirror.count <= index { mirror.append("") }
        mirror[index] = clipped
        guard let cm = commandManager, isConnected else { return }
        let el = CommandManagerCanvasElement(id: Int32(index), x: 8, y: Int32(index * Self.rowHeight),
                                             width: 560, height: Int32(Self.rowHeight - 2),
                                             text: Self.clipBytes(clipped, 160))
        cm.sendCanvasElements(elements: [el])
    }

    /// 変わった行だけ送る（ゲームなど頻繁に書き換える画面向け。ちらつかず通信も少ない）
    func patchRows(_ rows: [String]) {
        let fitted = rows.prefix(Self.maxRows).map { Self.clip($0, columns: Self.columns) }
        let old = mirror
        for (i, r) in fitted.enumerated() where i >= old.count || old[i] != r { updateRow(i, r) }
        if old.count > fitted.count { for i in fitted.count..<old.count where !old[i].isEmpty { updateRow(i, "") } }
    }

    /// 見出し＋本文（折り返し）＋フッターをキャンバスに出す
    func showCard(title: String, body: String, footer: String? = nil) {
        var rows = [title]
        let budget = Self.maxRows - 1 - (footer == nil ? 0 : 1)
        let wrapped = Self.wrap(body, columns: Self.columns)
        rows += wrapped.prefix(budget)
        if wrapped.count > budget, budget > 0 { rows[rows.count - 1] = Self.clip(rows[rows.count - 1] + "…", columns: Self.columns) }
        if let footer { rows.append(footer) }
        showRows(rows)
    }

    /// 長文用。グラスの汎用テキスト画面に出す（分割送信は SDK が行う）。
    func showLongText(_ text: String) {
        mirror = Self.wrap(text, columns: Self.columns)
        guard let cm = commandManager, isConnected else { return }
        cm.enterEmptyScreenPage()
        cm.sendEmptyScreenContent(content: text)
    }

    func clear() { mirror = []; commandManager?.clearCanvas() }
    func close() { mirror = []; commandManager?.closeCanvas() }
    func home() { mirror = []; commandManager?.enterHomePage() }

    // MARK: 文字の幅

    nonisolated static func width(_ ch: Character) -> Double {
        ch.unicodeScalars.allSatisfy { $0.isASCII } ? 0.55 : 1
    }

    nonisolated static func wrap(_ text: String, columns: Double) -> [String] {
        var out: [String] = []
        for para in text.components(separatedBy: "\n") {
            var line = ""; var w = 0.0
            for ch in para {
                let u = width(ch)
                if w + u > columns, !line.isEmpty { out.append(line); line = ""; w = 0 }
                line.append(ch); w += u
            }
            out.append(line)
        }
        return out
    }

    nonisolated static func clip(_ text: String, columns: Double) -> String {
        var out = ""; var w = 0.0
        for ch in text.replacingOccurrences(of: "\n", with: " ") {
            let u = width(ch)
            if w + u > columns { return String(out.dropLast()) + "…" }
            out.append(ch); w += u
        }
        return out
    }

    nonisolated static func clipBytes(_ text: String, _ maxBytes: Int) -> String {
        guard text.utf8.count > maxBytes else { return text }
        var out = ""; var used = 0
        for ch in text {
            let n = String(ch).utf8.count
            if used + n > maxBytes - 3 { break }
            out.append(ch); used += n
        }
        return out + "…"
    }
}

extension KotlinByteArray {
    func toData() -> Data {
        let count = Int(size)
        var out = Data(count: count)
        out.withUnsafeMutableBytes { raw in
            guard let base = raw.bindMemory(to: UInt8.self).baseAddress else { return }
            for i in 0..<count { base[i] = UInt8(bitPattern: get(index: Int32(i))) }
        }
        return out
    }

    static func from(_ bytes: [UInt8]) -> KotlinByteArray {
        let array = KotlinByteArray(size: Int32(bytes.count))
        for (i, b) in bytes.enumerated() { array.set(index: Int32(i), value: Int8(bitPattern: b)) }
        return array
    }
}
