#!/bin/bash
# 指定したプロジェクトの .claude/settings.local.json に、グラス連携のフックを足す。
# 使い方: ./install-hooks.sh ~/path/to/project
set -euo pipefail
TARGET="${1:?プロジェクトのパスを渡してください}"
HOOK="$(cd "$(dirname "$0")" && pwd)/claude_hook.py"
mkdir -p "$TARGET/.claude"
python3 - "$TARGET/.claude/settings.local.json" "$HOOK" <<'PY'
import json, os, sys
path, hook = sys.argv[1], sys.argv[2]
cfg = json.load(open(path)) if os.path.exists(path) else {}
cmd = {"type": "command", "command": f"python3 {hook}"}
hooks = cfg.setdefault("hooks", {})
hooks["PreToolUse"] = [{"matcher": "Bash|Edit|Write|MultiEdit", "hooks": [dict(cmd, timeout=120)]}]
for ev in ("Notification", "Stop", "UserPromptSubmit"):
    hooks[ev] = [{"hooks": [cmd]}]
json.dump(cfg, open(path, "w"), ensure_ascii=False, indent=2)
print("フックを書き込みました:", path)
PY
