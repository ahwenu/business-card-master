import SwiftUI
import UIKit

/// 設定のトップ。項目ごとにサブページへ分け、1 画面に詰め込まない。
struct SettingsView: View {
    @EnvironmentObject private var session: GlassSession
    @EnvironmentObject private var voice: VoiceController
    @EnvironmentObject private var ai: AISettings
    @EnvironmentObject private var navigator: Navigator
    @State private var showAbout = false

    var body: some View {
        NavigationStack(path: $navigator.settingsPath) {
            List {
                Section {
                    NavigationLink(value: "display") {
                        IconRow(icon: 0, title: "グラスの表示",
                                subtitle: "文字サイズ \(session.fontSize) · 高さ \(session.displayHeight) · 距離 \(session.displayDistance)")
                    }
                    NavigationLink(value: "voice") {
                        IconRow(icon: 1, title: "音声操作",
                                subtitle: voice.isEnabled ? "オン · ウェイクワード「\(firstWakeWord)」" : "オフ")
                    }
                    NavigationLink(value: "ai") {
                        IconRow(icon: 2, title: "AI（翻訳・アシスタント）",
                                subtitle: ai.hasKey(ai.provider) ? "\(ai.provider.shortTitle) · \(ai.model)" : "API キー未設定")
                    }
                    NavigationLink(value: "adjust") {
                        IconRow(icon: 3, title: "グラス本体の調整",
                                subtitle: "掛け位置・明るさ・画面オフ時間")
                    }
                    NavigationLink(value: "gestures") {
                        IconRow(icon: 4, title: "グラスのタッチ操作ログ",
                                subtitle: session.gestures.isEmpty ? "テンプルのタップ履歴" : "\(session.gestures.count) 件")
                    }
                }
                Section {
                    NavigationLink(value: "recall") { IconRow(icon: 5, title: "名刺マスター", subtitle: "聞き取り・自動登録・Claude ブリッジ") }
                    Button { showAbout = true } label: {
                        IconRow(icon: 7, title: "このアプリについて")
                    }
                    .foregroundStyle(.primary)
                }
            }
            .navigationTitle("設定")
            .navigationBarTitleDisplayMode(.inline)
            .listSectionSpacing(12)
            .connectionChip()
            .sheet(isPresented: $showAbout) { AboutView() }
            .navigationDestination(for: String.self) { page in
                Group {
                    switch page {
                    case "display": DisplaySettingsView()
                    case "voice": VoiceSettingsView()
                    case "ai": AISettingsView()
                    case "adjust": AdjustView()
                    case "gestures": GestureLogView()
                    case "recall": RecallSettingsView()
                    default: EmptyView()
                    }
                }
                .connectionChip()
            }
        }
    }

    private var firstWakeWord: String {
        voice.wakeWords.split(whereSeparator: { "、,".contains($0) }).first.map(String.init) ?? "ペルソナ"
    }
}

// MARK: - グラスの表示

struct DisplaySettingsView: View {
    @EnvironmentObject private var session: GlassSession
    @State private var sent = 0
    @State private var sentLabel: String?

