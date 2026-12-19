# SABERA ハック 9 本（SABERA 1 DAY HACKATHON 2026-12-19 向け）

SABERA App SDK 1.3.1（iOS / SwiftUI）。1 つの Xcode プロジェクトに 9 つのアプリがあり、`Core/` を共有する。
AI は Mac の Claude Code（`claude -p`）を `bridge/server.py` 経由で使う。あとで Claude API にするときは
`bridge/server.py` の `run_claude()` だけ差し替える。

## 名刺マスターの画面

![名刺マスターの iPhone の画面（会話・名刺一覧・設定）](docs/images/app-screens.png)

![グラスのレンズの表示（待機画面・近い人の候補・X の名刺）](docs/images/glass-screens.png)

左から、iPhone の会話タブ・名刺一覧・設定と、グラスに出る待機画面・聞き取った名前に近い人の候補・X の投稿から作った名刺。
グラスの画面は、SDK の画面取得（`captureScreenshot`）で撮ったもの。本人以外の名前とアイコンにはモザイクをかけている。

| アプリ | 中身 | AI |
|---|---|---|
| **名刺マスター**（MeishiMaster、旧おひさし） | 「お久しぶりです ○○さん」「はじめまして ○○さん」を聞き取り、名刺一覧から探してレンズに出す。X の最近の投稿も混ぜた要約。ダブルタップで会話メモ → Claude が要点を名刺一覧に追記 | 要約・会話メモ・メモ取り込み |
| **カンペAI**（Kanpe） | 発表原稿を話した言葉で自動送り＋残り時間とペース。質疑では質問を聞き取り、資料から答えの要点を 3 つ出す | 質疑の回答ヒント |
| **グラスコード**（GlanceCode） | Mac の Claude Code の許可待ちをレンズに出し、ダブルタップで許可・長押しで拒否。完了報告を 3 行に要約。声で新しい指示も出せる | 作業の要約・指示の実行 |
| **くびふりラン**（Unazuki） | 首を左右に振ってカップを動かし、落ちてくる珈琲豆を受け止める IMU ゲーム（体験会向け） | なし |

### 変わり種 5 本（2026-12-16 追加）

| アプリ | 中身 | AI |
|---|---|---|
| **くびがき**（Kubigaki） | 首の向きがペン先。お題は本人のレンズにだけ出る。一筆書きを Claude が画像で見て当てる | 画像認識（`/vision`） |
| **わらメガ**（Warai） | 笑ってはいけないメガネ。Claude のネタが次々レンズに出る。頭の小刻みな揺れ（IMU）と吹き出す声でアウト。周りは iPhone からネタを差し込める | ネタ生成 |
| **ぼうけん字幕**（Bouken） | 周りの会話を RPG・時代劇・実況・執事・宇宙船の台詞に吹き替えて台詞窓で出す。うなずき・見回し・じっとするはナレーションに、話すと経験値 | 吹き替え |
| **空気メーター**（Kuuki） | 自分の話す割合（声の大きさで自分／相手を推定）、沈黙、「今どうぞ」、Claude が読む雰囲気・盛り上がり・緊張・次の一手 | 空気読み |
| **しったか**（Shittaka） | 自分が知らなさそうな言葉だけを拾い、一言の意味と「分かっている風の相づち」を出す | 用語の抽出と解説 |

### 名刺マスターの会話モード（2026-12-19 追加）

OpenAI Realtime API で AI と声でリアルタイムに会話する。「会話モード」と言うか、会話タブのボタンで始め、「会話モード終了」・グラス長押しで終える。
AI の答えはストリーミングでレンズと iPhone の画面に流れ、声でも返す（設定で切替）。AI は関数呼び出しで、名刺一覧を調べる・名刺を出す・登録する・メモを足す・X を検索する（Mac の `/x/search`、Yahoo!リアルタイム検索）を実行する。
名刺と長い答えのページは、グラスのタップか「顎を引いて戻す」（IMU）で送る。
API キーは Mac にだけ置き、ブリッジ（`/realtime/session`）が 10 分有効の短期キーを iPhone に渡す。モデルは `bridge/config.json` の `openai_realtime_model`（既定 `gpt-realtime`）。

```bash
bridge/set-openai-key.sh       # OpenAI の API キーを入力（bridge/openai_key に保存、git に入れない）
```

## 準備（Mac）

```bash
claude auth login              # Claude Code のログイン（切れていると答えが作れない）
bridge/setup.sh                # 初回だけ。トークンを作り Core/BridgeDefaults.swift を書き出す
bridge/start.sh                # ブリッジ起動（port 8787）
bridge/install-hooks.sh <プロジェクト>   # グラスコード用。そのプロジェクトの Claude Code にフックを足す
```

- `bridge/config.json` の `projects` にグラスコードから指示を出せるフォルダを書く。
- おひさしの名刺一覧には X のユーザー名を登録する。アプリ起動・復帰時と名刺一覧への登録・X ユーザー名変更時に Mac の `/x/interests` が FxEmbed と Yahoo!リアルタイム検索から公開投稿を取得し、本人の本文を重複なく新しい順に最大50件使う。公開検索の範囲での集計で、全投稿の網羅は保証されない。明記された好みや頻出語を抽出し、材料が乏しければ既存の Claude Code に本文を渡して要約を試す。Claude の要約だけを名刺一覧に保存し、24時間経過後に再取得する。名刺表示の約5秒後に保存済みの話題へ切り替わる。更新できない場合は前回分と明示し、初回の先読みが未完了なら取得を待つ。タップで名刺に戻る。
- 会場 Wi-Fi で端末どうしが通れないときは、iPhone のインターネット共有に Mac をつなぎ、アプリの設定で URL を
  `http://<Mac の IP>:8787` にする。

## ビルド

```bash
xcodegen generate
xcodebuild -project SaberaHack.xcodeproj -scheme MeishiMaster -destination 'generic/platform=iOS' \
  -derivedDataPath build -clonedSourcePackagesDirPath build/SourcePackages -allowProvisioningUpdates build
```

バックグラウンド移行時に接続を自動で譲り、アプリに戻ると再開を試みる。手動の「ほかのアプリに譲る」は自動再開しない。初回は iOS の Bluetooth 設定で各アプリにグラスへのアクセスを許可する。画面ロックでも接続が一時停止する場合がある。

## 実機で確かめること（未検証）

- グラスのマイク（`startMicStreaming`）→ 音声認識の精度。だめなら設定で iPhone のマイクに切り替え
- キャンバスへの 1 行ずつの送信速度、ゲームの文字盤面の更新頻度、IMU ヨーの向き（逆なら「左右を反対にする」）
- 「なめらか表示」（キャンバス動画）は試験的

2026 AHWENU'S COFFEE
