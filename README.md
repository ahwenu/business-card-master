# SABERA ハック 4 本（SABERA 1 DAY HACKATHON 2026-12-19 向け）

SABERA App SDK 1.2.1（iOS / SwiftUI）。1 つの Xcode プロジェクトに 4 つのアプリがあり、`Core/` を共有する。
AI は Mac の Claude Code（`claude -p`）を `bridge/server.py` 経由で使う。あとで Claude API にするときは
`bridge/server.py` の `run_claude()` だけ差し替える。

| アプリ | 中身 | AI |
|---|---|---|
| **おひさし**（Ohisashi） | 「お久しぶりです ○○さん」「はじめまして ○○さん」を聞き取り、人物帳から探してレンズに出す。X の最近の投稿も混ぜた要約。ダブルタップで会話メモ → Claude が要点を人物帳に追記 | 要約・会話メモ・メモ取り込み |
| **カンペAI**（Kanpe） | 発表原稿を話した言葉で自動送り＋残り時間とペース。質疑では質問を聞き取り、資料から答えの要点を 3 つ出す | 質疑の回答ヒント |
| **グラスコード**（GlanceCode） | Mac の Claude Code の許可待ちをレンズに出し、ダブルタップで許可・長押しで拒否。完了報告を 3 行に要約。声で新しい指示も出せる | 作業の要約・指示の実行 |
| **くびふりラン**（Unazuki） | 首を左右に振ってカップを動かし、落ちてくる珈琲豆を受け止める IMU ゲーム（体験会向け） | なし |

## 準備（Mac）

```bash
claude auth login              # Claude Code のログイン（切れていると答えが作れない）
bridge/setup.sh                # 初回だけ。トークンを作り Core/BridgeDefaults.swift を書き出す
bridge/start.sh                # ブリッジ起動（port 8787）
bridge/install-hooks.sh <プロジェクト>   # グラスコード用。そのプロジェクトの Claude Code にフックを足す
```

- `bridge/config.json` の `projects` にグラスコードから指示を出せるフォルダを書く。
- X: `x_command` に非公式の X 閲覧ツールのコマンドを書く（既定は `bird user-tweets {handle} -n 8`）。
  ツールが無いときは Claude のウェブ検索で代用する。
- 会場 Wi-Fi で端末どうしが通れないときは、iPhone のインターネット共有に Mac をつなぎ、アプリの設定で URL を
  `http://<Mac の IP>:8787` にする。

## ビルド

```bash
xcodegen generate
xcodebuild -project SaberaHack.xcodeproj -scheme Ohisashi -destination 'generic/platform=iOS' \
  -derivedDataPath build -clonedSourcePackagesDirPath build/SourcePackages -allowProvisioningUpdates build
```

複数のアプリでグラスを使うときは、使い終わったアプリで「ほかのアプリに譲る」（`pauseConnection`）を押してから次を開く。

## 実機で確かめること（未検証）

- グラスのマイク（`startMicStreaming`）→ 音声認識の精度。だめなら設定で iPhone のマイクに切り替え
- キャンバスへの 1 行ずつの送信速度、ゲームの文字盤面の更新頻度、IMU ヨーの向き（逆なら「左右を反対にする」）
- 「なめらか表示」（キャンバス動画）は試験的

2026 AHWENU'S COFFEE
