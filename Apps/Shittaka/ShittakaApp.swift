import SwiftUI
import SaberaIOSBridge

@main
struct ShittakaApp: App {
    @Environment(\.scenePhase) private var scenePhase
    @StateObject private var engine: ShittakaEngine

    init() {
        Glass.bootstrap()
        _engine = StateObject(wrappedValue: ShittakaEngine())
    }

    var body: some Scene {
        WindowGroup { ShittakaView().environmentObject(engine).tint(Brew.caramel) }
            .onChange(of: scenePhase) { _, p in if p == .active { SaberaIOS.onAppActivated() } }
    }
}

struct ShittakaView: View {
    @EnvironmentObject var e: ShittakaEngine
    @State private var testText = "うちはオンプレからEKSに移してFinOpsも回してます"

    var body: some View {
        NavigationStack {
            List {
                Section {
                    GlassStatusCard().listRowInsets(EdgeInsets()).listRowBackground(Color.clear)
                    LensMirror(placeholder: "知らない言葉が出ると、ここにも出ます")
                        .listRowInsets(EdgeInsets()).listRowBackground(Color.clear)
                    ListeningBar(listener: e.listener)
                }
                Section {
                    Button(e.running ? "止める" : "聞き始める") { Task { e.running ? e.stop() : await e.start() } }
                    if e.busy { ProgressView("言葉を拾っています…") }
                    if let err = e.listener.error { Text(err).font(.caption).foregroundStyle(.red) }
                    if !e.note.isEmpty { Text(e.note).font(.caption).foregroundStyle(.secondary) }
                }
                Section {
                    TextField("自分が知っていること・知らないこと", text: $e.profile, axis: .vertical).lineLimit(2...5)
                } header: { Text("あなたのプロフィール") } footer: {
                    Text("これをもとに「この人は知らなさそうな言葉」だけを拾います。")
                }
                Section("声を使わずに試す") {
                    TextField("会話の一文", text: $testText, axis: .vertical)
                    Button("この文で拾う") { Task { await e.ask(testText) } }.disabled(e.busy)
                }
                Section("拾った言葉") {
                    if e.terms.isEmpty { Text("まだありません").foregroundStyle(.secondary) }
                    ForEach(e.terms) { t in
                        VStack(alignment: .leading, spacing: 3) {
                            Text(t.term).font(.headline)
                            Text(t.gloss)
                            Text("相づち:「\(t.aizuchi)」").font(.callout).foregroundStyle(Brew.caramel)
                            if !t.detail.isEmpty { Text(t.detail).font(.caption).foregroundStyle(.secondary) }
                        }
                    }
                }
                Section("グラスでの操作") { Text("タップ: 次の言葉 / ダブル: くわしく / 長押し: 止める") }.font(.callout)
                Section("マイク") { MicSourcePicker(listener: e.listener) }
                BridgeSettingsSection()
            }
            .navigationTitle("しったか")
        }
    }
}
