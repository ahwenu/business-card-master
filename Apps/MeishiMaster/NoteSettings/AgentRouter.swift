import Foundation

/// キーワードに当たらなかった発話を AI（関数呼び出し）で解釈して、実行する VoiceCommand を決める。
/// 実行は従来どおり CommandRouter.dispatch に任せる。AI は「何をするか」を選ぶだけ。
@MainActor
final class AgentRouter {
    private let settings: AISettings

    init(settings: AISettings) { self.settings = settings }

    var isAvailable: Bool { settings.agentAvailable }

    /// 発話を解釈する。
    /// - Returns: 実行するコマンド（空なら「操作ではない」）。使えない・失敗したときは nil。
    func interpret(_ text: String, context: String) async -> [VoiceCommand]? {
        guard isAvailable else { return nil }
        let client = ProviderClient(AISettings.agentProvider, settings: settings)
        do {
            let calls = try await client.callFunctions(
                model: AISettings.agentModel,
                system: Self.system,
                user: "【現在の状態】\n\(context)\n\n【発話】\n\(text)",
                functions: Self.functions)
            return calls.prefix(3).compactMap(Self.command(from:))
        } catch {
            return nil
        }
    }

    // MARK: 道具の定義

    private static let system = """
    あなたはスマートグラス用アプリ「名刺マスター」の音声操作の解釈係です。\
    発話は音声認識の結果なので、誤変換や言い淀みがあり得ます。意図を汲んで、必ず関数を呼んで答えてください。
    - 操作の依頼なら、合う関数を呼ぶ。1 つの発話に複数の依頼があれば、言われた順に呼ぶ（最大 3 つ）。
    - 質問や調べものなら ask_ai を呼ぶ。
    - 独り言、周りの会話、意味のない言葉など、操作の意図が読み取れないときは ignore を呼ぶ。
    - 「次」「止めて」のような短い指示は【現在の状態】で判断する。

    """

    private static func text(_ description: String) -> JSON { ["type": "string", "description": description] }
    private static func choice(_ description: String, _ values: [String]) -> JSON {
        ["type": "string", "description": description, "enum": values]
    }
    private static func params(_ properties: JSON) -> JSON {
        ["type": "object", "properties": properties, "required": Array(properties.keys)]
    }

    private static let modeIDs = Navigator.modes.map(\.id).filter { $0 != "usage" }

    private static let functions: [ProviderClient.FunctionSpec] = [
        .init(name: "teleprompter_control", description: "名刺をめくる、聞き取りを開始・停止する",
              parameters: params(["action": choice("操作", ["play", "pause", "next", "previous", "restart"])])),
        .init(name: "open_mode",
              description: "アプリの機能（モード）を開く。" + Navigator.modes.filter { $0.id != "usage" }.map { "\($0.id)=\($0.title)" }.joined(separator: " "),
              parameters: params(["mode": choice("開く機能", modeIDs)])),
        .init(name: "display", description: "グラスの表示をオン／オフする",
              parameters: params(["state": choice("状態", ["on", "off"])])),
        .init(name: "font_size", description: "グラスの文字の大きさを変える",
              parameters: params(["direction": choice("方向", ["larger", "smaller"])])),
        .init(name: "show_usage", description: "Claude / Codex の使用量（残量）をグラスに出す", parameters: nil),
        .init(name: "show_menu", description: "音声でできることの一覧をグラスに出す", parameters: nil),
        .init(name: "go_home", description: "今の表示を閉じてホーム（トップ）画面に戻る", parameters: nil),
        .init(name: "show_text", description: "指定された文字をそのままグラスに表示する",
              parameters: params(["text": text("表示する文字")])),
        .init(name: "ask_ai", description: "質問や調べものを AI アシスタントに聞いて、答えをグラスに出す",
              parameters: params(["question": text("質問の内容")])),
        .init(name: "ignore", description: "操作の依頼ではない発話（独り言・雑談・聞き取れない言葉）のとき何もしない", parameters: nil),
    ]

    /// 関数呼び出しを VoiceCommand に直す。値が不正なものは捨てる。
    private static func command(from call: ProviderClient.FunctionCall) -> VoiceCommand? {
        func arg(_ key: String) -> String {
            (call.args[key] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        }
        switch call.name {
        case "navigate": return arg("destination").isEmpty ? nil : .navigate(arg("destination"))
        case "play_music": return arg("query").isEmpty ? nil : .playMusic(arg("query"))
        case "list_songs": return arg("artist").isEmpty ? nil : .listSongs(arg("artist"))
        case "music_control":
            switch arg("action") {
            case "pause": return .musicPause
            case "next": return .musicNext
            default: return nil
            }
        case "teleprompter_control":
            switch arg("action") {
            case "play": return .play
            case "pause": return .pause
            case "next": return .next
            case "previous": return .previous
            case "restart": return .restart
            default: return nil
            }
        case "open_mode": return Navigator.mode(for: arg("mode")) == nil ? nil : .mode(arg("mode"))
        case "display":
            switch arg("state") {
            case "on": return .displayOn
            case "off": return .displayOff
            default: return nil
            }
        case "font_size":
            switch arg("direction") {
            case "larger": return .fontLarger
            case "smaller": return .fontSmaller
            default: return nil
            }
        case "show_usage": return .usage
        case "show_menu": return .menu
        case "go_home": return .home
        case "show_text": return arg("text").isEmpty ? nil : .show(arg("text"))
        case "ask_ai": return arg("question").isEmpty ? nil : .ask(arg("question"))
        default: return nil
        }
    }
}
