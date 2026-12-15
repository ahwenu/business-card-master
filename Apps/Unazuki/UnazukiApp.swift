import SwiftUI
import SaberaIOSBridge

@main
struct UnazukiApp: App {
    @Environment(\.scenePhase) private var scenePhase
    @StateObject private var game: BeanGame

    init() {
        Glass.bootstrap()
        _game = StateObject(wrappedValue: BeanGame())
    }

    var body: some Scene {
        WindowGroup {
            GameView().environmentObject(game).tint(Brew.caramel)
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active { SaberaIOS.onAppActivated() }
        }
    }
}

struct GameView: View {
    @EnvironmentObject var game: BeanGame

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 16) {
                    GlassStatusCard()
                    LensMirror(placeholder: "グラスの画面がここに映ります（体験会で周りの人に見せられます）")
                    HStack(spacing: 24) {
                        stat("豆", "\(game.score)")
                        stat("ライフ", String(repeating: "♥", count: max(0, game.lives)))
                        stat("残り", "\(game.remaining)秒")
                        stat("ベスト", "\(game.best)")
                    }
                    Button {
                        game.startRound()
                    } label: {
                        Label(game.phase == .playing ? "やり直す" : "スタート", systemImage: "play.fill")
                            .frame(maxWidth: .infinity).padding(.vertical, 8)
                    }
                    .buttonStyle(.borderedProminent)
                    HStack {
                        Button { game.move(-1) } label: { Image(systemName: "arrow.left").frame(maxWidth: .infinity, minHeight: 44) }
                        Button { game.move(1) } label: { Image(systemName: "arrow.right").frame(maxWidth: .infinity, minHeight: 44) }
                    }
                    .buttonStyle(.bordered)
                    GroupBox("首の向き") {
                        VStack(alignment: .leading) {
                            Gauge(value: max(-30, min(30, game.yawOffset)), in: -30...30) { EmptyView() }
                            Text(String(format: "正面から %.0f°", game.yawOffset)).font(.caption).monospacedDigit()
                            Slider(value: $game.sensitivity, in: 5...25, step: 1) { Text("感度") }
                            Text("左右に \(Int(game.sensitivity))° 振るとレーンが変わります").font(.caption).foregroundStyle(.secondary)
                            Toggle("左右を反対にする", isOn: $game.invert)
                            Toggle("なめらか表示（画像で描く・試験的）", isOn: $game.smooth)
                        }
                    }
                    GroupBox("遊び方") {
                        VStack(alignment: .leading, spacing: 4) {
                            Text("・うなずく（またはタップ）でスタート。最初の一瞬で正面を覚えます")
                            Text("・首を左右に振ってカップ「凵」を動かす")
                            Text("・● 豆 +1 / ★ 金の豆 +5 / ▲ 石はライフ -1")
                            Text("・45 秒でおしまい。長押しで中断")
                        }.font(.callout).frame(maxWidth: .infinity, alignment: .leading)
                    }
                    Text("2026 AHWENU'S COFFEE").font(.caption2).foregroundStyle(.secondary)
                }
                .padding()
            }
            .navigationTitle("くびふりラン")
            .onAppear { game.open() }
        }
    }

    private func stat(_ label: String, _ value: String) -> some View {
        VStack {
            Text(value).font(.title3.bold()).monospacedDigit()
            Text(label).font(.caption).foregroundStyle(.secondary)
        }
    }
}
