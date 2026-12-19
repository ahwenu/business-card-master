import Combine
import UIKit
import Foundation
import SaberaAppSDK
struct GestureLogEntry: Identifiable {
    let id = UUID()
    let date: Date
    let name: String
}

/// グラスとの接続状態と CommandManager を 1 か所で持つ。
@MainActor
final class GlassSession: ObservableObject {
    @Published private(set) var isConnected = false
    @Published private(set) var isSelecting = false
    @Published private(set) var gestures: [GestureLogEntry] = []
    @Published var adjustImageShown = false
    @Published var angleAdjustOpen = false

    lazy var usage = UsageStore()
    private let glass = Glass.shared
    private var subscriptions = Set<AnyCancellable>()
    var hasLastDevice: Bool { GlassManager.companion.shared.hasLastConnectedDevice }
    var deviceName: String { glass.deviceName }
    func selectAndConnect() { glass.connectForCard() }
    init() {
        glass.$isSelecting.assign(to: &$isSelecting)
        glass.$isConnected.sink { [weak self] connected in
            guard let self else { return }
            self.isConnected = connected
            if connected { self.applyGlassSettings() }
            else { self.adjustImageShown = false; self.angleAdjustOpen = false; self.glassSettingsPageShown = false }
        }.store(in: &subscriptions)
        glass.gestures.sink { [weak self] gesture in
            guard let self else { return }
            self.gestures.insert(.init(date: Date(), name: gesture.rawValue), at: 0)
            self.gestures = Array(self.gestures.prefix(100))
        }.store(in: &subscriptions)
    }
    func clearGestures() { gestures.removeAll() }
    @discardableResult func send(_ body: (CommandManager) -> Void) -> Bool {
        guard isConnected, let cm = glass.commandManager else { return false }
        body(cm)
        return true
    }
    func showUsage(lines: [String]) -> Bool {
        glass.showRows(lines)
        return isConnected
    }
    static let fontSizeKey = "FONT_SIZE"
    static let fontSizeRange: ClosedRange<Int> = 0...6
    static let levelRange: ClosedRange<Int> = 0...20
    private let fontSizeDefaultsKey = "com.ahwenu.sabera.ohisashi.fontSize"

    @Published var fontSize: Int = UserDefaults.standard.object(forKey: "com.ahwenu.sabera.ohisashi.fontSize") as? Int ?? 1
    @Published var displayHeight: Int = UserDefaults.standard.object(forKey: "com.ahwenu.sabera.ohisashi.displayHeight") as? Int ?? 5 {
        didSet { UserDefaults.standard.set(displayHeight, forKey: "com.ahwenu.sabera.ohisashi.displayHeight") }
    }
    @Published var displayDistance: Int = UserDefaults.standard.object(forKey: "com.ahwenu.sabera.ohisashi.displayDistance") as? Int ?? 5 {
        didSet { UserDefaults.standard.set(displayDistance, forKey: "com.ahwenu.sabera.ohisashi.displayDistance") }
    }
    @Published var glassSettingsPageShown = false

    /// グラスの文字サイズを変える。接続時にも同じ値を送り直す。
    @discardableResult
    func setFontSize(_ size: Int) -> Bool {
        let clamped = min(max(size, Self.fontSizeRange.lowerBound), Self.fontSizeRange.upperBound)
        fontSize = clamped
        UserDefaults.standard.set(clamped, forKey: fontSizeDefaultsKey)
        return send { $0.sendSetting(name: Self.fontSizeKey, value__: Int32(clamped)) }
    }

    func stepFontSize(_ delta: Int) {
        setFontSize(fontSize + delta)
    }

    @discardableResult
    func setDisplayHeight(_ level: Int) -> Bool {
        displayHeight = min(max(level, Self.levelRange.lowerBound), Self.levelRange.upperBound)
        return send { $0.sendSetting(name: "DISPLAY_HEIGHT_LEVEL", value__: Int32(displayHeight)) }
    }

    @discardableResult
    func setDisplayDistance(_ level: Int) -> Bool {
        displayDistance = min(max(level, Self.levelRange.lowerBound), Self.levelRange.upperBound)
        return send { $0.sendSetting(name: "DISPLAY_DISTANCE_LEVEL", value__: Int32(displayDistance)) }
    }

