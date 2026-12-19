import SwiftUI
import UIKit

// MARK: - 共通の見た目（色・角丸・ボタン）

enum DS {
    /// 「グラスに送りました」などの一時表示を出しておく時間（全画面共通）
    static let sentFeedbackDuration: Duration = .seconds(2)
    static let cardRadius: CGFloat = 16
    static let tileRadius: CGFloat = 12
    static let connected = Color.green
    static let disconnected = Color.secondary
}

/// 画面の主アクション。横幅いっぱいの prominent ボタン。
struct PrimaryButton: View {
    let title: String
    var icon: String? = nil
    var role: ButtonRole? = nil
    /// 送信成功のたびに増やすと、1.5 秒だけ「グラスに送りました」をボタン内に出し触覚を鳴らす
    var sentTrigger: Int = 0
    var isBusy = false
    var isDisabled = false
    let action: () -> Void
    @State private var showSent = false
    @State private var hideTask: Task<Void, Never>?

    var body: some View {
        Button(role: role, action: action) {
            HStack(spacing: 8) {
                if showSent {
                    Image(systemName: "checkmark.circle.fill")
                } else if isBusy {
                    ProgressView().tint(.white)
                } else if let icon {
                    Image(systemName: icon)
                }
                Text(showSent ? "グラスに送りました" : title).fontWeight(.semibold).lineLimit(1).minimumScaleFactor(0.8)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 6)
            .animation(nil, value: showSent)
        }
        .buttonStyle(.borderedProminent)
        .controlSize(.large)
        .tint(showSent ? .green : .accentColor)
        .disabled(isDisabled || isBusy)
        .sensoryFeedback(.success, trigger: sentTrigger)
        .onChange(of: sentTrigger) { _, _ in
            showSent = true
            hideTask?.cancel()
            hideTask = Task {
                try? await Task.sleep(for: DS.sentFeedbackDuration)
                guard !Task.isCancelled else { return }
                showSent = false
            }
        }
    }
}

/// 補助アクション（グレーの bordered ボタン）
struct SecondaryButton: View {
    let title: String
    var icon: String? = nil
    var role: ButtonRole? = nil
    var isDisabled = false
    let action: () -> Void

    var body: some View {
        Button(role: role, action: action) {
            HStack(spacing: 6) {
                if let icon { Image(systemName: icon) }
                Text(title).lineLimit(1).minimumScaleFactor(0.8)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 4)
        }
        .buttonStyle(.bordered)
        .controlSize(.large)
        .disabled(isDisabled)
    }
}

// MARK: - 接続状態

/// 未接続のときに各機能画面の先頭へ出す案内カード。ここから直接接続できる。
struct ConnectionRequiredCard: View {
    @EnvironmentObject private var session: GlassSession
    var message = "この機能はグラスに接続すると使えます。入力は接続前でもできます。"

    var body: some View {
        if !session.isConnected {
            HStack(alignment: .top, spacing: 12) {
                Image(systemName: "eyeglasses")
                    .font(.title2)
                    .foregroundStyle(.orange)
                    .frame(width: 32)
                VStack(alignment: .leading, spacing: 6) {
                    Text("グラスが未接続です").font(.subheadline.weight(.semibold))
                    Text(message).font(.footnote).foregroundStyle(.secondary)
                    Button {
                        session.selectAndConnect()
                    } label: {
                        HStack(spacing: 6) {
                            if session.isSelecting { ProgressView().controlSize(.small) }
                            Text(session.hasLastDevice ? "前回のグラスに接続" : "グラスを探して接続")
                        }
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                    .disabled(session.isSelecting)
                    .padding(.top, 2)
                }
            }
            .padding(.vertical, 6)
            .listRowBackground(Color.orange.opacity(0.08))
        }
    }
}

/// ナビゲーションバー右上に出す接続状態チップ。全タブ・全機能画面で共通。
struct ConnectionChip: View {
    @EnvironmentObject private var session: GlassSession
    @EnvironmentObject private var voice: VoiceController

    var body: some View {
        HStack(spacing: 6) {
            if voice.isListening {
                Image(systemName: voice.isAwake ? "waveform.circle.fill" : "mic.fill")
                    .foregroundStyle(voice.isAwake ? .orange : .secondary)
                    .font(.caption)
                    .accessibilityLabel(voice.isAwake ? "コマンド待ち" : "音声待機中")
            }
            if session.isConnected {
                HStack(spacing: 5) {
                    Circle().fill(DS.connected).frame(width: 7, height: 7)
                    Text("接続中").font(.caption.weight(.medium))
                }
                .padding(.horizontal, 10).padding(.vertical, 5)
                .background(DS.connected.opacity(0.12), in: Capsule())
                .accessibilityLabel("グラス接続中 \(session.deviceName)")
            } else {
                Button {
                    session.selectAndConnect()
                } label: {
                    HStack(spacing: 5) {
                        if session.isSelecting {
                            ProgressView().controlSize(.mini)
                        } else {
                            Circle().fill(DS.disconnected).frame(width: 7, height: 7)
                        }
                        Text("未接続").font(.caption.weight(.medium))
                    }
                    .padding(.horizontal, 10).padding(.vertical, 5)
                    .background(Color.secondary.opacity(0.12), in: Capsule())
                }
                .buttonStyle(.plain)
                .disabled(session.isSelecting)
                .accessibilityLabel("未接続。タップして接続")
            }
        }
    }
}

extension View {
    /// ナビゲーションバー右上に接続チップを置く
    func connectionChip() -> some View {
        toolbar { ToolbarItem(placement: .topBarTrailing) { ConnectionChip() } }
    }

