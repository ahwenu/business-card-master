"""X の公開ポストを Yahoo!リアルタイム検索で探す（おしゃべりAI の声の検索用）。"""
import json
import re
import time
from urllib.parse import urlencode
from urllib.request import Request, urlopen


def clean(text):
    text = re.sub(r'https?://\S+|pic\.x\.com/\S+', '', text or '')
    text = re.sub(r'\tSTART\t([^\t]+)\tEND\t', r'\1', text)
    return re.sub(r'\s+', ' ', text).strip()


def search(query, limit=8, fetch=urlopen):
    """キーワード・ハッシュタグ・「from:ユーザー名」で検索し、新しい順に返す。"""
    query = (query or '').strip()
    if not query:
        return []
    m = re.fullmatch(r'(?:from:|@)([A-Za-z0-9_]{1,15})', query)
    if m:
        query = 'id:' + m[1]
    url = 'https://search.yahoo.co.jp/realtime/search?' + urlencode({'p': query})
    req = Request(url, headers={'User-Agent': 'Mozilla/5.0 (AHWENU-Talk/1.0)'})
    with fetch(req, timeout=8) as res:
        html = res.read(3000000).decode('utf-8', 'replace')
    match = re.search(r'<script id="__NEXT_DATA__"[^>]*>(.*?)</script>', html, re.S)
    if not match:
        return []
    entries = json.loads(match[1])['props']['pageProps']['pageData']['timeline'].get('entry') or []
    out = []
    for item in entries:
        text = clean(item.get('displayTextBody'))
        if not text:
            continue
        try:
            when = time.strftime('%m/%d %H:%M', time.localtime(int(item.get('createdAt'))))
        except (TypeError, ValueError):
            when = ''
        out.append({
            'user': '@' + str(item.get('screenName', '')),
            'name': item.get('name', ''),
            'text': text[:280],
            'time': when,
            'likes': int(item.get('likesCount') or 0),
            'reposts': int(item.get('rtCount') or 0),
            'url': f"https://x.com/{item.get('screenName', '')}/status/{item.get('id', '')}",
        })
        if len(out) >= limit:
            break
    return out


if __name__ == '__main__':
    import sys
    print(json.dumps(search(' '.join(sys.argv[1:]) or 'SABERA'), ensure_ascii=False, indent=1))
