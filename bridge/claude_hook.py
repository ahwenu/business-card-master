#!/usr/bin/env python3
"""Claude Code のフックから呼ぶ。内容を SABERA ブリッジに渡し、グラスでの許可／拒否を待つ。
ブリッジが止まっていれば何もせず終わる（いつもどおりターミナルで確認になる）。"""
import json
import os
import sys
import urllib.request

HERE = os.path.dirname(os.path.abspath(__file__))
try:
    cfg = json.load(open(os.path.join(HERE, "config.json"), encoding="utf-8"))
    payload = json.load(sys.stdin)
    req = urllib.request.Request(
        f"http://127.0.0.1:{cfg.get('port', 8787)}/cc/hook",
        data=json.dumps(payload).encode("utf-8"),
        headers={"Content-Type": "application/json", "X-Token": cfg["token"]},
    )
    with urllib.request.urlopen(req, timeout=float(cfg.get("approval_wait_seconds", 90)) + 10) as r:
        out = json.loads(r.read().decode("utf-8") or "{}")
    if out:
        print(json.dumps(out, ensure_ascii=False))
except Exception:
    pass
sys.exit(0)