    @State private var pane = 0
    var body: some View {
        VStack(spacing: 0) {
            Picker("項目", selection: $pane) {
                Text("文字と位置").tag(0)
                Text("送信・待機").tag(1)
                Text("表示領域").tag(2)
            }
            .pickerStyle(.segmented)
            .padding(.horizontal)
            Form {
                if pane == 0 {
                    ConnectionRequiredCard(message: "値は保存され、接続した瞬間にグラスへ送られます。")
                    Section {
                        LevelRow(title: "文字サイズ", value: session.fontSize, range: GlassSession.fontSizeRange) { v in
                            if session.setFontSize(v) { mark("文字サイズ \(v)") }
                        }
                        LevelRow(title: "表示の高さ", value: session.displayHeight, range: GlassSession.levelRange) { v in
                            if session.setDisplayHeight(v) { mark("高さ \(v)") }
                        }
                        LevelRow(title: "表示の距離", value: session.displayDistance, range: GlassSession.levelRange) { v in
                            if session.setDisplayDistance(v) { mark("距離 \(v)") }
                        }
                        if let sentLabel {
                            Label("グラスに送りました: \(sentLabel)", systemImage: "checkmark.circle.fill")
                                .font(.footnote).foregroundStyle(.green)
                        }
                    } header: {
                        Text("文字と位置")
                    } footer: {
                        Text(session.isConnected ? "± を押すとすぐグラスに反映されます。見え方を確かめながら合わせてください。"
                             : "± で値を保存し、接続した瞬間にグラスへ送ります。")
                    }

                } else if pane == 1 {
                    Section {
                        FormActionButton(title: session.glassSettingsPageShown ? "グラスの設定画面を閉じる" : "グラスで現在値を確認",
                                         icon: session.glassSettingsPageShown ? "eye.slash" : "eye", enabled: session.isConnected) {
                            session.toggleGlassSettingsPage()
                        }
                        FormActionButton(title: "この設定をもう一度送る", icon: "arrow.counterclockwise", enabled: session.isConnected) {
                            session.applyGlassSettings()
                        }
                    } footer: {
                        Text("反映されていないと感じたら「もう一度送る」を押してください。")
                    }

                    Section {
                        Picker("文字の大きさ", selection: $session.textPitch) {
                            Text("小").tag(36)
                            Text("標準").tag(44)
                            Text("大").tag(52)
                            Text("特大").tag(60)
                        }
                        .pickerStyle(.segmented)
                    } header: {
                        Text("グラスに描く文字")
                    } footer: {
                        Text("名刺・近況・AI など、すべてのモードをこのアプリが表示領域の中に描きます。文字が枠からはみ出す・重なるときは「小」に、小さくて読みにくいときは「大」にしてください。変えるとすぐグラスに反映されます。")
                    }

                    Section {
                        Picker("操作がないとき", selection: $session.idleSeconds) {
                            Text("戻さない").tag(0)
                            Text("15 秒で戻る").tag(15)
                            Text("30 秒で戻る").tag(30)
                            Text("1 分で戻る").tag(60)
                            Text("2 分で戻る").tag(120)
                        }
                    } header: {
                        Text("ホーム画面に戻る")
                    } footer: {
                        Text("どのモードでも、グラスを操作しないまま時間が経つと、このアプリのトップ画面（ホーム）に戻ります。会話メモの録音中は戻りません。")
                    }

                } else if pane == 2 {
                    Section {
                        ViewportPreview(viewport: session.viewport).frame(maxWidth: 196).frame(maxWidth: .infinity)
                            .listRowInsets(EdgeInsets(top: 12, leading: 16, bottom: 4, trailing: 16))
                        SliderRow(title: "大きさ",
                                  value: Binding(get: { Double(session.viewport.scalePercent) }, set: { session.viewport.scalePercent = Int($0) }),
                                  range: 40...100, step: 5, format: { "\(Int($0))%" })
                        SliderRow(title: "横位置（右へずらす）",
                                  value: Binding(get: { Double(session.viewport.offsetX) }, set: { session.viewport.offsetX = Int($0) }),
                                  range: 0...Double(max(8, session.viewport.maxOffsetX)), step: 8,
                                  format: { _ in session.viewport.maxOffsetX == 0 ? "動かせません" : "\(session.viewport.offsetX * 100 / max(1, session.viewport.maxOffsetX))%" })
                            .disabled(session.viewport.maxOffsetX == 0)
                        SliderRow(title: "縦位置（下へずらす）",
                                  value: Binding(get: { Double(session.viewport.offsetY) }, set: { session.viewport.offsetY = Int($0) }),
                                  range: 0...Double(max(8, session.viewport.maxOffsetY)), step: 8,
                                  format: { _ in session.viewport.maxOffsetY == 0 ? "動かせません" : "\(session.viewport.offsetY * 100 / max(1, session.viewport.maxOffsetY))%" })
                            .disabled(session.viewport.maxOffsetY == 0)
                        Button {
                            // 左端が見切れる人向け: 少し小さくして右寄せ・中央
                            var v = GlassSession.Viewport()
                            v.scalePercent = 90
                            v.offsetX = v.maxOffsetX
                            v.offsetY = v.maxOffsetY / 2
                            session.viewport = v
                        } label: {
                            Label("見切れ対策（90%・右寄せ）", systemImage: "wand.and.stars")
                        }
                        Button("位置と大きさをリセット") { session.viewport = GlassSession.Viewport() }
                            .disabled(session.viewport == GlassSession.Viewport())
                    } header: {
                        Text("アプリが描く画面の位置")
                    } footer: {
                        Text("位置を動かすには、先に大きさを 100% 未満にしてください。")
                    }
                }
            }
            .listSectionSpacing(12)
        }
        .navigationBarTitleDisplayMode(.inline)
        #if DEBUG && targetEnvironment(simulator)
        .onReceive(NotificationCenter.default.publisher(for: .init("VerifyPane"))) {
            if let index = $0.object as? Int { pane = index }
        }
        #endif
        .navigationTitle("グラスの表示")
        .sensoryFeedback(.success, trigger: sent)
        .onAppear { session.isAdjustingViewport = true }
        .onDisappear { session.isAdjustingViewport = false }
    }

