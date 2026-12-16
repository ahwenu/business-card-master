import SwiftUI
import SaberaIOSBridge

@main
struct WaraiApp: App {
    @Environment(\.scenePhase) private var scenePhase
    @StateObject private var game: WaraiGame

    init() {
        Glass.bootstrap()
        _game = StateObject(wrappedValue: WaraiGame())
    }

    var body: some Scene {
        WindowGroup { WaraiView().environmentObject(game).tint(Brew.caramel) }
            .onChange(of: scenePhase) { _, p in if p == .active { SaberaIOS.onAppActivated() } }
    }
}

struct WaraiView: View {
    @EnvironmentObject var g: WaraiGame
    @State private var neta = ""
    @State private var showSettings = false

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 14) {
                    GlassStatusCard()
                    VStack(spacing: 8) {
                        Text(g.phase == .out ? "アウト！" : "生存 \(g.survived) 秒")
                            .font(.system(size: 40, weight: .heavy, design: .rounded)).monospacedDigit()
                            .foregroundStyle(g.phase == .out ? .red : .primary)
                        ProgressView(value: min(1, g.danger)) { Text("危険度") }
                            .tint(g.danger > 0.7 ? .red : (g.danger > 0.4 ? .orange : .green))
                        Text("ベスト \(g.best) 秒").font(.caption).foregroundStyle(.secondary)
                    }
                    .padding().background(RoundedRectangle(cornerRadius: 16).fill(Color(.secondarySystemBackground)))

                    switch g.phase {
                    case .title, .out:
                        Button { Task { await g.start() } } label: {
                            Label(g.phase == .title ? "スタート" : "もう一回", systemImage: "face.smiling.inverse")
                                .frame(maxWidth: .infinity).padding(.vertical, 8)
                        }.buttonStyle(.borderedProminent)
                    case .loading: ProgressView("ネタを仕込み中…")
                    case .calibrating: Text("真顔で 3 秒待ってください（基準を測っています）").font(.callout)
                    case .playing:
                        Button("終了", role: .destructive) { g.stop() }.buttonStyle(.bordered)
                    }
                    if !g.note.isEmpty { Text(g.note).font(.caption).foregroundStyle(.secondary) }

                    GroupBox("仕掛け人用：ネタを差し込む") {
                        HStack {
                            TextField("例: 部長が語尾にニャをつけ始めました", text: $neta).textFieldStyle(.roundedBorder)
                            Button("送る") { g.inject(neta); neta = "" }.buttonStyle(.borderedProminent).disabled(neta.isEmpty)
                        }
                        Text("かけている人のレンズにだけ、次のネタとして出ます。画面は本人に見せないでください。")
                            .font(.caption).foregroundStyle(.secondary)
                    }

                    if g.phase == .playing || g.phase == .out {
                        GroupBox("今のネタ（仕掛け人だけ見る）") {
                            Text(g.current).frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }

                    if !g.shown.isEmpty {
                        GroupBox("出たネタ") {
                            VStack(alignment: .leading, spacing: 4) {
                                ForEach(Array(g.shown.reversed().enumerated()), id: \.offset) { _, t in Text("・" + t).font(.callout) }
                            }.frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }
                }
                .padding()
            }
            .navigationTitle("笑ってはいけないメガネ")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { Button { showSettings = true } label: { Image(systemName: "gearshape") } }
            .onAppear { g.open() }
            .sheet(isPresented: $showSettings) {
                NavigationStack {
                    Form {
                        Section("ネタ") {
                            Picker("ジャンル", selection: $g.genre) { ForEach(WaraiGame.genres, id: \.self) { Text($0) } }
                            Stepper("切り替え \(Int(g.interval)) 秒ごと", value: $g.interval, in: 4...15)
                        }
                        Section {
                            Slider(value: $g.strictness, in: 0...1) { Text("判定") }
                            Text(g.strictness > 0.66 ? "きびしい（ちょっと揺れたらアウト）" : (g.strictness < 0.33 ? "ゆるい" : "ふつう")).font(.caption)
                            Toggle("吹き出す声も判定に使う（グラスのマイク）", isOn: $g.useMic)
                            MicSourcePicker(listener: g.listener)
                        } header: { Text("笑い判定") } footer: {
                            Text("最初の 3 秒で真顔のときの揺れと音を測り、それより大きく揺れる・音が出るとアウトに近づきます。")
                        }
                        BridgeSettingsSection()
                        Section { Text("2026 AHWENU'S COFFEE").font(.caption).foregroundStyle(.secondary) }
                    }
                    .navigationTitle("設定")
                    .toolbar { Button("閉じる") { showSettings = false } }
                }
            }
        }
    }
}
