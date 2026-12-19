#!/usr/bin/env python3
"""SABERA ハック用 Claude ブリッジ（Mac で動かす）

iPhone の 4 アプリから HTTP で呼ばれ、Mac の Claude Code（claude -p）で答えを作る。
あとで Claude API に切り替えるときは run_claude() だけ差し替える。

エンドポイント（すべて X-Token ヘッダーが必要。/health を除く）
  GET  /health
  POST /ask            {prompt, system?, fast?, web?}            -> {text}
  POST /vision         {png(base64), prompt, system?}               -> {text}
  POST /x/recent       {handle}                                   -> {text, source}
  POST /person/brief   {person:{...}, mode:"reunion"|"first"}     -> {lines:[...], x:"..."}
  POST /cc/hook        Claude Code のフックから（localhost のみ）
  GET  /cc/events?since=N                                        -> {events:[...], next}
  POST /cc/decision    {id, decision:"allow"|"deny"}
  POST /cc/run         {project, prompt}                          -> {job}
  GET  /cc/projects                                              -> {projects:[...]}
  POST /realtime/session {}                                       -> {value, model, expires_at}  OpenAI Realtime の短期キー
  POST /x/search       {query, limit?}                            -> {posts:[...]}
  POST /x/account      {handle}  @名・URL 可                        -> {handle, name, bio, ..., posts:[...]}
"""
import timeline
import xsearch
import xaccount
import urllib.error
import urllib.request
import json
import re
import os
import shlex
import shutil
import subprocess
import threading
import time
import uuid
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import parse_qs, urlparse

HERE = os.path.dirname(os.path.abspath(__file__))
CONFIG_PATH = os.path.join(HERE, "config.json")
WORK = os.path.join(HERE, "work")
os.makedirs(WORK, exist_ok=True)


def load_config():
    with open(CONFIG_PATH, encoding="utf-8") as f:
        return json.load(f)


CONFIG = load_config()
CLAUDE = shutil.which("claude") or os.path.expanduser("~/.local/bin/claude")


def log(*args):
    print(time.strftime("%H:%M:%S"), *args, flush=True)


# ---------------------------------------------------------------- Claude

class ClaudeError(RuntimeError):
    pass


def run_claude(prompt, system=None, fast=False, web=False, timeout=150):
    """claude -p を 1 回動かして、答えの文字列を返す。

    ユーザー設定のフック・MCP・ツールは読み込まず、答えるだけにする（web のときだけ検索を許す）。
    """
    model = CONFIG.get("models", {}).get("fast" if fast else "normal", "haiku" if fast else "sonnet")
    tools = "WebSearch,WebFetch" if web else ""
    cmd = [
        CLAUDE, "-p", prompt,
        "--output-format", "json",
        "--model", model,
        "--setting-sources", "project",
        "--strict-mcp-config",
        "--tools", tools,
        "--no-session-persistence",
    ]
    if web:
        cmd += ["--allowedTools", "WebSearch,WebFetch"]
    if system:
        cmd += ["--append-system-prompt", system]
    started = time.time()
    try:
        proc = subprocess.run(cmd, cwd=WORK, capture_output=True, text=True, timeout=timeout)
    except subprocess.TimeoutExpired:
        raise ClaudeError("Claude の応答が時間内に返りませんでした")
    out = proc.stdout.strip()
    data = None
    for line in reversed(out.splitlines()):
        try:
            data = json.loads(line)
            break
        except json.JSONDecodeError:
            continue
    if data is None:
        raise ClaudeError((proc.stderr or out or "Claude の出力を読めませんでした")[:300])
    if data.get("is_error"):
        msg = str(data.get("result") or "Claude がエラーを返しました")
        if "authenticate" in msg or "login" in msg:
            msg = "Mac の Claude Code にログインし直してください（ターミナルで claude auth login）。"
        raise ClaudeError(msg)
    log(f"claude {model} {time.time() - started:.1f}s web={web}")
    return str(data.get("result", "")).strip()


