import Foundation

/// 画面遷移をアプリ全体で 1 か所に持つ。音声コマンドからもタブと機能画面を切り替えられるようにする。
@MainActor
final class Navigator: ObservableObject {
    @Published var tab = "connect"
    @Published var featurePath: [String] = []
    @Published var settingsPath: [String] = []

    /// 音声で呼べるモード。id は FeaturesView の遷移先と同じ。
    struct Mode: Identifiable, Sendable {
        let id: String
        let title: String
        let words: [String]
        let tab: String
    }

    nonisolated static let modes: [Mode] = [
        Mode(id: "people", title: "名刺一覧", words: ["名刺一覧", "人物帳", "名刺"], tab: "people"),
        Mode(id: "display", title: "グラスの表示", words: ["表示設定"], tab: "settings"),
        Mode(id: "voice", title: "音声操作", words: ["音声操作"], tab: "settings"),
        Mode(id: "adjust", title: "調整", words: ["調整", "位置合わせ"], tab: "settings"),
        Mode(id: "ai", title: "AI", words: ["AI", "エーアイ", "アシスタント", "チャット"], tab: "settings"),
        Mode(id: "usage", title: "使用量", words: ["使用量", "残量", "残り"], tab: "usage"),
        Mode(id: "settings", title: "設定", words: ["設定"], tab: "settings"),
        Mode(id: "connect", title: "ホーム", words: ["接続", "ホーム画面"], tab: "connect"),
    ]

    nonisolated static func mode(for id: String) -> Mode? { modes.first { $0.id == id } }

    func open(_ id: String) {
        guard let mode = Self.mode(for: id) else { return }
        tab = mode.tab
        if mode.tab == "features" {
            featurePath = [id]
        } else {
            featurePath = []
        }
        if mode.tab == "settings" {
            settingsPath = id == "settings" ? [] : [id]
        }
    }

    /// 設定タブの中の特定ページ（"ai" / "voice" / "display" / "advanced"）を開く
    func openSettings(_ page: String) {
        tab = "settings"
        settingsPath = [page]
    }
}
