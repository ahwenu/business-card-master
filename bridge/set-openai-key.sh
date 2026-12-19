#!/bin/bash
# OpenAI の API キーを Mac に保存する（おしゃべりAI 用）。キーは画面に表示されず、bridge/openai_key（git に入れない）に保存する。
cd "$(dirname "$0")"
read -r -s -p "OpenAI API キーを貼り付けて Enter: " key
echo
key="$(printf '%s' "$key" | tr -d '[:space:]')"
if [ -z "$key" ]; then echo "空なので保存しませんでした"; exit 1; fi
umask 077
printf '%s\n' "$key" > openai_key
chmod 600 openai_key
echo "保存しました（bridge/openai_key）。ブリッジを動かしている場合は bridge/start.sh を起動し直してください。"
