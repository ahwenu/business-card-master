import SwiftUI
import SaberaIOSBridge

@main
struct KuukiApp: App {
    @Environment(\.scenePhase) private var scenePhase
    @StateObject private var engine: KuukiEngine

    init() {
        Glass.bootstrap()
        _engine = StateObject(wrappedValue: KuukiEngine())
    }

    var body: some Scene {
        WindowGroup { KuukiView().environmentObject(engine).tint(Brew.caramel) }
            .onChange(of: scenePhase) { _, p in if p == .active { SaberaIOS.onAppActivated() } }
    }
}

struct KuukiView: View {
    @EnvironmentObject var e: KuukiEngine

    var body: some View {
        NavigationStack {
            List {
                Section {
                    GlassStatusCard().listRowInsets(EdgeInsets()).listRowBackground(Color.clear)
                    LensMirror(placeholder: "始めると、レンズのメーターがここにも映ります")
                        .listRowInsets(EdgeInsets()).listRowBackground(Color.clear)
                }
                Section {
                    Button(e.running ? "止める" : "空気を測り始める") { Task { e.running ? e.stop() : await e.start() } }
                    if e.running {
                        Button(e.reading_busy ? "読んでいます…" : "いま空気を読む（Claude）") { Task { await e.readAir() } }
                            .disabled(e.reading_busy)
                    }
                    if let err = e.listener.error { Text(err).font(.caption).foregroundStyle(.red) }
                    if !e.note.isEmpty { Text(e.note).font(.caption).foregroundStyle(.secondary) }
                }
                if e.running {
                    Section("いまの空気") {
                        LabeledContent("雰囲気", value: e.reading.mood)
                        LabeledContent("盛り上がり") { ProgressView(value: Double(e.reading.heat), total: 100).frame(width: 140) }
                        LabeledContent("緊張") { ProgressView(value: Double(e.reading.tension), total: 100).tint(.orange).frame(width: 140) }
                        LabeledContent("あなたの話す割合", value: "\(Int(e.myRatio * 100))%")
                        LabeledContent("沈黙", value: String(format: "%.0f 秒", min(e.silence, 999)))
                        if e.chance { Text("▶ 今が話すチャンス").bold().foregroundStyle(Brew.caramel) }
                        if !e.reading.advice.isEmpty { LabeledContent("次の一手", value: e.reading.advice) }
                        if !e.reading.topic.isEmpty { LabeledContent("話題", value: e.reading.topic) }
                    }
                    Section("聞き取り（推定の話者つき）") {
                        ForEach(Array(e.transcript.suffix(15).reversed().enumerated()), id: \.offset) { _, t in
                            Text((t.mine ? "自分: " : "相手: ") + t.text).font(.callout)
                        }
                    }
                }
                Section {
                    Toggle("自動で空気を読む", isOn: $e.autoRead)
                    Stepper("\(Int(e.readEvery)) 秒ごと", value: $e.readEvery, in: 20...180, step: 5)
                    MicSourcePicker(listener: e.listener)
                } header: { Text("設定") } footer: {
                    Text("グラスのマイクでは、かけている本人の声が大きく入ることを使って「自分」と「相手」を分けています。iPhone のマイクでは全員「相手」になります。")
                }
                Section("グラスでの操作") { Text("ダブル: 開始／いま空気を読む  長押し: 止める") }.font(.callout)
                BridgeSettingsSection()
            }
            .navigationTitle("空気メーター")
        }
    }
}