    /// 接続直後に保存済みの表示設定をまとめて送る
    func applyGlassSettings() {
        send { cm in
            cm.sendSetting(name: Self.fontSizeKey, value__: Int32(fontSize))
            cm.sendSetting(name: "DISPLAY_HEIGHT_LEVEL", value__: Int32(displayHeight))
            cm.sendSetting(name: "DISPLAY_DISTANCE_LEVEL", value__: Int32(displayDistance))
        }
    }

    /// グラス本体の設定画面を出す / 閉じる（現在値の確認用）
    func toggleGlassSettingsPage() {
        let show = !glassSettingsPageShown
        if send({ $0.sendSettingPageVisibility(show: show) }) { glassSettingsPageShown = show }
    }

    /// 任意の設定キーを送る（上級者向け・値の範囲を探るため）
    enum SettingValue { case int(Int32), bool(Bool), string(String) }
    @discardableResult
    func sendRawSetting(key: String, value: SettingValue) -> Bool {
        send { cm in
            switch value {
            case .int(let v): cm.sendSetting(name: key, value__: v)
            case .bool(let v): cm.sendSetting(name: key, value: v)
            case .string(let v): cm.sendSetting(name: key, value___: v)
            }
        }
    }

    static let settingKeys = ["FONT_SIZE", "DISPLAY_HEIGHT_LEVEL", "DISPLAY_DISTANCE_LEVEL", "BRIGHTNESS_LEVEL", "BRIGHTNESS_AUTO",
                              "SCREEN_OFF_TIME", "INSCRIPTION_MODE", "MESSAGE_DISPLAY_MODE", "MESSAGE_DISPLAY_TIME",
                              "NOTIFICATION_DISPLAY_TIME", "NOTIFICATION_CONTENT_MASK", "LANGUAGE_TYPE", "AR_SYSTEM_MODE"]

    // MARK: 表示領域（アプリが描くキャンバス系の画面をディスプレイ内のどこに・どの大きさで出すか）

    struct Viewport: Codable, Equatable {
        var offsetX: Int = 0        // 0...288
        var offsetY: Int = 0        // 0...180
        var scalePercent: Int = 100 // 40...100

        static let canvasWidth = 576
        static let canvasHeight = 360

        var width: Int { Self.canvasWidth * scalePercent / 100 }
        var height: Int { Self.canvasHeight * scalePercent / 100 }
        /// 小さくした分だけ動かせる。100% のときは動かせない。
        var maxOffsetX: Int { Self.canvasWidth - width }
        var maxOffsetY: Int { Self.canvasHeight - height }

        /// 大きさに合わせて位置を範囲内に収める
        func clamped() -> Viewport {
            var v = self
            v.scalePercent = min(100, max(40, scalePercent))
            v.offsetX = min(max(0, offsetX), v.maxOffsetX)
            v.offsetY = min(max(0, offsetY), v.maxOffsetY)
            return v
        }

        /// 576×360 基準の座標を表示領域に写す
        func map(x: Int, y: Int, w: Int, h: Int) -> (x: Int, y: Int, w: Int, h: Int) {
            let s = Double(scalePercent) / 100
            let v = clamped()
            let nx = min(Self.canvasWidth - 1, v.offsetX + Int(Double(x) * s))
            let ny = min(Self.canvasHeight - 1, v.offsetY + Int(Double(y) * s))
            let nw = max(8, min(Self.canvasWidth - nx, Int(Double(w) * s)))
            let nh = max(8, min(Self.canvasHeight - ny, Int(Double(h) * s)))
            return (nx, ny, nw, nh)
        }
    }

    @Published var viewport: Viewport = {
        if let data = UserDefaults.standard.data(forKey: "com.ahwenu.sabera.ohisashi.viewport"),
           let v = try? JSONDecoder().decode(Viewport.self, from: data) { return v }
        return Viewport()
    }() {
        didSet {
            let fixed = viewport.clamped()
            if fixed != viewport { viewport = fixed }
            UserDefaults.standard.set(try? JSONEncoder().encode(viewport), forKey: "com.ahwenu.sabera.ohisashi.viewport")
        }
    }