    private func mark(_ label: String) {
        sent += 1
        withAnimation { sentLabel = label }
        Task {
            try? await Task.sleep(for: DS.sentFeedbackDuration)
            withAnimation { sentLabel = nil }
        }
    }
}

// MARK: - 音声操作

struct VoiceSettingsView: View {
    @State private var commandPage = 0
    @EnvironmentObject private var voice: VoiceController
    @EnvironmentObject private var session: GlassSession
    @FocusState private var editingWake: Bool

    private var firstWakeWord: String {
        voice.wakeWords.split(whereSeparator: { "、,".contains($0) }).first.map(String.init) ?? "ペルソナ"
    }

    @State private var pane = 0
    var body: some View {
        VStack(spacing: 0) {
            Picker("項目", selection: $pane) {
                Text("音声").tag(0)
                Text("呼びかけ").tag(1)
                Text("指示").tag(2)
                Text("切替").tag(3)
            }
            .pickerStyle(.segmented)
            .padding(.horizontal)
            Form {
                if pane == 0 {
                    Section {
                        Toggle("音声で操作する", isOn: $voice.isEnabled)
                        if voice.isEnabled {
                            HStack(spacing: 10) {
                                Circle()
                                    .fill(voice.isAwake ? Color.orange : (voice.isListening ? Color.green : Color.secondary))
                                    .frame(width: 10, height: 10)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(voice.isAwake ? "聞き取りました。コマンドをどうぞ"
                                         : (voice.isListening ? "「\(firstWakeWord)」を待っています" : "停止中"))
                                        .font(.subheadline)
                                    if !voice.transcript.isEmpty {
                                        Text(voice.transcript).font(.footnote).foregroundStyle(.secondary).lineLimit(2)
                                    }
                                }
                            }
                            if let event = voice.lastEvent {
                                LabeledContent("最後のコマンド", value: event.command.label)
                            }
                        }
                        ErrorRow(message: voice.errorMessage)
                    } footer: {
                        Text("iPhone のマイクで聞き取ります。ウェイクワードを言ってから続けてコマンドを話してください。")
                    }

                } else if pane == 1 {
                    Section {
                        TextField("ウェイクワード", text: $voice.wakeWords)
                            .focused($editingWake)
                            .autocorrectionDisabled()
                        Toggle("グラスのマイクでも待機する", isOn: $voice.glassWakeEnabled)
                        Toggle("ウェイクワードでカットインを出す", isOn: $session.cutInEnabled)
                    } header: {
                        Text("ウェイクワード")
                    } footer: {
                        Text("カタカナで登録すると認識しやすくなります。「、」区切りで複数登録できます（例: ペルソナ、ぺるそな）。グラスのマイクでの待機中は、電池を少し多く使います。人物の聞き取り中は、聞き取り用のマイクを共用します。カットインは聞き取ったことをグラスに小さく表示する機能です。")
                    }

                } else if pane == 2 {
                    Section {
                        ForEach(Array(VoiceCommand.phrases.enumerated()).dropFirst(commandPage * 7).prefix(7), id: \.offset) { _, entry in
                            CommandRow(title: entry.command.label.replacingOccurrences(of: "「」", with: "○○"), words: entry.words)
                        }
                    } header: {
                        Picker("コマンド", selection: $commandPage) { Text("基本").tag(0); Text("表示・質問").tag(1) }.pickerStyle(.segmented)
                    } footer: {
                        Text("例: 「\(firstWakeWord)、次」「\(firstWakeWord)、表示 すぐ戻ります」「\(firstWakeWord)、質問 今日の天気は」")
                    }

                } else if pane == 3 {
                    Section {
                        ForEach(Navigator.modes) { mode in
                            CommandRow(title: mode.title, words: mode.words)
                        }
                    } header: {
                        Text("画面の切り替え")
                    } footer: {
                        Text("例: 「\(firstWakeWord)、名刺一覧」")
                    }
                }
            }
            .listSectionSpacing(12)
        }
        .navigationBarTitleDisplayMode(.inline)
        #if DEBUG && targetEnvironment(simulator)
        .onReceive(NotificationCenter.default.publisher(for: .init("VerifyPane"))) {
            if let index = $0.object as? Int { pane = index }
        }
        #endif
        .navigationTitle("音声操作")
        .keyboardDismiss($editingWake)
    }
}

