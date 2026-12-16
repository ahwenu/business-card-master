import SwiftUI
import SaberaIOSBridge

@main
struct BoukenApp: App {
    @Environment(\.scenePhase) private var scenePhase
    @StateObject private var engine: BoukenEngine

    init() {
        Glass.bootstrap()
        _engine = StateObject(wrappedValue: BoukenEngine())
    }

    var body: some Scene {
        WindowGroup { BoukenView().environmentObject(engine).tint(Brew.caramel) }
            .onChange(of: scenePhase) { _, p in if p == .active { SaberaIOS.onAppActivated() } }
    }
}

struct BoukenView: View {
    @EnvironmentObject var e: BoukenEngine

    var body: some View {
        NavigationStack {
            List {
                Section {
                    GlassStatusCard().listRowInsets(EdgeInsets()).listRowBackground(Color.clear)
                    LensMirror(placeholder: "始めると、レンズの台詞窓がここにも映ります")
                        .listRowInsets(EdgeInsets()).listRowBackground(Color.clear)
                    ListeningBar(listener: e.listener)
                }
                Section {
                    Picker("世界観", selection: $e.style) {
                        ForEach(BoukenEngine.styles) { Text($0.title).tag($0) }
                    }
                    Toggle("動きをナレーションにする", isOn: $e.narrate)
                    Button(e.running ? "止める" : "ぼうけんを始める") {
                        Task { e.running ? e.stop() : await e.start() }
                    }
                    if let err = e.listener.error { Text(err).font(.caption).foregroundStyle(.red) }
                    if !e.note.isEmpty { Text(e.note).font(.caption).foregroundStyle(.secondary) }
                } footer: {
                    Text("Lv\(e.level)  HP \(e.hp)  けいけんち \(e.exp)。自分が話す・うなずくと経験値が入ります。")
                }
                Section("ぼうけんの きろく") {
                    if e.lines.isEmpty { Text("まだ なにも おきていない").foregroundStyle(.secondary) }
                    ForEach(e.lines) { l in
                        VStack(alignment: .leading, spacing: 2) {
                            if l.isNarration {
                                Text(l.text).italic()
                            } else {
                                Text("\(l.speaker)「\(l.text)」").opacity(l.pending ? 0.5 : 1)
                                Text(l.original).font(.caption).foregroundStyle(.secondary)
                            }
                        }
                    }
                }
                Section("グラスでの操作") {
                    Text("タップ: 世界観を変える / 長押し: 前の台詞 / ダブル: 開始・停止")
                }.font(.callout)
                Section("マイク") { MicSourcePicker(listener: e.listener) }
                BridgeSettingsSection()
            }
            .navigationTitle("ぼうけん字幕")
        }
    }
}
