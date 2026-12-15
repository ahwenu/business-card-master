import SwiftUI
import SaberaIOSBridge

@main
struct KanpeApp: App {
    @Environment(\.scenePhase) private var scenePhase
    @StateObject private var engine: KanpeEngine

    init() {
        Glass.bootstrap()
        _engine = StateObject(wrappedValue: KanpeEngine())
    }

    var body: some Scene {
        WindowGroup {
            TabView {
                StageView().tabItem { Label("本番", systemImage: "mic.and.signal.meter") }
                ScriptView().tabItem { Label("原稿・資料", systemImage: "doc.text") }
                KanpeSettings().tabItem { Label("設定", systemImage: "gearshape") }
            }
            .tint(Brew.caramel)
            .environmentObject(engine)
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active { SaberaIOS.onAppActivated() }
        }
    }
}

struct StageView: View {
    @EnvironmentObject var e: KanpeEngine
    @State private var manualQ = ""

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    GlassStatusCard()
                    LensMirror(placeholder: "本番を始めると、グラスと同じ表示がここに出ます")
                    ListeningBar(listener: e.listener)
                    if let err = e.listener.error { Text(err).font(.caption).foregroundStyle(.red) }

                    HStack {
                        Button {
                            Task { e.running ? e.stop() : await e.start() }
                        } label: {
                            Label(e.running ? "止める" : "本番を始める", systemImage: e.running ? "stop.fill" : "play.fill")
                                .frame(maxWidth: .infinity).padding(.vertical, 6)
                        }
                        .buttonStyle(.borderedProminent).tint(e.running ? .red : Brew.caramel)
                        Button("最初から") { e.reset() }.buttonStyle(.bordered)
                    }

                    Picker("モード", selection: Binding(get: { e.mode }, set: { e.setMode($0) })) {
                        Text("発表").tag(KanpeEngine.Mode.talk)
                        Text("質疑").tag(KanpeEngine.Mode.qa)
                    }.pickerStyle(.segmented)

                    if e.mode == .talk {
                        HStack {
                            Button("◀ 前", action: e.previous).buttonStyle(.bordered)
                            Spacer()
                            Text("\(e.index + 1) / \(e.paragraphs.count)   \(e.clock)").monospacedDigit()
                            Spacer()
                            Button("次 ▶", action: e.next).buttonStyle(.bordered)
                        }
                    } else {
                        HStack {
                            TextField("質問を入力して試す", text: $manualQ).textFieldStyle(.roundedBorder)
                            Button("考える") { let q = manualQ; manualQ = ""; Task { await e.answer(q) } }
                                .buttonStyle(.bordered).disabled(manualQ.isEmpty)
                        }
                        ForEach(e.answers) { a in
                            VStack(alignment: .leading, spacing: 4) {
                                Text(a.summary.isEmpty ? a.question : a.summary).font(.headline)
                                Text(a.question).font(.caption).foregroundStyle(.secondary)
                                if a.pending { ProgressView() }
                                ForEach(a.points, id: \.self) { Text("・" + $0).font(.callout) }
                            }
                            .padding(10).frame(maxWidth: .infinity, alignment: .leading)
                            .background(RoundedRectangle(cornerRadius: 12).fill(Color(.secondarySystemBackground)))
                        }
                    }

                    GroupBox("グラスでの操作") {
                        VStack(alignment: .leading, spacing: 4) {
                            Text("発表: タップ=次 / ダブル=前 / 長押し=質疑へ")
                            Text("質疑: ダブル=今の質問で考える / タップ=続き / 長押し=発表へ")
                            Text("原稿は話した言葉で自動で進みます").foregroundStyle(.secondary)
                        }.font(.callout).frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
                .padding()
            }
            .navigationTitle("カンペAI")
        }
    }
}

struct ScriptView: View {
    @EnvironmentObject var e: KanpeEngine
    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextEditor(text: $e.script).frame(minHeight: 260)
                } header: { Text("原稿（空行で段落を区切る）") } footer: { Text("\(e.paragraphs.count) 段落") }
                Section {
                    TextEditor(text: $e.knowledge).frame(minHeight: 200)
                } header: { Text("資料・想定問答") } footer: { Text("質疑で Claude が答えを作るときの根拠になります。仕組み・数字・工夫した点を書いておくと強いです。") }
            }
            .navigationTitle("原稿・資料")
        }
    }
}

struct KanpeSettings: View {
    @EnvironmentObject var e: KanpeEngine
    var body: some View {
        NavigationStack {
            Form {
                Section("発表") {
                    Stepper("持ち時間 \(e.minutes) 分", value: $e.minutes, in: 1...30)
                    Toggle("話した言葉で原稿を送る", isOn: $e.autoAdvance)
                }
                Section("質疑") {
                    Toggle("質問らしい文で自動で考える", isOn: $e.autoDetectQuestion)
                    Toggle("ウェブ検索も使う（遅くなる）", isOn: $e.useWeb)
                    MicSourcePicker(listener: e.listener)
                }
                BridgeSettingsSection()
                Section { Text("2026 AHWENU'S COFFEE").font(.caption).foregroundStyle(.secondary) }
            }
            .navigationTitle("設定")
        }
    }
}
