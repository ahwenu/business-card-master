import SwiftUI
import SaberaAppSDK

/// 調整・グラス本体の設定・デバッグ
struct AdjustView: View {
    @EnvironmentObject private var session: GlassSession
    @AppStorage("adjust.tilt") private var tilt = 20
    @AppStorage("adjust.brightness") private var brightness = 3
    @AppStorage("adjust.screenOff") private var screenOff = 30
    @AppStorage("adjust.lastSent") private var lastSent = ""
    private var adjustShown: Bool { session.adjustImageShown }
    private var angleOpen: Bool { session.angleAdjustOpen }
    @State private var adjustType: AdjustType = .home
    @State private var sent: String?
    @State private var sentCount = 0

    enum AdjustType: String, CaseIterable, Identifiable {
        case home = "ホーム", navigate = "ナビ", teleprompt = "プロンプター"
        var id: String { rawValue }
        var sdk: CommandManagerAdjustImageType {
            switch self {
            case .home: .home
            case .navigate: .navigate
            case .teleprompt: .teleprompt
            }
        }
    }

    @State private var pane = 0
    var body: some View {
        VStack(spacing: 0) {
            Picker("項目", selection: $pane) {
                Text("掛け位置").tag(0)
                Text("本体の設定").tag(1)
            }
            .pickerStyle(.segmented)
            .padding(.horizontal)
            Form {
                if pane == 0 {
                    ConnectionRequiredCard(message: "この画面の操作はすべてグラスに直接送るため、接続が必要です。")
                    Section {
                        Picker("対象画面", selection: $adjustType) { ForEach(AdjustType.allCases) { Text($0.rawValue).tag($0) } }
                            .pickerStyle(.segmented)
                        FormActionButton(title: adjustShown ? "位置合わせ画像を消す" : "位置合わせ画像を出す",
                                         icon: adjustShown ? "eye.slash" : "viewfinder", enabled: session.isConnected) {
                            let ok = session.send { cm in
                                cm.sendAdjust(status: adjustShown ? .close : .show, imageType: adjustType.sdk)
                            }
                            if ok { session.adjustImageShown.toggle() }
                        }
                        FormActionButton(title: angleOpen ? "角度調整ページを閉じる" : "角度調整ページを開く", icon: angleOpen ? "eye.slash" : "level", enabled: session.isConnected) {
                            let ok = session.send { cm in
                                if angleOpen { cm.enterHomePage() } else { cm.enterGlassAngleAdjustmentPage() }
                            }
                            if ok { session.angleAdjustOpen.toggle() }
                        }
                    } header: {
                        Text("掛け位置の調整")
                    } footer: {
                        Text("グラスの掛け位置を合わせるとき、今の画面の上に目印の画像を重ねます。")
                    }

                } else if pane == 1 {
                    Section {
                        LevelRow(title: "顔を上げる角度（度）", value: tilt, range: 0...90, step: 5) { v in
                            tilt = v; sendIfConnected("傾き \(v)°") { $0.sendWakeupTiltThreshold(degrees: Int32(v)) }
                        }
                        LevelRow(title: "明るさ", value: brightness, range: 0...10) { v in
                            brightness = v; sendIfConnected("明るさ \(v)") { $0.sendSetting(name: "BRIGHTNESS_LEVEL", value__: Int32(v)) }
                        }
                        Picker("画面が消えるまで", selection: $screenOff) {
                            ForEach([10, 15, 30, 60, 120, 300], id: \.self) { Text($0 >= 60 ? "\($0 / 60) 分" : "\($0) 秒").tag($0) }
                        }
                        .onChange(of: screenOff) { _, v in sendIfConnected("画面オフ \(v) 秒") { $0.sendSetting(name: "SCREEN_OFF_TIME", value__: Int32(v)) } }
                        if let sent {
                            Label("グラスに送りました: \(sent)", systemImage: "checkmark.circle.fill").font(.footnote).foregroundStyle(.green)
                        } else if !lastSent.isEmpty {
                            Label("最後に送った値: \(lastSent)", systemImage: "clock").font(.footnote).foregroundStyle(.secondary)
                        }
                        FormActionButton(title: "iPhone の時刻を同期", icon: "clock.arrow.2.circlepath", enabled: session.isConnected) {
                            sendIfConnected("時刻") { $0.syncTime() }
                        }
                    } header: {
                        Text("本体の設定")
                    } footer: {
                        Text("値を変えるとすぐグラスに送られます。「顔を上げる角度」は、顔を上げたときに画面が点く角度です。")
                    }

                }
            }
            .listSectionSpacing(12)
        }
        .navigationBarTitleDisplayMode(.inline)
        #if DEBUG && targetEnvironment(simulator)
        .onReceive(NotificationCenter.default.publisher(for: .init("VerifyPane"))) {
            if let index = $0.object as? Int { pane = index }
        }
        #endif
        .navigationTitle("グラス本体の調整")
        .sensoryFeedback(.success, trigger: sentCount)
    }

    private func sendIfConnected(_ label: String, _ body: (CommandManager) -> Void) {
        guard session.isConnected else { return }
        if session.send(body) {
            sent = label
            sentCount += 1
            lastSent = "\(label)（\(Date().formatted(date: .omitted, time: .shortened))）"
            Task {
                try? await Task.sleep(for: DS.sentFeedbackDuration)
                withAnimation { sent = nil }
            }
        }
    }

}
