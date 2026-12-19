import Foundation

/// ユーザー自身の API キーで直接呼ぶ AI プロバイダー（Tessera と同じ構成）。
/// リクエストは端末からプロバイダーへ直接送られ、間にサーバーは無い。
enum Provider: String, Codable, CaseIterable, Identifiable {
    case anthropic, openai, google, dashscope

    var id: String { rawValue }

    var title: String {
        switch self {
        case .anthropic: "Anthropic (Claude)"
        case .openai: "OpenAI"
        case .google: "Google Gemini"
        case .dashscope: "Alibaba Cloud Model Studio"
        }
    }

    var shortTitle: String {
        switch self {
        case .anthropic: "Claude"
        case .openai: "OpenAI"
        case .google: "Gemini"
        case .dashscope: "Qwen"
        }
    }

    var keychainKey: String { "\(rawValue)-api-key" }

    var keyPlaceholder: String {
        switch self {
        case .anthropic: "sk-ant-..."
        case .openai, .dashscope: "sk-..."
        case .google: "AIza..."
        }
    }

    var consoleURL: URL {
        switch self {
        case .anthropic: URL(string: "https://platform.claude.com/settings/keys")!
        case .openai: URL(string: "https://platform.openai.com/api-keys")!
        case .google: URL(string: "https://aistudio.google.com/apikey")!
        case .dashscope: URL(string: "https://modelstudio.console.alibabacloud.com/?tab=playground#/api-key")!
        }
    }

    /// 既定のモデル候補。モデル一覧の取得に成功したらそちらを使う。
    var defaultModels: [String] {
        switch self {
        case .anthropic: ["claude-sonnet-5-5", "claude-opus-5-5", "claude-haiku-4-5-20251001", "claude-fable-5-1"]
        case .openai: ["gpt-6-luna", "gpt-6-sol", "gpt-6-astra"]
        case .google: ["gemini-3.8-flash", "gemini-3.1-pro-preview", "gemini-3.5-flash-lite"]
        case .dashscope: ["qwen-flash", "qwen-plus", "qwen-max"]
        }
    }

    /// グラス向けの短い応答に向く軽量モデル
    var defaultModel: String { defaultModels[0] }
}