def run_claude_image(png_b64, prompt, system=None, timeout=120):
    """画像つきで claude -p を動かす（stream-json で画像ブロックを渡す）"""
    model = CONFIG.get("models", {}).get("normal", "sonnet")
    msg = {"type": "user", "message": {"role": "user", "content": [
        {"type": "image", "source": {"type": "base64", "media_type": "image/png", "data": png_b64}},
        {"type": "text", "text": prompt},
    ]}}
    cmd = [CLAUDE, "-p", "--input-format", "stream-json", "--output-format", "stream-json", "--verbose",
           "--model", model, "--setting-sources", "project", "--strict-mcp-config", "--tools", "",
           "--no-session-persistence"]
    if system:
        cmd += ["--append-system-prompt", system]
    started = time.time()
    try:
        proc = subprocess.run(cmd, cwd=WORK, input=json.dumps(msg) + "\n", capture_output=True, text=True, timeout=timeout)
    except subprocess.TimeoutExpired:
        raise ClaudeError("Claude の応答が時間内に返りませんでした")
    result = None
    for line in proc.stdout.splitlines():
        try:
            rec = json.loads(line)
        except json.JSONDecodeError:
            continue
        if rec.get("type") == "result":
            result = rec
    if result is None:
        raise ClaudeError((proc.stderr or proc.stdout or "Claude の出力を読めませんでした")[-300:])
    if result.get("is_error"):
        msg = str(result.get("result") or "Claude がエラーを返しました")
        if "authenticate" in msg or "login" in msg:
            msg = "Mac の Claude Code にログインし直してください（ターミナルで claude auth login）。"
        raise ClaudeError(msg)
    log(f"claude image {model} {time.time() - started:.1f}s")
    return str(result.get("result", "")).strip()


# ---------------------------------------------------------------- X（非公式ツール）

def x_recent(handle):
    """config.json の x_command で、その人の最近のポストを取る。

    非公式の X 閲覧ツール（例: bird）を想定。{handle} が @ なしのユーザー名に置き換わる。
    ツールが無い・失敗したときは空文字を返す（答えは X 抜きで作る）。
    """
    handle = (handle or "").strip().lstrip("@")
    if not handle:
        return "", "none"
    template = CONFIG.get("x_command") or []
    if template and shutil.which(template[0]):
        cmd = [part.replace("{handle}", handle) for part in template]
        try:
            proc = subprocess.run(cmd, capture_output=True, text=True, timeout=40)
            text = (proc.stdout or "").strip()
            if proc.returncode == 0 and text:
                return text[:6000], template[0]
            log("x_command failed:", proc.returncode, (proc.stderr or "")[:200])
        except subprocess.TimeoutExpired:
            log("x_command timeout")
    if CONFIG.get("x_web_fallback", True):
        try:
            text = run_claude(
                f"X（旧Twitter）のユーザー @{handle} について、ウェブ検索で分かる範囲の最近の話題・発信内容を"
                "箇条書き5つ以内で、日本語で短くまとめて。分からなければ「不明」とだけ答えて。",
                fast=False, web=True, timeout=120)
            return text, "web"
        except ClaudeError as e:
            log("x web fallback failed:", e)
    return "", "none"


# ---------------------------------------------------------------- OpenAI Realtime（おしゃべりAI）

def openai_key():
    """bridge/openai_key（set-openai-key.sh で保存）か環境変数 OPENAI_API_KEY"""
    path = os.path.join(HERE, "openai_key")
    if os.path.exists(path):
        with open(path, encoding="utf-8") as f:
            key = f.read().strip()
        if key:
            return key
    return os.environ.get("OPENAI_API_KEY", "").strip()


def realtime_session():
    """iPhone が OpenAI Realtime に直接つなぐための短期キー（約10分）を発行する。本物のキーは Mac から出さない。"""
    key = openai_key()
    if not key:
        raise ClaudeError("Mac に OpenAI の API キーがありません。ターミナルで bridge/set-openai-key.sh を実行してください。")
    model = CONFIG.get("openai_realtime_model", "gpt-realtime")
    body = json.dumps({"expires_after": {"anchor": "created_at", "seconds": 600},
                       "session": {"type": "realtime", "model": model}}).encode()
    req = urllib.request.Request("https://api.openai.com/v1/realtime/client_secrets", data=body, method="POST",
                                 headers={"Authorization": f"Bearer {key}", "Content-Type": "application/json"})
    try:
        with urllib.request.urlopen(req, timeout=20) as res:
            data = json.loads(res.read())
    except urllib.error.HTTPError as e:
        detail = e.read().decode("utf-8", "replace")[:300]
        log("realtime client_secrets", e.code, detail)
        if e.code == 401:
            raise ClaudeError("OpenAI の API キーが無効です。bridge/set-openai-key.sh で入れ直してください。")
        raise ClaudeError(f"OpenAI が短期キーを発行しませんでした（{e.code}）")
    except OSError as e:
        raise ClaudeError(f"OpenAI につながりません: {e}")
    value = data.get("value") or (data.get("client_secret") or {}).get("value")
    if not value:
        raise ClaudeError("OpenAI の短期キーが空でした")
    return {"value": value, "model": model, "expires_at": data.get("expires_at")}


