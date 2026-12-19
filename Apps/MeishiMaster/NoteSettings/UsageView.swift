import SwiftUI
import SaberaAppSDK

struct UsageView: View {
    @EnvironmentObject private var session: GlassSession
    @EnvironmentObject private var store: UsageStore
    @State private var sent = 0

    var body: some View {
        NavigationStack {
            List {
                if store.usages.isEmpty {
                    Section {
                        VStack(spacing: 12) {
                            Image(systemName: "gauge.with.dots.needle.33percent").font(.system(size: 36)).foregroundStyle(.secondary)
                            Text("使用量のデータがまだありません").font(.headline)
                            Text("開発者向けの機能です。Mac で PetDeckAgent を動かすと、Claude Code と Codex の残り使用量が iCloud 経由でここに届きます。")
                                .font(.subheadline).foregroundStyle(.secondary).multilineTextAlignment(.center)
                            if store.isLoading {
                                ProgressView()
                            } else {
                                Button {
                                    Task { await store.refresh() }
                                } label: {
                                    Label("もう一度読み込む", systemImage: "arrow.clockwise")
                                }
                                .buttonStyle(.bordered)
                            }
                            ErrorRow(message: store.errorMessage)
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 24)
                    }
                    .listRowBackground(Color.clear)
                } else {
                    ForEach(AgentSource.allCases) { source in
                        Section {
                            if let usage = store.usages[source] {
                                ForEach(usage.windows) { window in
                                    UsageRow(window: window.current())
                                }
                            } else {
                                Text("データなし").foregroundStyle(.secondary)
                            }
                        } header: {
                            HStack {
                                Text(source.displayName)
                                Spacer()
                                if let usage = store.usages[source] {
                                    Text(usage.updatedAt.formatted(date: .omitted, time: .shortened) + " 更新")
                                        .font(.caption).foregroundStyle(.secondary).textCase(nil)
                                }
                            }
                        } footer: {
                            if let model = store.usages[source]?.model, !model.isEmpty {
                                Text("モデル: \(model)")
                            }
                        }
                    }

                    Section {
                        ConnectionRequiredCard(message: "接続すると残量をグラスに表示できます。")
                        PrimaryButton(title: "グラスに残量を表示", icon: "eyeglasses", sentTrigger: sent,
                                      isDisabled: !session.isConnected) {
                            if session.showUsage(lines: store.glassLines()) { sent += 1 }
                        }
                        .actionRow()
                    } footer: {
                        Text("Claude Code と Codex の残り % を 4 分割で出します。音声では「使用量」でも表示できます。")
                    }

                    Section {
                        ErrorRow(message: store.errorMessage)
                        if let fetched = store.lastFetched {
                            LabeledContent("最終取得", value: fetched.formatted(date: .omitted, time: .standard))
                                .font(.footnote)
                        }
                    } footer: {
                        Text("Mac で動く PetDeckAgent（使用量を iCloud に書き出す常駐ツール）のデータを 2 分おきに読んでいます。下に引っ張ると今すぐ更新します。")
                    }
                }
            }
            .contentMargins(.bottom, 24, for: .scrollContent)
            .refreshable { await store.refresh() }
            .navigationTitle("使用量")
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    HStack(spacing: 10) {
                        ConnectionChip()
                        Button {
                            Task { await store.refresh() }
                        } label: {
                            if store.isLoading { ProgressView() } else { Image(systemName: "arrow.clockwise") }
                        }
                        .disabled(store.isLoading)
                        .accessibilityLabel("更新")
                    }
                }
            }
            .onAppear { store.startAutoRefresh() }
        }
    }
}

struct UsageRow: View {
    let window: UsageWindow

    private var tint: Color {
        switch window.usedPercent {
        case 85...: .red
        case 60...: .orange
        default: .green
        }
    }

    private var title: String {
        switch window.label.lowercased() {
        case "5h": "5 時間枠"
        case "7d": "7 日枠"
        default: window.label
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline) {
                Text(title).font(.subheadline.weight(.semibold))
                Spacer()
                Text("残り \(Int(window.remainingPercent.rounded()))%")
                    .font(.title3.weight(.semibold).monospacedDigit())
                    .foregroundStyle(tint)
            }
            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    Capsule().fill(Color.secondary.opacity(0.18))
                    Capsule().fill(tint.gradient)
                        .frame(width: max(4, geo.size.width * window.remainingPercent / 100))
                }
            }
            .frame(height: 10)
            .accessibilityLabel("\(title) 残り \(Int(window.remainingPercent))%")
            if let reset = window.resetsAt {
                Text("\(reset.formatted(.relative(presentation: .numeric).locale(Locale(identifier: "ja_JP"))))にリセット")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.vertical, 6)
    }
}
