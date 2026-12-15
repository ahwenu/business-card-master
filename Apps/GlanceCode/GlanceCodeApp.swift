import SwiftUI
import SaberaIOSBridge

@main
struct GlanceCodeApp: App {
    @Environment(\.scenePhase) private var scenePhase
    @StateObject private var watcher: CodeWatcher

    init() {
        Glass.bootstrap()
        _watcher = StateObject(wrappedValue: CodeWatcher())
    }

    var body: some Scene {
        WindowGroup {
            WatchView().environmentObject(watcher).tint(Brew.caramel)
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active { SaberaIOS.onAppActivated() }
        }
    }
}

struct WatchView: View {
    @EnvironmentObject var w: CodeWatcher
    @State private var showSettings = false
    @State private var typed = ""

    var body: some View {
        NavigationStack {
            List {
                Section {
                    GlassStatusCard().listRowInsets(EdgeInsets()).listRowBackground(Color.clear)
                    LensMirror(placeholder: "見守りを始めると、グラスの表示がここにも出ます")
                        .listRowInsets(EdgeInsets()).listRowBackground(Color.clear)
                }
                Section {
                    Button {
                        w.running ? w.stop() : w.start()
                    } label: {
                        Label(w.running ? "見守りを止める" : "見守りを始める", systemImage: w.running ? "stop.fill" : "eye")
                    }
                    if !w.projects.isEmpty {
                        Picker("プロジェクト", selection: $w.project) { ForEach(w.projects, id: \.self) { Text($0) } }
                    }
                    if !w.connectionNote.isEmpty { Text(w.connectionNote).font(.caption).foregroundStyle(.red) }
                    HStack {
                        TextField("Claude Code への指示を入力", text: $typed)
                        Button("送る") { w.run(typed); typed = "" }.disabled(typed.isEmpty || !w.running)
                    }
                }
                if !w.pending.isEmpty {
                    Section("許可待ち") {
                        ForEach(w.pending) { ev in
                            VStack(alignment: .leading, spacing: 6) {
                                Text("\(ev.title) [\(ev.project)]").font(.headline)
                                Text(ev.detail).font(.system(.caption, design: .monospaced)).lineLimit(6)
                                HStack {
                                    Button("許可") { w.decide(ev.id, allow: true) }.buttonStyle(.borderedProminent).tint(.green)
                                    Button("拒否") { w.decide(ev.id, allow: false) }.buttonStyle(.bordered).tint(.red)
                                }
                            }
                        }
                    }
                }
                Section("できごと") {
                    if w.events.isEmpty { Text("まだありません").foregroundStyle(.secondary) }
                    ForEach(w.events) { ev in
                        HStack(alignment: .top) {
                            Text(ev.icon)
                            VStack(alignment: .leading, spacing: 2) {
                                Text("\(ev.title)  [\(ev.project)]").font(.subheadline.bold())
                                Text(ev.digest.isEmpty ? ev.detail : ev.digest.joined(separator: " / "))
                                    .font(.caption).foregroundStyle(.secondary).lineLimit(3)
                            }
                            Spacer()
                            Text(ev.time, style: .time).font(.caption2).foregroundStyle(.secondary)
                        }
                    }
                }
                Section("グラスでの操作") {
                    Text("許可待ち: ダブル=許可 / 長押し=拒否 / タップ=詳細")
                    Text("待機中: タップ=声で指示 → ダブル=実行")
                }.font(.callout)
            }
            .navigationTitle("グラスコード")
            .toolbar { Button { showSettings = true } label: { Image(systemName: "gearshape") } }
            .sheet(isPresented: $showSettings) {
                NavigationStack {
                    Form {
                        BridgeSettingsSection()
                        Section("表示") {
                            Toggle("長い完了報告を Claude で 3 行にする", isOn: $w.summarize)
                            MicSourcePicker(listener: w.listener)
                        }
                        Section {
                            Text("Mac 側で bridge/install-hooks.sh <プロジェクト> を一度実行すると、そのプロジェクトの Claude Code の許可待ち・完了がグラスに届きます。90 秒以内に答えないと、いつもどおりターミナルで確認になります。")
                                .font(.caption)
                        }
                        Section { Text("2026 AHWENU'S COFFEE").font(.caption).foregroundStyle(.secondary) }
                    }
                    .navigationTitle("設定")
                    .toolbar { Button("閉じる") { showSettings = false } }
                }
            }
        }
    }
}