    /// 操作がないまま経つと、グラスをこのアプリのトップ画面に戻す秒数（0 で戻さない）
    @Published var idleSeconds: Int = UserDefaults.standard.object(forKey: "com.ahwenu.sabera.ohisashi.idleSeconds") as? Int ?? 30 {
        didSet { UserDefaults.standard.set(idleSeconds, forKey: "com.ahwenu.sabera.ohisashi.idleSeconds") }
    }
    @Published var textPitch: Int = UserDefaults.standard.object(forKey: "com.ahwenu.sabera.ohisashi.textPitch") as? Int ?? 44 {
        didSet { UserDefaults.standard.set(textPitch, forKey: "com.ahwenu.sabera.ohisashi.textPitch") }
    }
    @Published var cutInEnabled: Bool = UserDefaults.standard.object(forKey: "com.ahwenu.sabera.ohisashi.cutIn") as? Bool ?? true {
        didSet { UserDefaults.standard.set(cutInEnabled, forKey: "com.ahwenu.sabera.ohisashi.cutIn") }
    }

    var isAdjustingViewport = false {
        didSet { render() }
    }
    private var idleTask: Task<Void, Never>?
    private var paging: Task<Void, Never>?
    private var answer: Task<Void, Never>?
    private var displayOn = true
    private var cutIn = false
    private weak var engine: RecallEngine?
    private let wakeStream = SpeechStream()
    private var ownsGlassMic = false
    private var micTask: Task<Void, Never>?

    func bind(_ engine: RecallEngine, _ voice: VoiceController, _ ai: AISettings, _ nav: Navigator) {
        guard self.engine == nil else { return }
        self.engine = engine
        glass.renderRows = { [weak self] in
            self?.render()
            self?.resetIdle()
        }
        // バッテリー残量・充電が変わったら右上の表示だけ描き直す
        Publishers.CombineLatest(glass.$battery, glass.$charging).dropFirst().removeDuplicates { $0 == $1 }.sink { [weak self] _ in
            Task { @MainActor in self?.drawStatus() }
        }.store(in: &subscriptions)
        Publishers.CombineLatest($viewport, $textPitch).dropFirst().sink { [weak self] _ in
            Task { @MainActor in self?.render() }
        }.store(in: &subscriptions)
        $idleSeconds.dropFirst().sink { [weak self] _ in
            Task { @MainActor in self?.resetIdle() }
        }.store(in: &subscriptions)
        let agent = AgentRouter(settings: ai)
        voice.onTurn = { [weak voice] line in
            guard let voice else { return }
            if ["終了", "会話終了", "会話を終了", "終わり"].contains(line) {
                voice.endConversation()
                nav.open("connect")
            } else { voice.executeSpoken(line) }
        }
        voice.onConversationEnd = { [weak self] in self?.answer?.cancel() }
        voice.isAgentEnabled = { agent.isAvailable }
        voice.interpretWithAgent = { [weak nav] in await agent.interpret($0, context: nav?.tab ?? "") }
        voice.$lastEvent.compactMap { $0 }.sink { [weak self, weak engine, weak voice] event in
            guard let self, let engine, let voice else { return }
            self.cutIn = false
            self.render()
            self.resetIdle()
            self.run(event.command, engine, voice, ai, nav)
        }.store(in: &subscriptions)
        voice.$isAwake.sink { [weak self] awake in
            guard let self else { return }
            self.cutIn = awake && self.cutInEnabled
            self.render()
        }.store(in: &subscriptions)
        let listener = engine.listener
        engine.beforeListening = { [weak self, weak voice] in
            self?.micTask?.cancel()
            await self?.syncMic(false)
            voice?.sharedPhone = $0 == .phone
        }
        engine.afterListening = { [weak self, weak voice] running in
            if !running, let self, let voice {
                voice.sharedPhone = false
                await self.syncMic(voice.isEnabled && voice.glassWakeEnabled && self.isConnected)
            }
        }
        listener.$partial.sink { [weak voice, weak listener] text in
            guard let voice, !text.isEmpty, listener?.source == .phone || voice.glassWakeEnabled else { return }
            voice.ingest(text)
        }.store(in: &subscriptions)
        wakeStream.onPartial = { [weak voice] in voice?.ingest($0) }
        wakeStream.onError = { [weak voice] in voice?.errorMessage = $0 }
        Publishers.CombineLatest4(voice.$isEnabled, voice.$glassWakeEnabled, $isConnected, listener.$isRunning)
            .sink { [weak self, weak voice, weak listener, weak engine] enabled, wake, connected, running in
                guard let self, let voice, let listener else { return }
                voice.sharedPhone = (running && listener.source == .phone) || engine?.conversing == true
                self.micTask?.cancel()
                self.micTask = Task { @MainActor in
                    guard !Task.isCancelled else { return }
                    await self.syncMic(enabled && wake && connected && !running)
                }
            }.store(in: &subscriptions)
        // 会話モード（OpenAI Realtime）中は、音声操作と待ち受けのマイクを止めて会話モードに譲る
        engine.$conversing.dropFirst().removeDuplicates().sink { [weak self, weak voice, weak listener] on in
            guard let self, let voice, let listener else { return }
            if on { voice.endConversation() }
            voice.sharedPhone = on || (listener.isRunning && listener.source == .phone)
            self.micTask?.cancel()
            self.micTask = Task { @MainActor in
                guard !Task.isCancelled else { return }
                await self.syncMic(!on && voice.isEnabled && voice.glassWakeEnabled && self.isConnected && !listener.isRunning)
            }
        }.store(in: &subscriptions)
        // 「会話モード」と言ったら始める（音声操作のマイク・グラスのマイクで聞こえた言葉）
        voice.$transcript.sink { [weak engine] text in
            guard let engine, !engine.conversing, !text.isEmpty, ConversationMode.isStartPhrase(text) else { return }
            Task { await engine.conversation.start() }
        }.store(in: &subscriptions)
    }

