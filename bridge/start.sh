#!/bin/bash
# ブリッジを起動する。止めるときは Ctrl+C。
cd "$(dirname "$0")"
[ -f config.json ] || ./setup.sh
echo "Mac の IP: $(ipconfig getifaddr en0 2>/dev/null || echo '?')  /  $(scutil --get LocalHostName).local"
exec python3 server.py