    /// キーボードに「閉じる」ボタンを付け、スクロールでも閉じられるようにする
    func keyboardDismiss(_ focus: FocusState<Bool>.Binding) -> some View {
        self
            .scrollDismissesKeyboard(.interactively)
            .toolbar {
                ToolbarItemGroup(placement: .keyboard) {
                    Spacer()
                    Button("閉じる") { focus.wrappedValue = false }
                }
            }
    }
}

// MARK: - 一覧の行

/// 色付きアイコン + タイトル + 説明 の行。機能一覧・設定一覧で共通。
struct IconRow: View {
    let icon: Int
    let title: String
    var subtitle: String? = nil
    var badge: String? = nil

    var body: some View {
        HStack(spacing: 12) {
            Image("SettingsIcons").resizable()
                .frame(width: 152, height: 76)
                .offset(x: -CGFloat(icon % 4) * 38, y: -CGFloat(icon / 4) * 38)
                .frame(width: 38, height: 38, alignment: .topLeading)
                .clipped()
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(title).font(.body)
                    if let badge {
                        Text(badge)
                            .font(.caption2.weight(.semibold))
                            .padding(.horizontal, 6).padding(.vertical, 2)
                            .background(Color.secondary.opacity(0.15), in: Capsule())
                            .foregroundStyle(.secondary)
                    }
                }
                if let subtitle {
                    Text(subtitle).font(.caption).foregroundStyle(.secondary)
                }
            }
        }
        .padding(.vertical, 2)
        .accessibilityElement(children: .combine)
    }
}

/// 小さな状態表示（例: 「表示中」「再生中」）
struct StatusTag: View {
    let text: String
    var tint: Color = .green

    var body: some View {
        HStack(spacing: 5) {
            Circle().fill(tint).frame(width: 6, height: 6)
            Text(text).font(.caption.weight(.medium)).foregroundStyle(tint)
        }
        .padding(.horizontal, 8).padding(.vertical, 4)
        .background(tint.opacity(0.12), in: Capsule())
    }
}

/// 値 + スライダーの 1 行（ラベル / スライダー / 数値）
struct SliderRow: View {
    let title: String
    @Binding var value: Double
    let range: ClosedRange<Double>
    var step: Double = 1
    var format: (Double) -> String = { "\(Int($0))" }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(title)
                Spacer()
                Text(format(value)).monospacedDigit().foregroundStyle(.secondary)
            }
            Slider(value: $value, in: range, step: step)
        }
        .padding(.vertical, 2)
    }
}

/// Form の中の操作行。無効なときは灰色にして「押せない」ことを見せる。
struct FormActionButton: View {
    let title: String
    var icon: String? = nil
    var enabled = true
    var busy = false
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack {
                if let icon {
                    Label(title, systemImage: icon)
                } else {
                    Text(title)
                }
                if busy { Spacer(); ProgressView() }
            }
        }
        .disabled(!enabled || busy)
        .foregroundStyle(enabled ? Color.accentColor : Color.secondary)
    }
}

/// マイク／音声認識のエラー。拒否なら設定アプリへの導線を付ける。
struct DictationErrorRow: View {
    let message: String?
    var body: some View {
        if let message, !message.isEmpty {
            VStack(alignment: .leading, spacing: 4) {
                Label(message, systemImage: "mic.slash").font(.footnote).foregroundStyle(.red)
                if message.contains("許可"), let url = URL(string: UIApplication.openSettingsURLString) {
                    Link("設定アプリで許可する", destination: url).font(.footnote.weight(.medium))
                }
            }
        }
    }
}

/// エラー文を赤い行で出す（nil なら何も出さない）
struct ErrorRow: View {
    let message: String?
    var body: some View {
        if let message, !message.isEmpty {
            Label(message, systemImage: "exclamationmark.triangle.fill")
                .font(.footnote)
                .foregroundStyle(.red)
        }
    }
}

extension View {
    /// Form の中にボタンを「行」ではなく独立したボタンとして置く
    func actionRow(top: CGFloat = 4, bottom: CGFloat = 4) -> some View {
        self
            .listRowBackground(Color.clear)
            .listRowSeparator(.hidden)
            .listRowInsets(EdgeInsets(top: top, leading: 16, bottom: bottom, trailing: 16))
    }
}