private struct CommandRow: View {
    let title: String
    let words: [String]
    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(title).font(.subheadline.weight(.medium))
            Text(words.joined(separator: " ／ ")).font(.footnote).foregroundStyle(.secondary)
        }
        .listRowInsets(EdgeInsets(top: 6, leading: 16, bottom: 6, trailing: 16))
    }
}

// MARK: - AI

struct AISettingsView: View {
    @EnvironmentObject private var ai: AISettings
    @State private var fetching: Provider?
    @State private var fetchMessage: String?
    @FocusState private var editingPrompt: Bool

    @State private var pane = 0
    var body: some View {
        VStack(spacing: 0) {
            Picker("項目", selection: $pane) {
                Text("キー").tag(0)
                Text("モデル").tag(1)
                Text("音声・指示").tag(2)
            }
            .pickerStyle(.segmented)
            .padding(.horizontal)
            Form {
                if pane == 0 {
                    if ai.configuredProviders.isEmpty {
                        Section {
                            HStack(alignment: .top, spacing: 12) {
                                Image(systemName: "key.fill").font(.title2).foregroundStyle(.purple).frame(width: 32)
                                VStack(alignment: .leading, spacing: 4) {
                                    Text("まず API キーを 1 つ登録してください").font(.subheadline.weight(.semibold))
                                    Text("下の一覧からプロバイダーを選び、キーを貼り付けると音声での質問や翻訳が使えるようになります。")
                                        .font(.footnote).foregroundStyle(.secondary)
                                }
                            }
                            .padding(.vertical, 4)
                            .listRowBackground(Color.purple.opacity(0.08))
                        }
                    }

                    keysSection

                } else if pane == 1 {
                    if !ai.configuredProviders.isEmpty {
                    Section {
                        Picker("使うプロバイダー", selection: Binding(get: { ai.provider }, set: { ai.selectProvider($0) })) {
                            ForEach(Provider.allCases) { provider in
                                Text(provider.shortTitle + (ai.hasKey(provider) ? "" : "（キー未設定）")).tag(provider)
                            }
                        }
                        Picker("モデル", selection: $ai.model) {
                            ForEach(ai.models(for: ai.provider), id: \.self) { Text($0).tag($0) }
                            if !ai.models(for: ai.provider).contains(ai.model) { Text(ai.model).tag(ai.model) }
                        }
                        FormActionButton(title: "最新のモデル一覧を取得", icon: "arrow.down.circle",
                                         enabled: ai.hasKey(ai.provider) && fetching == nil, busy: fetching == ai.provider) { fetchModels(ai.provider) }
                        if let fetchMessage { Text(fetchMessage).font(.footnote).foregroundStyle(.secondary) }
                    } header: {
                        Text("使う AI")
                    } footer: {
                        Text("リクエストは iPhone から各社 API へ直接送られます。キーは端末のキーチェーンにだけ保存されます。")
                    }
                    }

                    if ai.configuredProviders.isEmpty { Text("「キー」で API キーを登録してください。") }

                } else if pane == 2 {
                    Section {
                        Toggle("音声コマンドを AI で解釈", isOn: $ai.agentEnabled)
                        if ai.agentEnabled && !ai.hasKey(AISettings.agentProvider) {
                            Label("\(AISettings.agentProvider.shortTitle) の API キーを登録すると使えます", systemImage: "exclamationmark.triangle")
                                .font(.footnote).foregroundStyle(.orange)
                        }
                    } header: {
                        Text("AI エージェント")
                    } footer: {
                        Text("ウェイクワードのあとの言葉が、決まったキーワードに当たらなかったときだけ AI が意図を読み取って実行します（「名刺一覧を開いてほしい」など）。「次」「止めて」のような短い操作は、これまでどおり AI を通さず即実行します。解釈には\(AISettings.agentModel) を使い、発話の文字が Google に送られます。")
                    }

                    Section {
                        TextEditor(text: $ai.systemPrompt)
                            .frame(minHeight: 90)
                            .font(.footnote)
                            .focused($editingPrompt)
                        Button("既定に戻す") { ai.systemPrompt = AISettings.defaultSystemPrompt }
                            .font(.footnote)
                            .disabled(ai.systemPrompt == AISettings.defaultSystemPrompt)
                    } header: {
                        Text("AI への指示（システムプロンプト）")
                    } footer: {
                        Text("グラスは表示できる文字数が少ないので、短く答えさせる指示が既定です。")
                    }
                }
            }
            .listSectionSpacing(12)
        }
        .navigationBarTitleDisplayMode(.inline)
        #if DEBUG && targetEnvironment(simulator)
        .onReceive(NotificationCenter.default.publisher(for: .init("VerifyPane"))) {
            if let index = $0.object as? Int { pane = index }
        }
        #endif
        .navigationTitle("AI")
        .keyboardDismiss($editingPrompt)
    }