    private func syncMic(_ requested: Bool) async {
        let active = requested && engine?.conversing != true
        if !active {
            wakeStream.stop()
            if ownsGlassMic && engine?.listener.isRunning != true {
                glass.onMicBuffer = nil
                glass.stopMic()
            }
            ownsGlassMic = false
        } else if !ownsGlassMic, await wakeStream.start(locale: Locale(identifier: "ja-JP")) {
            guard !Task.isCancelled, glass.isConnected, engine?.listener.isRunning == false, engine?.conversing != true else {
                wakeStream.stop()
                return
            }
            glass.onMicBuffer = { [weak wakeStream] in wakeStream?.append($0) }
            ownsGlassMic = true
            glass.startMic()
        }
    }

    private func resetIdle() {
        idleTask?.cancel()
        guard idleSeconds > 0, !glass.mirror.isEmpty, glass.mirror.first != "名刺マスター  待機中" else { return }
        idleTask = Task { [weak self, idleSeconds] in
            do { try await Task.sleep(for: .seconds(idleSeconds)) } catch { return }
            self?.engine?.showIdle()
        }
    }

    private func run(_ command: VoiceCommand, _ engine: RecallEngine, _ voice: VoiceController, _ ai: AISettings, _ nav: Navigator) {
        switch command {
        case .next: engine.gesture(.tap)
        case .previous:
            if !nav.settingsPath.isEmpty { nav.settingsPath.removeLast() }
            else { nav.open("connect"); engine.previousPage() }
        case .play: Task { await engine.start() }
        case .pause: engine.stop()
        case .restart: engine.firstPage()
        case .home: voice.endConversation(); answer?.cancel(); nav.settingsPath = []; nav.open("connect"); engine.showIdle()
        case .fontLarger: stepFontSize(1)
        case .fontSmaller: stepFontSize(-1)
        case .displayOff: displayOn = false; render()
        case .displayOn: displayOn = true; render()
        case .menu: glass.showRows(["名刺マスター", "名刺一覧・設定・調整", "表示・質問・次・戻る", "開始・停止・ホーム"])
        case .mode("usage"), .usage:
            UserDefaults.standard.set(true, forKey: "usage.showTab")
            Task { await Task.yield(); nav.open("usage"); await usage.refresh(); let lines = usage.glassLines(); glass.showRows(lines.isEmpty ? ["使用量データなし"] : lines) }
        case .mode("ai") where voice.conversing:
            if ai.hasKey(ai.provider) { nav.open("connect"); voice.say("どうぞ") }
            else { voice.endConversation(); nav.openSettings("ai") }
        case .mode(let id): nav.open(id)
        case .show(let text): nav.open("connect"); glass.showRows(Glass.wrap(text, columns: Glass.columns))
        case .ask(let text):
            guard ai.hasKey(ai.provider) else { nav.openSettings("ai"); return }
            answer?.cancel()
            nav.open("connect")
            let client = ProviderClient(ai.provider, settings: ai)
            answer = Task {
                do {
                    let reply = try await client.complete(model: ai.model, system: ai.systemPrompt, user: text, maxTokens: 256)
                    guard !Task.isCancelled else { return }
                    glass.showRows(Glass.wrap(reply, columns: Glass.columns))
                    voice.say(reply)
                } catch {
                    if !Task.isCancelled { voice.errorMessage = error.localizedDescription; nav.openSettings("voice") }
                }
            }
        default: voice.errorMessage = "この操作は名刺マスターでは利用できません。"
        }
    }

