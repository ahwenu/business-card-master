import Foundation
import Security

/// API キー（キーチェーン）とモデル選択。
@MainActor
final class AISettings: ObservableObject {
    nonisolated static let keychainService = "com.ahwenu.sabera.ohisashi"

    @Published var keys: [Provider: String] {
        didSet {
            for provider in Provider.allCases {
                Keychain.set(keys[provider] ?? "", for: provider.keychainKey)
            }
        }
    }
    @Published var provider: Provider {
        didSet { UserDefaults.standard.set(provider.rawValue, forKey: "ai.provider") }
    }
    @Published var model: String {
        didSet { UserDefaults.standard.set(model, forKey: "ai.model") }
    }
    @Published var systemPrompt: String {
        didSet { UserDefaults.standard.set(systemPrompt, forKey: "ai.systemPrompt") }
    }
    /// 音声コマンドの解釈に AI エージェントを使うか。キーワードに当たらなかった発話だけが対象。
    @Published var agentEnabled: Bool {
        didSet { UserDefaults.standard.set(agentEnabled, forKey: "ai.agentEnabled") }
    }
    @Published var dashScopeHost: String {
        didSet { UserDefaults.standard.set(dashScopeHost, forKey: "ai.dashScopeHost") }
    }
    /// プロバイダーごとに取得済みのモデル一覧
    @Published var fetchedModels: [Provider: [String]] {
        didSet {
            let raw = Dictionary(uniqueKeysWithValues: fetchedModels.map { ($0.key.rawValue, $0.value) })
            UserDefaults.standard.set(raw, forKey: "ai.fetchedModels")
        }
    }

    static let defaultSystemPrompt = """
    あなたはスマートグラスに表示される短い回答を返すアシスタントです。回答は日本語で、2〜3 文、120 文字以内にまとめてください。箇条書きや見出し、絵文字、マークダウン記法は使わないでください。
    """

    init() {
        var loaded: [Provider: String] = [:]
        for provider in Provider.allCases {
            loaded[provider] = Keychain.get(provider.keychainKey) ?? ""
        }
        keys = loaded
        let d = UserDefaults.standard
        provider = Provider(rawValue: d.string(forKey: "ai.provider") ?? "") ?? .anthropic
        model = d.string(forKey: "ai.model") ?? ""
        systemPrompt = d.string(forKey: "ai.systemPrompt") ?? Self.defaultSystemPrompt
        agentEnabled = d.bool(forKey: "ai.agentEnabled")
        dashScopeHost = d.string(forKey: "ai.dashScopeHost") ?? "https://dashscope-intl.aliyuncs.com"
        let rawModels = d.dictionary(forKey: "ai.fetchedModels") as? [String: [String]] ?? [:]
        fetchedModels = Dictionary(uniqueKeysWithValues: rawModels.compactMap { key, value in
            Provider(rawValue: key).map { ($0, value) }
        })
        if model.isEmpty { model = provider.defaultModel }
    }

    func key(for provider: Provider) -> String {
        (keys[provider] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    func hasKey(_ provider: Provider) -> Bool { !key(for: provider).isEmpty }

    /// エージェントが使うプロバイダーとモデル。解釈に高い性能は要らないので、最も安い Gemini Flash-Lite に固定する。
    static let agentProvider = Provider.google
    static let agentModel = "gemini-3.5-flash-lite"

    /// エージェントを今使えるか（設定がオンで、Gemini のキーが入っている）
    var agentAvailable: Bool { agentEnabled && hasKey(Self.agentProvider) }

    /// キーが入っているプロバイダー
    var configuredProviders: [Provider] { Provider.allCases.filter(hasKey) }

    func models(for provider: Provider) -> [String] {
        let fetched = fetchedModels[provider] ?? []
        return fetched.isEmpty ? provider.defaultModels : fetched
    }

    func selectProvider(_ newProvider: Provider) {
        provider = newProvider
        if !models(for: newProvider).contains(model) { model = newProvider.defaultModel }
    }

    func binding(for provider: Provider) -> (get: () -> String, set: (String) -> Void) {
        ({ self.keys[provider] ?? "" }, { self.keys[provider] = $0 })
    }
}

enum Keychain {
    static func set(_ value: String, for key: String) {
        let base: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
                                   kSecAttrAccount as String: key,
                                   kSecAttrService as String: AISettings.keychainService]
        SecItemDelete(base as CFDictionary)
        guard !value.isEmpty else { return }
        var add = base
        add[kSecValueData as String] = Data(value.utf8)
        add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
        SecItemAdd(add as CFDictionary, nil)
    }

    static func get(_ key: String) -> String? {
        let query: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
                                    kSecAttrAccount as String: key,
                                    kSecAttrService as String: AISettings.keychainService,
                                    kSecReturnData as String: true,
                                    kSecMatchLimit as String: kSecMatchLimitOne]
        var out: AnyObject?
        guard SecItemCopyMatching(query as CFDictionary, &out) == errSecSuccess, let data = out as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }
}