    private var keysSection: some View {
        Section("API キー") {
            ForEach(Provider.allCases) { provider in
                NavigationLink {
                    ProviderKeyView(provider: provider)
                } label: {
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(provider.shortTitle)
                            if provider.shortTitle != provider.title {
                                Text(provider.title).font(.caption).foregroundStyle(.secondary)
                            }
                        }
                        Spacer()
                        if ai.hasKey(provider) {
                            StatusTag(text: "設定済み")
                        } else {
                            Text("未設定").font(.caption).foregroundStyle(.secondary)
                        }
                    }
                }
            }
        }
    }

    private func fetchModels(_ provider: Provider) {
        fetching = provider
        fetchMessage = nil
        let client = ProviderClient(provider, settings: ai)
        Task {
            do {
                let models = try await client.listModels()
                ai.fetchedModels[provider] = models
                if !models.contains(ai.model), let first = models.first { ai.model = first }
                fetchMessage = "\(models.count) 件のモデルを取得しました"
            } catch {
                fetchMessage = UserFacingError.describe(error, fallback: "モデル一覧を取得できませんでした。")
            }
            fetching = nil
        }
    }
}

/// プロバイダー 1 社分のキー入力
struct ProviderKeyView: View {
    let provider: Provider
    @EnvironmentObject private var ai: AISettings
    @Environment(\.dismiss) private var dismiss
    @State private var revealed = false
    @State private var verifying = false
    @State private var verifyResult: (ok: Bool, text: String)?
    @FocusState private var focused: Bool

