import SwiftUI
import SaberaIOSBridge

@main
struct KubigakiApp: App {
    @Environment(\.scenePhase) private var scenePhase
    @StateObject private var game: KubigakiGame

    init() {
        Glass.bootstrap()
        _game = StateObject(wrappedValue: KubigakiGame())
    }

    var body: some Scene {
        WindowGroup { KubigakiView().environmentObject(game).tint(Brew.caramel) }
            .onChange(of: scenePhase) { _, p in if p == .active { SaberaIOS.onAppActivated() } }
    }
}

struct KubigakiView: View {
    @EnvironmentObject var g: KubigakiGame
    @State private var showSettings = false
    @State private var revealTheme = false

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 14) {
                    GlassStatusCard()
                    ZStack {
                        RoundedRectangle(cornerRadius: 16).fill(.black)
                        if let img = g.picture {
                            Image(decorative: img, scale: 1).resizable().interpolation(.none)
                                .aspectRatio(1, contentMode: .fit).colorMultiply(Brew.lens).padding(10)
                        } else {
                            Text("描いている線がここに映ります").foregroundStyle(.gray)
                        }
                    }
                    .aspectRatio(1, contentMode: .fit)

                    HStack {
                        Text(g.phase == .drawing ? "残り \(g.remaining) 秒" : "得点 \(g.score)").font(.title3.bold()).monospacedDigit()
                        Spacer()
                        if g.phase == .drawing {
                            Button(revealTheme ? "お題: \(g.theme)" : "お題を見る（本人だけ）") { revealTheme.toggle() }
                                .font(.callout)
                        }
                    }

                    switch g.phase {
                    case .title, .result:
                        Button { g.newRound() } label: {
                            Label(g.phase == .title ? "スタート" : "次のお題", systemImage: "pencil.tip")
                                .frame(maxWidth: .infinity).padding(.vertical, 8)
                        }.buttonStyle(.borderedProminent)
                    case .drawing:
                        HStack {
                            Button(g.penDown ? "ペンを上げる" : "ペンを下ろす") { g.togglePen() }.buttonStyle(.bordered)
                            Button("1画もどす") { g.undo() }.buttonStyle(.bordered)
                            Button("完成！") { Task { await g.guess() } }.buttonStyle(.borderedProminent)
                        }
                    case .guessing:
                        ProgressView("Claude が見ています…")
                    }

                    ForEach(g.rounds) { r in
                        HStack(alignment: .top, spacing: 12) {
                            if let img = r.image {
                                Image(decorative: img, scale: 1).resizable().frame(width: 64, height: 64)
                                    .colorMultiply(Brew.lens).background(.black).clipShape(RoundedRectangle(cornerRadius: 8))
                            }
                            VStack(alignment: .leading, spacing: 2) {
                                Text("\(r.hit ? "◎" : "×") お題: \(r.theme)").font(.headline)
                                Text(r.guesses.joined(separator: " / ")).font(.callout)
                                if !r.comment.isEmpty { Text("「\(r.comment)」").font(.caption).foregroundStyle(.secondary) }
                            }
                            Spacer()
                        }
                    }

                    GroupBox("遊び方") {
                        VStack(alignment: .leading, spacing: 4) {
                            Text("・お題はかけている人のレンズにだけ出ます")
                            Text("・首を上下左右に動かすとペン先が動きます（始めた向きが中心）")
                            Text("・タップ=ペン上げ下げ / 長押し=1画もどす / ダブル=完成")
                            Text("・Claude が3つまで答えます。1つ目で当たれば3点、2〜3つ目なら1点")
                        }.font(.callout).frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
                .padding()
            }
            .navigationTitle("くびがき")
            .toolbar { Button { showSettings = true } label: { Image(systemName: "gearshape") } }
            .onAppear { g.open() }
            .onChange(of: g.phase) { _, _ in revealTheme = false }
            .sheet(isPresented: $showSettings) {
                NavigationStack {
                    Form {
                        Section("ペン") {
                            Slider(value: $g.sensitivity, in: 2...9) { Text("感度") }
                            Text("1° で \(String(format: "%.1f", g.sensitivity)) 画素動きます").font(.caption)
                            Toggle("左右を反対にする", isOn: $g.invertX)
                            Toggle("上下を反対にする", isOn: $g.invertY)
                            Stepper("制限時間 \(g.seconds) 秒", value: $g.seconds, in: 20...120, step: 10)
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