# ---------------------------------------------------------------- Claude Code 見守り

EVENTS = []          # {id, seq, type, title, detail, project, time, status}
EVENTS_LOCK = threading.Condition()
DECISIONS = {}       # id -> "allow" | "deny"
JOBS = {}


def add_event(kind, title, detail="", project="", needs_decision=False):
    with EVENTS_LOCK:
        seq = (EVENTS[-1]["seq"] + 1) if EVENTS else 1
        ev = {
            "id": uuid.uuid4().hex[:10], "seq": seq, "type": kind, "title": title,
            "detail": detail[:1500], "project": project, "time": time.time(),
            "status": "pending" if needs_decision else "info",
        }
        EVENTS.append(ev)
        del EVENTS[:-300]
        EVENTS_LOCK.notify_all()
        return ev


def describe_tool(name, inp):
    inp = inp or {}
    if name == "Bash":
        return "コマンド実行", inp.get("command", "")
    if name in ("Edit", "MultiEdit"):
        return "ファイル編集", inp.get("file_path", "")
    if name == "Write":
        return "ファイル作成", inp.get("file_path", "")
    if name == "WebFetch":
        return "ウェブ取得", inp.get("url", "")
    return name, json.dumps(inp, ensure_ascii=False)[:300]


def last_assistant_text(transcript_path):
    try:
        with open(transcript_path, encoding="utf-8") as f:
            lines = f.readlines()[-60:]
    except OSError:
        return ""
    for line in reversed(lines):
        try:
            rec = json.loads(line)
        except json.JSONDecodeError:
            continue
        msg = rec.get("message") or {}
        if rec.get("type") == "assistant" and isinstance(msg.get("content"), list):
            texts = [c.get("text", "") for c in msg["content"] if c.get("type") == "text"]
            if any(texts):
                return "\n".join(texts).strip()
    return ""


def handle_hook(payload):
    """claude_hook.py から届いたフックを処理し、フックへ返す JSON を返す"""
    event = payload.get("hook_event_name", "")
    project = os.path.basename(payload.get("cwd", "")) or "?"
    if event == "PreToolUse":
        title, detail = describe_tool(payload.get("tool_name", ""), payload.get("tool_input"))
        ev = add_event("approval", title, detail, project, needs_decision=True)
        wait = float(CONFIG.get("approval_wait_seconds", 90))
        deadline = time.time() + wait
        with EVENTS_LOCK:
            while ev["id"] not in DECISIONS and time.time() < deadline:
                EVENTS_LOCK.wait(timeout=1)
            decision = DECISIONS.pop(ev["id"], None)
            ev["status"] = decision or "timeout"
            EVENTS_LOCK.notify_all()
        if decision in ("allow", "deny"):
            return {"hookSpecificOutput": {
                "hookEventName": "PreToolUse",
                "permissionDecision": decision,
                "permissionDecisionReason": "SABERA グラスで" + ("許可" if decision == "allow" else "拒否") + "されました",
            }}
        return {}  # 時間切れ: いつもどおりターミナルで確認する
    if event == "Notification":
        add_event("notice", "確認待ち", payload.get("message", ""), project)
    elif event == "Stop":
        text = last_assistant_text(payload.get("transcript_path", ""))
        add_event("done", "完了", text or "作業が終わりました", project)
    elif event == "UserPromptSubmit":
        add_event("start", "指示", payload.get("prompt", ""), project)
    return {}


