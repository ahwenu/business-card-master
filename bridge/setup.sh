#!/bin/bash
# 初回だけ: トークンを作り、iPhone アプリに埋め込む既定値（Core/BridgeDefaults.swift）を書き出す
set -euo pipefail
cd "$(dirname "$0")"
if [ ! -f config.json ]; then
  TOKEN=$(python3 -c 'import secrets; print(secrets.token_urlsafe(18))')
  cat > config.json <<JSON
{
  "port": 8787,
  "token": "$TOKEN",
  "models": {"fast": "haiku", "normal": "sonnet", "code": "sonnet"},
  "x_command": ["bird", "user-tweets", "{handle}", "-n", "8"],
  "x_web_fallback": true,
  "approval_wait_seconds": 90,
  "projects": {"demo": "$(cd .. && pwd)/demo-project"}
}
JSON
  echo "config.json を作りました"
fi
TOKEN=$(python3 -c 'import json; print(json.load(open("config.json"))["token"])')
PORT=$(python3 -c 'import json; print(json.load(open("config.json")).get("port", 8787))')
HOST=$(scutil --get LocalHostName).local
cat > ../Core/BridgeDefaults.swift <<SWIFT
// setup.sh が書き出すファイル（git に入れない）
enum BridgeDefaults {
    static let url = "http://$HOST:$PORT"
    static let token = "$TOKEN"
}
SWIFT
echo "Core/BridgeDefaults.swift を書き出しました（$HOST:$PORT）"