    var body: some View {
        Form {
            Section {
                HStack {
                    let binding = Binding(get: { ai.keys[provider] ?? "" }, set: { ai.keys[provider] = $0 })
                    Group {
                        if revealed {
                            TextField(provider.keyPlaceholder, text: binding)
                        } else {
                            SecureField(provider.keyPlaceholder, text: binding)
                        }
                    }
                    .focused($focused)
                    .autocorrectionDisabled()
                    .textInputAutocapitalization(.never)
                    .font(.system(.body, design: .monospaced))
                    Button {
                        revealed.toggle()
                    } label: {
                        Image(systemName: revealed ? "eye.slash" : "eye")
                    }
                    .buttonStyle(.borderless)
                    .accessibilityLabel(revealed ? "キーを隠す" : "キーを表示")
                }
                if ai.hasKey(provider) {
                    StatusTag(text: "保存済み")
                } else {
                    Button {
                        if let pasted = UIPasteboard.general.string?.trimmingCharacters(in: .whitespacesAndNewlines), !pasted.isEmpty {
                            ai.keys[provider] = pasted
                        }
                    } label: {
                        Label("クリップボードから貼り付け", systemImage: "doc.on.clipboard")
                    }
                }
                if provider == .dashscope {
                    TextField("ホスト", text: $ai.dashScopeHost)
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.never)
                        .font(.footnote)
                }
            } header: {
                Text("API キー")
            } footer: {
                Text("キーはこの iPhone のキーチェーンにだけ保存され、各社の API 以外には送られません。")
            }
            Section {
                Link(destination: provider.consoleURL) {
                    Label("\(provider.shortTitle) でキーを発行する", systemImage: "safari")
                }
                if ai.hasKey(provider) {
                    Button {
                        verify()
                    } label: {
                        HStack {
                            Label("キーが使えるか確認", systemImage: "checkmark.shield")
                            if verifying { Spacer(); ProgressView() }
                        }
                    }
                    .disabled(verifying)
                    if let verifyResult {
                        Label(verifyResult.text, systemImage: verifyResult.ok ? "checkmark.circle.fill" : "xmark.circle.fill")
                            .font(.footnote)
                            .foregroundStyle(verifyResult.ok ? .green : .red)
                    }
                    Button("このプロバイダーを使う") {
                        ai.selectProvider(provider)
                        dismiss()
                    }
                    .disabled(ai.provider == provider)
                    Button("キーを削除", role: .destructive) { ai.keys[provider] = "" }
                }
            }
        }
        .navigationTitle(provider.title)
        .connectionChip()
        .keyboardDismiss($focused)
        .onChange(of: ai.keys[provider]) { _, _ in verifyResult = nil }
    }

    private func verify() {
        focused = false
        verifying = true
        verifyResult = nil
        let client = ProviderClient(provider, settings: ai)
        Task {
            do {
                let models = try await client.listModels()
                ai.fetchedModels[provider] = models
                verifyResult = (true, "使えます（モデル \(models.count) 件）")
            } catch {
                verifyResult = (false, UserFacingError.describe(error, fallback: "確認できませんでした。"))
            }
            verifying = false
        }
    }
}

// MARK: - 上級