def run_job(project, prompt):
    projects = CONFIG.get("projects", {})
    path = projects.get(project)
    if not path:
        raise ClaudeError("そのプロジェクトは config.json にありません")
    job = uuid.uuid4().hex[:8]
    JOBS[job] = {"project": project, "prompt": prompt, "status": "running"}
    add_event("start", "グラスから指示", prompt, project)

    def work():
        cmd = [CLAUDE, "-p", prompt, "--output-format", "json", "--permission-mode", "default",
               "--strict-mcp-config", "--model", CONFIG.get("models", {}).get("code", "sonnet")]
        try:
            proc = subprocess.run(cmd, cwd=os.path.expanduser(path), capture_output=True, text=True, timeout=1800)
            try:
                result = json.loads(proc.stdout.strip().splitlines()[-1]).get("result", "")
            except (json.JSONDecodeError, IndexError):
                result = proc.stdout[-800:] or proc.stderr[-800:]
            JOBS[job]["status"] = "done"
            add_event("done", "完了（グラスの指示）", str(result), project)
        except subprocess.TimeoutExpired:
            JOBS[job]["status"] = "timeout"
            add_event("notice", "時間切れ", prompt, project)

    threading.Thread(target=work, daemon=True).start()
    return job


# ---------------------------------------------------------------- 人物ブリーフ

BRIEF_SYSTEM = (
    "あなたはスマートグラスに表示する『人物メモ』の編集者です。"
    "会話の直前に一瞬で読めるよう、1行は全角16文字以内、最大5行。敬称・前置き・マークダウン記号は不要。"
    "最初の行は『どこで・どう知り合ったか』か『前回の話題』。次に、今日話しかけるのに使える話題を優先。"
    "X の最近の投稿があれば、その中から雑談のきっかけになる話題を1行入れて先頭に『X:』を付ける。"
    "事実はメモと X にあることだけ。推測で作らない。出力は JSON {\"lines\":[...]} のみ。"
)


def person_brief(person, mode):
    x_text, x_source = ("", "none")
    if person.get("x"):
        x_text, x_source = x_recent(person["x"])
    situation = "久しぶりに会った" if mode == "reunion" else "初めて会った（事前に調べた相手）"
    prompt = (
        f"状況: {situation}。相手の情報をグラス用に要約して。\n\n"
        f"【メモ】\n{json.dumps(person, ensure_ascii=False)}\n\n"
        f"【X の最近の投稿】\n{x_text or '（なし）'}"
    )
    text = run_claude(prompt, system=BRIEF_SYSTEM, fast=True, timeout=90)
    try:
        start, end = text.index("{"), text.rindex("}") + 1
        lines = json.loads(text[start:end]).get("lines", [])
    except (ValueError, json.JSONDecodeError):
        lines = [l.strip("・- ") for l in text.splitlines() if l.strip()][:5]
    return {"lines": [str(l) for l in lines][:5], "x": x_text[:1500], "xSource": x_source}


# ---------------------------------------------------------------- HTTP