    // Keep the phone mirror intact. Wrap and cycle the physical canvas when the viewport shrinks.
    func layout(_ rows: [String], reserving portraitWidth: Int = 0) -> [[String]] {
        let pitch = max(32, min(72, textPitch))
        let capacity = min(8, max(1, viewport.height / pitch))
        let columns = Double(viewport.width - 16) / (Double(pitch) * 0.75)
        var lines: [String] = []
        for row in rows {
            let reserved = lines.count < capacity ? portraitWidth : 0
            let width = columns - Double(reserved) / (Double(pitch) * 0.75)
            lines += Glass.wrap(row, columns: max(2, width))
        }
        if lines.count > capacity { lines.removeAll(where: { $0.isEmpty }) }
        return stride(from: 0, to: lines.count, by: capacity).map { Array(lines.dropFirst($0).prefix(capacity)) }
    }

    private func render() {
        paging?.cancel()
        guard isConnected, let cm = glass.commandManager else { return }
        glass.screenChanged(withImage: (glass.splash != nil && !cutIn) || glass.portrait != nil)
        guard displayOn else { cm.clearCanvas(); return }
        if let splash = glass.splash, !cutIn {
            // タイトル画面: 表示領域の真ん中に画像を 1 枚。はみ出す値は SDK が受け付けないので収める
            shownRowCount = 0
            cm.clearCanvas()
            let w = min(splash.width, 576), h = min(splash.height, 360)
            let x = min(576 - w, max(0, viewport.offsetX + (viewport.width - w) / 2))
            let y = min(360 - h, max(0, viewport.offsetY + (viewport.height - h) / 2))
            // 画像は何パケットにも分けて送られ、途中で別の送信が入るとグラスが受信中の画像を捨てる。
            // なので右上の表示を先に描き、画像は最後に送る。送っている間は右上の書き換えも待つ
            drawStatus()
            cm.sendCanvasImage(id: 0, x: Int32(x), y: Int32(y), width: Int32(w), height: Int32(h), grayscale: Pixels.gray(splash))
            holdStatus(for: splash)
            return
        }
        let rows = cutIn ? ["▶ PERSONA ◀", "聞いています…"] : glass.mirror
        let nativeLayout = textPitch == 44 && viewport.scalePercent == 100
        let photo = cutIn ? nil : glass.portrait
        let inset = nativeLayout ? 0 : (photo?.width ?? 0)
        let pages = layout(isAdjustingViewport && rows.isEmpty ? ["名刺マスター", "表示位置の確認"] : rows,
                           reserving: inset == 0 ? 0 : inset + 8)
        guard !pages.isEmpty else { return }
        if glass.portrait != nil { cm.removeCanvasImage(id: 0) }
        draw(pages[0], photo: photo, cm: cm)
        guard pages.count > 1 else { return }
        paging = Task { [weak self] in
            var index = 0
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(3)) } catch { return }
                guard let self, self.isConnected, !self.glass.mirror.isEmpty,
                      let manager = self.glass.commandManager else { return }
                index = (index + 1) % pages.count
                if photo != nil { manager.removeCanvasImage(id: 0) }
                self.draw(pages[index], photo: index == 0 ? photo : nil, cm: manager)
            }
        }
    }

    // MARK: 右上のバッテリー・接続表示

    /// グラスのテキスト要素の ID は 0〜7 だけ（範囲外は SDK が例外を出して落ちる）。行に使っていない最後の ID を使う
    private static let statusID: Int32 = 7
    /// いま表示しているページの行数。8 行使っているページでは右上の表示を出さない
    private var shownRowCount = 0
    /// 右上に取っておく幅（px）。「100%+ ●」が入る幅
    private var statusWidth: Int { textPitch * 4 }

    /// 例: 「42% ●」。充電中は「42%+ ●」。● はスマホとつながって表示を受け取れている印
    private var statusText: String {
        let b = glass.battery.map { "\($0)%" } ?? "--%"
        return b + (glass.charging == true ? "+" : "") + " ●"
    }

    /// 名刺の写真が右上（1 行目）に出ているときは、写真を優先して右上の表示を出さない
    private var statusHidden: Bool {
        (cutIn == false && glass.portrait != nil && glass.portraitRow == 0) || shownRowCount > Int(Self.statusID)
    }

    /// 画像を送っている間は右上の表示（電池）を書き換えない。この時刻を過ぎたら描き直す
    private var statusHeldUntil = Date.distantPast
    private var statusResume: Task<Void, Never>?

    /// 画像の大きさから、送り終わるまでの目安の時間だけ右上の書き換えを止める
    private func holdStatus(for image: CGImage) {
        let seconds = min(30, 3 + Double(image.width * image.height) / 8000)
        statusHeldUntil = Date().addingTimeInterval(seconds)
        statusResume?.cancel()
        statusResume = Task { [weak self] in
            try? await Task.sleep(for: .seconds(seconds))
            guard !Task.isCancelled else { return }
            self?.drawStatus()
        }
    }

    private func drawStatus() {
        guard Date() >= statusHeldUntil else { return }
        guard isConnected, displayOn, !statusHidden, let cm = glass.commandManager else { return }
        // キャンバスは 576×360。はみ出す値は SDK が受け付けないので収める
        let x = min(575, max(0, viewport.offsetX + viewport.width - 8 - statusWidth))
        let y = min(359, max(0, viewport.offsetY))
        let w = max(1, min(statusWidth, 576 - x))
        let h = max(1, min(textPitch - 2, 360 - y))
        let el = CommandManagerCanvasElement(id: Self.statusID, x: Int32(x), y: Int32(y),
                                             width: Int32(w), height: Int32(h), text: statusText)
        cm.sendCanvasElements(elements: [el])
    }

    private func draw(_ rows: [String], photo: CGImage?, cm: CommandManager) {
        glass.screenChanged(withImage: photo != nil)   // ページ送りで書き換わったときも撮る
        let nativeLayout = textPitch == 44 && viewport.scalePercent == 100
        let photoRow = nativeLayout ? glass.portraitRow : 0
        shownRowCount = rows.count
        let columns = Double(viewport.width - 16) / (Double(max(32, min(72, textPitch))) * 0.75)
        let statusColumns = Double(statusWidth + 8) / (Double(max(32, min(72, textPitch))) * 0.75)
        for (i, row) in rows.enumerated() {
            let reserve = photo.map { nativeLayout ? (glass.hasPortrait(at: i) ? 96 : 0) : $0.width + 8 } ?? 0
            // 1 行目は右上の表示と重ならないよう短くする
            let roomForStatus = i == 0 && !statusHidden
            let text = roomForStatus ? Glass.clip(row, columns: columns - statusColumns) : row
            let width = viewport.width - 16 - reserve - (roomForStatus ? statusWidth + 8 : 0)
            let el = CommandManagerCanvasElement(id: Int32(i), x: Int32(viewport.offsetX + 8),
                y: Int32(viewport.offsetY + i * textPitch), width: Int32(max(40, width)),
                height: Int32(textPitch - 2), text: Glass.clipBytes(text, 160))
            if i == 0 { cm.sendCanvas(elements: [el]) } else { cm.sendCanvasElements(elements: [el]) }
        }
        drawStatus()
        if let photo {
            cm.sendCanvasImage(id: 0, x: Int32(viewport.offsetX + viewport.width - 8 - photo.width), y: Int32(viewport.offsetY + photoRow * textPitch + 4),
                               width: Int32(photo.width), height: Int32(photo.height), grayscale: Pixels.gray(photo))
            holdStatus(for: photo)
        }
    }
}