struct AdvancedSettingsView: View {
    @EnvironmentObject private var session: GlassSession
    @AppStorage("usage.showTab") private var showUsageTab = false
    @State private var imuOpen = false
    @State private var rawKey = "FONT_SIZE"
    @State private var rawType = 0
    @State private var rawValue = ""
    @State private var rawMessage: String?
    @FocusState private var focused: Bool

    @State private var pane = 0
    var body: some View {
        VStack(spacing: 0) {
            Picker("項目", selection: $pane) {
                Text("使用量").tag(0)
                Text("設定キー").tag(1)
                Text("デバッグ").tag(2)
            }
            .pickerStyle(.segmented)
            .padding(.horizontal)
            Form {
                if pane == 0 {
                    Section {
                        Toggle("「使用量」タブを表示", isOn: $showUsageTab)
                    } header: {
                        Text("開発者向け連携")
                    } footer: {
                        Text("Mac の PetDeckAgent が iCloud に書き出す Claude Code / Codex の残り使用量を表示するタブです。使っていなければオフのままで構いません。音声の「使用量」でも自動でオンになります。")
                    }
                } else if pane == 1 {
                    ConnectionRequiredCard()
                    Section {
                        Picker("キー", selection: $rawKey) {
                            ForEach(GlassSession.settingKeys, id: \.self) { Text($0).tag($0) }
                        }
                        Picker("型", selection: $rawType) {
                            Text("整数").tag(0); Text("真偽").tag(1); Text("文字列").tag(2)
                        }
                        .pickerStyle(.segmented)
                        TextField(rawType == 1 ? "true / false" : "値", text: $rawValue)
                            .keyboardType(rawType == 0 ? .numbersAndPunctuation : .default)
                            .autocorrectionDisabled()
                            .focused($focused)
                        FormActionButton(title: "送信", icon: "paperplane", enabled: session.isConnected && !rawValue.isEmpty) { sendRaw() }
                        if let rawMessage { Text(rawMessage).font(.footnote).foregroundStyle(.secondary) }
                    } header: {
                        Text("設定キーを直接送る")
                    } footer: {
                        Text("効く値を探すときに使います。例: FONT_SIZE に 0 / 1 / 2 を順に送って見え方を比べる。値の範囲はファームウェア依存で公開されていません。")
                    }
                } else if pane == 2 {
                    Section {
                        FormActionButton(title: imuOpen ? "センサー（IMU）デバッグ画面を閉じる" : "センサー（IMU）デバッグ画面を開く",
                                         icon: "gyroscope", enabled: session.isConnected) {
                            let ok = session.send { cm in
                                if imuOpen { cm.enterHomePage() } else { cm.enterImuDebugPage() }
                            }
                            if ok { imuOpen.toggle() }
                        }
                    } header: {
                        Text("デバッグ")
                    } footer: {
                        Text("グラスの傾きセンサーの生の値を本体画面に出します。開発・不具合調査用です。")
                    }
                }
            }
            .listSectionSpacing(12)
        }
        .navigationBarTitleDisplayMode(.inline)
        #if DEBUG && targetEnvironment(simulator)
        .onReceive(NotificationCenter.default.publisher(for: .init("VerifyPane"))) {
            if let index = $0.object as? Int { pane = index }
        }
        #endif
        .navigationTitle("上級者向け")
        .keyboardDismiss($focused)
    }

    private func sendRaw() {
        focused = false
        let value: GlassSession.SettingValue
        switch rawType {
        case 0:
            guard let n = Int32(rawValue.trimmingCharacters(in: .whitespaces)) else { rawMessage = "整数を入力してください"; return }
            value = .int(n)
        case 1:
            value = .bool(["true", "1", "on", "yes"].contains(rawValue.lowercased()))
        default:
            value = .string(rawValue)
        }
        rawMessage = session.sendRawSetting(key: rawKey, value: value) ? "送信: \(rawKey) = \(rawValue)" : "未接続"
    }
}

// MARK: - 部品