class Handler(BaseHTTPRequestHandler):
    server_version = "SaberaBridge/1.0"

    def log_message(self, fmt, *args):
        log(self.address_string(), fmt % args)

    def reply(self, code, obj):
        body = json.dumps(obj, ensure_ascii=False).encode("utf-8")
        self.send_response(code)
        self.send_header("Content-Type", "application/json; charset=utf-8")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def authorized(self):
        return self.headers.get("X-Token") == CONFIG["token"]

    def is_local(self):
        return self.client_address[0] in ("127.0.0.1", "::1")

    def body(self):
        n = int(self.headers.get("Content-Length") or 0)
        if n > 2_000_000:
            raise ValueError("too large")
        raw = self.rfile.read(n) if n else b"{}"
        return json.loads(raw.decode("utf-8") or "{}")

    def do_GET(self):
        url = urlparse(self.path)
        if url.path == "/health":
            return self.reply(200, {"ok": True, "claude": bool(CLAUDE)})
        if not self.authorized():
            return self.reply(401, {"error": "トークンが違います"})
        if url.path == "/cc/events":
            since = int(parse_qs(url.query).get("since", ["0"])[0])
            deadline = time.time() + 25
            with EVENTS_LOCK:
                while time.time() < deadline:
                    fresh = [e for e in EVENTS if e["seq"] > since]
                    if fresh:
                        break
                    EVENTS_LOCK.wait(timeout=1)
                fresh = [e for e in EVENTS if e["seq"] > since]
                pending = [e for e in EVENTS if e["status"] == "pending"]
                nxt = EVENTS[-1]["seq"] if EVENTS else 0
            return self.reply(200, {"events": fresh, "pending": pending, "next": nxt})
        if url.path == "/cc/projects":
            return self.reply(200, {"projects": sorted(CONFIG.get("projects", {}).keys())})
        return self.reply(404, {"error": "not found"})

    def do_POST(self):
        url = urlparse(self.path)
        if not self.authorized():
            return self.reply(401, {"error": "トークンが違います"})
        try:
            data = self.body()
        except (ValueError, json.JSONDecodeError):
            return self.reply(400, {"error": "JSON が読めません"})
        try:
            if url.path == "/ask":
                text = run_claude(data.get("prompt", ""), data.get("system"),
                                  bool(data.get("fast")), bool(data.get("web")))
                return self.reply(200, {"text": text})
            if url.path == "/vision":
                text = run_claude_image(data.get("png", ""), data.get("prompt", ""), data.get("system"))
                return self.reply(200, {"text": text})
            if url.path == "/x/interests":
                return self.reply(200, timeline.summarize(data.get("handle", ""), run_claude))
            if url.path == "/realtime/session":
                return self.reply(200, realtime_session())
            if url.path == "/x/search":
                query = data.get("query", "")
                limit = int(data.get("limit") or 8)
                try:
                    posts = xsearch.search(query, limit)
                except (OSError, ValueError, KeyError) as e:
                    log("x search failed:", e)
                    posts = []
                # 「from:ユーザー名」「@ユーザー名」で検索に出てこない人は、焙煎室と同じ取り方（FxEmbed）で本人の投稿を読む
                m = re.fullmatch(r"\s*(?:from:|@)([A-Za-z0-9_]{1,15})\s*", query or "")
                if m and not posts:
                    try:
                        info = xaccount.lookup(m[1])
                        posts = [{"user": "@" + info["handle"], "name": info.get("name", ""), "text": p["text"][:280],
                                  "time": p.get("time", ""), "likes": 0, "reposts": 0, "url": p.get("url", "")}
                                 for p in info.get("posts", [])[:limit]]
                    except xaccount.XAccountError as e:
                        return self.reply(200, {"posts": [], "note": str(e)})
                if not posts and not m:
                    return self.reply(200, {"posts": [], "note": "見つかりませんでした"})
                return self.reply(200, {"posts": posts})
            if url.path == "/x/account":
                try:
                    return self.reply(200, xaccount.lookup(data.get("handle", "")))
                except xaccount.XAccountError as e:
                    return self.reply(404, {"error": str(e)})
            if url.path == "/x/recent":
                text, source = x_recent(data.get("handle", ""))
                return self.reply(200, {"text": text, "source": source})
            if url.path == "/person/brief":
                return self.reply(200, person_brief(data.get("person", {}), data.get("mode", "reunion")))
            if url.path == "/cc/hook":
                if not self.is_local():
                    return self.reply(403, {"error": "local only"})
                return self.reply(200, handle_hook(data))
            if url.path == "/cc/decision":
                with EVENTS_LOCK:
                    DECISIONS[data.get("id", "")] = "allow" if data.get("decision") == "allow" else "deny"
                    EVENTS_LOCK.notify_all()
                return self.reply(200, {"ok": True})
            if url.path == "/cc/run":
                return self.reply(200, {"job": run_job(data.get("project", ""), data.get("prompt", ""))})
        except ClaudeError as e:
            return self.reply(502, {"error": str(e)})
        return self.reply(404, {"error": "not found"})


def main():
    port = int(CONFIG.get("port", 8787))
    server = ThreadingHTTPServer(("0.0.0.0", port), Handler)
    server.daemon_threads = True
    log(f"SABERA ブリッジ起動: port {port}  claude={CLAUDE}")
    x = CONFIG.get("x_command") or []
    log("OpenAI Realtime:", "キーあり" if openai_key() else "キーなし（bridge/set-openai-key.sh）")
    log("X ツール:", shlex.join(x) if x and shutil.which(x[0]) else "なし（ウェブ検索で代用）")
    server.serve_forever()


if __name__ == "__main__":
    main()
