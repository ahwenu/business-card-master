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
    /// グラスのバッテリー残量（0〜100）。未取得・切断中は nil
    @Published private(set) var battery: Int?
    /// 充電中か。未取得・切断中は nil
    @Published private(set) var charging: Bool?
    private var batteryTimer: Timer?
    /// グラスに今出している文字（iPhone の画面でも同じものを見せる。発表時のミラー用）
    @Published private(set) var mirror: [String] = []
    /// グラスに今出している絵（ゲーム用）
    @Published private(set) var portrait: CGImage?
    /// 文字の代わりに画面の真ん中に出している画像（タイトル画面など）
    @Published private(set) var splash: CGImage?
    private(set) var portraitRow = 0
    func hasPortrait(at index: Int) -> Bool {
        portrait != nil && (portraitRow...portraitRow + 1).contains(index)
    }
    @Published var mirrorImage: CGImage?

    let gestures = PassthroughSubject<GlassGesture, Never>()
    let pose = PassthroughSubject<HeadPose, Never>()
    /// グラスのマイク音（16kHz PCM16 mono）を AVAudioPCMBuffer にしたもの
    var onMicBuffer: ((AVAudioPCMBuffer) -> Void)?

    private(set) var commandManager: CommandManager?
    private var client: GlassClient?

    /// グラスの表示を書き換えたときに呼ばれる（スクリーンショットを撮るアプリ向け）
    /// withImage: 画像も送った（届くまで数秒かかる）
    var onScreenChanged: ((_ withImage: Bool) -> Void)?
    func screenChanged(withImage: Bool = false) { onScreenChanged?(withImage) }

    /// グラスに今出ている画面を 1 枚もらう。640×480、1 画素 1 バイトの緑の明るさ（0〜255）。
    /// 開発用ファームウェアのグラスで、接続前にログ購読を有効にしているときだけ撮れる
    func captureScreenshot() async throws -> Data? {
        guard let client, isConnected else { return nil }
        let pixels = try await GlassScreenshotKt.captureScreenshot(client)
        return pixels?.toData()
    }
    private let manager = GlassManager.companion.shared
    private let context = IOSPlatformContext()
    private var connectionGeneration = 0
    private var listeningDevice: String?
    private var observers: [FlowObserver] = []
    private var connectionObserver: FlowObserver?
    private var pausedObserver: FlowObserver?
    /// 接続した直後に呼ぶ（各アプリのトップ画面を出すなど）
    var onConnected: (() -> Void)?

    static let pcmFormat = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 16_000, channels: 1, interleaved: true)!

    /// アプリ起動時に 1 回だけ呼ぶ。
    /// subscribeDeviceLogs: グラスの画面を撮る（captureScreenshot）ために、接続時にログを購読する。開発用ビルドだけで効く
    static func bootstrap(subscribeDeviceLogs: Bool = false) {
        #if DEBUG
        GlassesSDK.shared.setProd(isProd: false)
        GlassesSDK.shared.setSubscribeDeviceLogOnConnect(enabled: subscribeDeviceLogs)
        #else
        GlassesSDK.shared.setProd(isProd: true)
        #endif
        GlassesSDK.shared.setDevicePersistence(persistence: UserDefaultsDevicePersistence())
        SaberaIOS.initialize(productImage: UIImage(systemName: "eyeglasses")!)
        _ = Glass.shared
    }

    private var lifecycle = Set<AnyCancellable>()
    private var yielding = false
    private var autoResume: Bool {
        get { UserDefaults.standard.bool(forKey: "sabera.autoResume") }
        set { UserDefaults.standard.set(newValue, forKey: "sabera.autoResume") }
    }

    private func watchAppSwitches() {
        let center = NotificationCenter.default
        center.publisher(for: UIApplication.didEnterBackgroundNotification)
            .sink { [weak self] _ in self?.yieldConnection() }.store(in: &lifecycle)
        center.publisher(for: UIApplication.didBecomeActiveNotification)
            .sink { [weak self] _ in self?.restoreConnection() }.store(in: &lifecycle)
    }

    /// スマホを閉じたり別のアプリに移ったりしても、グラスとの接続を手放さない（名刺マスターなど裏でも動かすアプリ向け）。
    /// false のときは、裏に回ると接続を譲り、前に戻ったときにつなぎ直す
    static var keepsConnectionInBackground: () -> Bool = { false }

    private func yieldConnection() {
        guard !Self.keepsConnectionInBackground() else { return }
        guard let client, isConnected, !yielding else { return }
        yielding = true
        autoResume = true
        let task = UIApplication.shared.beginBackgroundTask(withName: "SABERA handoff")
        manager.pauseConnection(glassClient: client) { [weak self] ok, error in
            Task { @MainActor in
                defer { if task != .invalid { UIApplication.shared.endBackgroundTask(task) } }
                guard let self else { return }
                self.yielding = false
                guard ok?.boolValue == true else {
                    self.autoResume = false
                    self.lastError = error?.localizedDescription ?? "グラスの接続を譲れませんでした"
                    return
                }
                self.restoreConnection()
            }
        }
    }

    private func restoreConnection() {
        guard autoResume, !yielding, UIApplication.shared.applicationState == .active else { return }
        autoResume = false
        manager.resumeConnection { [weak self] ok, error in
            Task { @MainActor in
                if ok?.boolValue != true {
                    self?.lastError = error?.localizedDescription ?? "接続を再開できません。Bluetooth 設定でこのアプリのアクセスを確認してください。"
                }
            }
        }
    }

    private init() {
        watchAppSwitches()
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

    var hasRegisteredGlass: Bool { manager.lastConnectedDevice != nil }
    var connecting: Bool { (manager.isConnecting.value_ as? KotlinBoolean)?.boolValue == true }

    func connectForCard() {
        guard !isConnected, !isSelecting, !connecting else { return }
        if isPaused { resume(); return }
        guard let last = manager.lastConnectedDevice else { connect(); return }
        lastError = nil
        manager.connect(glassClient: last) { [weak self] error in
            Task { @MainActor in
                guard let self, !self.isConnected else { return }
                if let error { self.lastError = error.localizedDescription }
            }
        }
    }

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
        autoResume = false
        stopMic(); stopImu()
        guard let client else { return }
        manager.disconnect(glassClient: client) { _ in }
    }

    /// 別のアプリに接続を譲る（ペアリングは残る）
    func pause() {
        autoResume = false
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
        connectionGeneration += 1
        observers.forEach { $0.cancel() }
        observers.removeAll()
        client = newClient
        commandManager = newClient?.createCommandManager()
        isConnected = false
        deviceName = newClient?.deviceName ?? "未接続"
        micOn = false
        battery = nil
        charging = nil
        guard let cm = commandManager else { return }

        watch(cm.batteryLevel) { [weak self] v in
            self?.battery = (v as? KotlinInt)?.intValue
        }
        watch(cm.charging) { [weak self] v in
            self?.charging = (v as? KotlinBoolean)?.boolValue
        }

        watch(cm.connected) { [weak self] v in
            guard let flag = (v as? KotlinBoolean)?.boolValue else { return }
            guard let self, self.isConnected != flag else { return }
            self.isConnected = flag
            guard flag else {
                self.micOn = false
                self.battery = nil
                self.charging = nil
                self.batteryTimer?.invalidate()
                return
            }
            self.commandManager?.syncTime()
            self.commandManager?.requestSystemStatus()
            // 残量は 1 分ごとに取り直す
            self.batteryTimer?.invalidate()
            self.batteryTimer = Timer.scheduledTimer(withTimeInterval: 60, repeats: true) { _ in
                Task { @MainActor [weak self] in
                    guard let self, self.isConnected else { return }
                    self.commandManager?.requestSystemStatus()
                }
            }
            if let id = self.listeningDevice {
                if id == self.client?.deviceIdentifier, self.onMicBuffer != nil {
                    self.startMic()
                } else {
                    self.listeningDevice = nil
                }
            }
            self.onConnected?()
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
            guard self?.micOn == true else { return }
            self?.onMicBuffer?(buf)
        }
        watch(cm.imuData) { [weak self] v in
            guard let d = v as? CommandManagerImuData else { return }
            let spin = sqrt(Double(d.gyroXDps * d.gyroXDps + d.gyroYDps * d.gyroYDps + d.gyroZDps * d.gyroZDps))
            let ax = Double(d.accelXMilliG), ay = Double(d.accelYMilliG), az = Double(d.accelZMilliG)
            self?.pose.send(HeadPose(pitch: Double(d.pitchDegrees), yaw: Double(d.yawDegrees), time: d.timestampMs,
                                     spin: spin, accel: sqrt(ax * ax + ay * ay + az * az)))
        }
    }

    private func watch(_ flow: Kotlinx_coroutines_coreFlow, _ body: @escaping @MainActor (Any?) -> Void) {
        let generation = connectionGeneration
        let o = FlowObserver(onValue: { [weak self] v in
            Task { @MainActor in
                guard self?.connectionGeneration == generation else { return }
                body(v)
            }
        })
        observers.append(o)
        o.collect(flow)
    }

    // MARK: マイク・IMU

    func startMic() {
        guard let cm = commandManager, isConnected else { return }
        listeningDevice = client?.deviceIdentifier
        cm.startMicStreaming()
        micOn = true
    }

    func stopMic() {
        listeningDevice = nil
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
    // Optional app-specific layout. Other apps retain the fixed canvas.
    var renderRows: (() -> Void)?
    static let rowHeight = 44
    static let columns = 16.5
    static let maxRows = 8

    /// キャンバスに行を並べて出す。1 回の送信に入る量に限りがあるので、1 行ずつ送る。
    /// 画像 1 枚だけを画面の真ん中に出す（タイトル画面など）
    func showSplash(_ image: CGImage) {
        portrait = nil
        mirror = []
        splash = image
        screenChanged(withImage: true)
        if let renderRows { renderRows(); return }
        guard let cm = commandManager, isConnected else { return }
        cm.clearCanvas()
        cm.sendCanvasImage(id: 0, x: Int32(max(0, (576 - image.width) / 2)), y: Int32(max(0, (360 - image.height) / 2)),
                           width: Int32(image.width), height: Int32(image.height), grayscale: Pixels.gray(image))
    }

    func showRows(_ rows: [String], startY: Int = 0, portrait: CGImage? = nil) {
        if splash != nil { splash = nil; if isConnected { commandManager?.removeCanvasImage(id: 0) } }
        if self.portrait != nil && isConnected { commandManager?.removeCanvasImage(id: 0) }
        // 長い氏名・所属のときは文字を優先し、写真と重ねない。
        // 6行目の状態更新と最下段の操作案内には重ねない。
        let slot = portrait == nil ? nil : (0...4).first { row in
            rows.dropFirst(row).prefix(2).allSatisfy { $0.reduce(0.0) { $0 + Self.width($1) } <= 13.5 }
        }
        portraitRow = slot ?? 0
        self.portrait = slot == nil ? nil : portrait
        let fitted = rows.prefix(Self.maxRows).map { Self.clip($0, columns: Self.columns) }
        mirror = Array(fitted)
        screenChanged(withImage: self.portrait != nil)
        if let renderRows { renderRows(); return }
        guard let cm = commandManager, isConnected else { return }
        for (i, row) in fitted.enumerated() {
            let el = CommandManagerCanvasElement(id: Int32(i), x: 8, y: Int32(startY + i * Self.rowHeight),
                                                 width: hasPortrait(at: i) ? 464 : 560, height: Int32(Self.rowHeight - 2),
                                                 text: Self.clipBytes(row, 160))
            if i == 0 { cm.sendCanvas(elements: [el]) } else { cm.sendCanvasElements(elements: [el]) }
        }
        if let photo = self.portrait {
            cm.sendCanvasImage(id: 0, x: Int32(568 - photo.width), y: Int32(startY + portraitRow * Self.rowHeight + 4),
                               width: Int32(photo.width), height: Int32(photo.height), grayscale: Pixels.gray(photo))
        }
    }

    /// 1 行だけ差し替える（他はそのまま）
    func updateRow(_ index: Int, _ text: String) {
        if splash != nil { splash = nil; if isConnected { commandManager?.removeCanvasImage(id: 0) } }
        let clipped = Self.clip(text, columns: Self.columns)
        while mirror.count <= index { mirror.append("") }
        mirror[index] = clipped
        screenChanged()
        if let renderRows { renderRows(); return }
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
        portrait = nil
        mirror = Self.wrap(text, columns: Self.columns)
        screenChanged()
        guard let cm = commandManager, isConnected else { return }
        cm.enterEmptyScreenPage()
        cm.sendEmptyScreenContent(content: text)
    }

    func clear() { portrait = nil; splash = nil; mirror = []; commandManager?.clearCanvas(); screenChanged() }
    func close() { portrait = nil; splash = nil; mirror = []; commandManager?.closeCanvas() }
    func home() { portrait = nil; splash = nil; mirror = []; commandManager?.enterHomePage() }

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