/// ± で値を変えた瞬間に送るステッパー行
struct LevelRow: View {
    let title: String
    let value: Int
    let range: ClosedRange<Int>
    var step: Int = 1
    let onChange: (Int) -> Void

    var body: some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                Text("\(range.lowerBound) 〜 \(range.upperBound)").font(.caption2).foregroundStyle(.tertiary)
            }
            Spacer()
            Button { onChange(max(range.lowerBound, value - step)) } label: { Image(systemName: "minus.circle.fill").font(.title2) }
                .buttonStyle(.borderless).disabled(value <= range.lowerBound)
                .accessibilityLabel("\(title)を下げる")
            Text("\(value)").monospacedDigit().frame(minWidth: 32).font(.body.weight(.medium))
            Button { onChange(min(range.upperBound, value + step)) } label: { Image(systemName: "plus.circle.fill").font(.title2) }
                .buttonStyle(.borderless).disabled(value >= range.upperBound)
                .accessibilityLabel("\(title)を上げる")
        }
    }
}

/// ディスプレイ（576×360）の中で、アプリの画面がどこに出るかの縮図
struct ViewportPreview: View {
    let viewport: GlassSession.Viewport

    var body: some View {
        GeometryReader { geo in
            let s = geo.size.width / 576
            ZStack(alignment: .topLeading) {
                RoundedRectangle(cornerRadius: 6).fill(Color.black)
                RoundedRectangle(cornerRadius: 4)
                    .stroke(Color.green, lineWidth: 1.5)
                    .background(RoundedRectangle(cornerRadius: 4).fill(Color.green.opacity(0.15)))
                    .frame(width: CGFloat(viewport.width) * s, height: CGFloat(viewport.height) * s)
                    .offset(x: CGFloat(viewport.offsetX) * s, y: CGFloat(viewport.offsetY) * s)
                Text("アプリの画面")
                    .font(.caption2).foregroundStyle(.green)
                    .offset(x: CGFloat(viewport.offsetX) * s + 6, y: CGFloat(viewport.offsetY) * s + 4)
            }
            .frame(width: geo.size.width, height: geo.size.width * 360 / 576)
        }
        .aspectRatio(576.0 / 360.0, contentMode: .fit)
    }
}

struct GestureLogView: View {
    @State private var logPage = 0
    @EnvironmentObject private var session: GlassSession

    var body: some View {
        List {
            #if PREVIEW_STUB
            Section("シミュレータ用: グラスの操作を擬似入力") {
                HStack(spacing: 10) {
                    Button("タップ") { session.commandManager?.debugEmit(.singleTap) }.buttonStyle(.bordered)
                    Button("ダブル") { session.commandManager?.debugEmit(.doubleTap) }.buttonStyle(.bordered)
                    Button("長押し") { session.commandManager?.debugEmit(.hold) }.buttonStyle(.bordered)
                }
            }
            #endif
            if session.gestures.isEmpty {
                ContentUnavailableView("まだ操作がありません", systemImage: "hand.tap",
                                       description: Text("グラスのテンプルをタップすると、ここに種類と時刻が並びます。"))
            } else {
                ForEach(session.gestures.dropFirst(logPage * 8).prefix(8)) { entry in
                    HStack {
                        Text(entry.name)
                        Spacer()
                        Text(entry.date, style: .time)
                            .foregroundStyle(.secondary)
                            .monospacedDigit()
                    }
                }
            }
        }
        .navigationTitle("タッチ操作ログ")
        .safeAreaInset(edge: .top) { if session.gestures.count > 8 { Stepper("履歴  \(logPage + 1) / \((session.gestures.count + 7) / 8)", value: $logPage, in: 0...((session.gestures.count - 1) / 8)).padding(.horizontal) } }
        .toolbar {
            if !session.gestures.isEmpty {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("消去") { logPage = 0; session.clearGestures() }
                }
            }
        }
    }
}
