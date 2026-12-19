"""X のアカウントを参照する（おひさしの会話モードで、X の投稿から人物帳に登録するため）。

ポートフォリオサイト「ことばの焙煎室」（ahwenu-portfolio/server/kotoba.mjs）の取り方を移植した。
  - アカウント名は @付き・プロフィール URL でも受け付け、安全な名前に直す（normalizeHandle）
  - 無料の公開 API（FxEmbed）だけを使う。認証・有料 API は使わない
  - 本人の投稿だけを選ぶ。リポスト・RT・URL・短すぎる本文・重複は除く（postSelector）
  - 非公開アカウントは読まない
FxEmbed の投稿一覧が取れないときは、Yahoo!リアルタイム検索（id:アカウント名）で本人の公開投稿を補う。
FxEmbed は混雑すると実在のアカウントでも 404・500・503 を返すことがあるので、少し待って取り直す。
それでも取れなければ、前に取れた結果（bridge/work/xcache/）を返す。
"""
import json
import os
import re
import time
from urllib.error import HTTPError
from urllib.parse import urlencode, urlparse
from urllib.request import Request, urlopen

import xsearch

UA = 'AHWENU-Ohisashi/1.0 (+https://ahwenu.com/roastery/kotoba/)'
RESERVED = {'home', 'search', 'intent', 'settings', 'i'}
MAX_POSTS = 20
TRIES = 3            # FxEmbed を試す回数
RETRY_WAIT = 1.5     # 取り直すまでの秒数（回ごとに伸ばす）
CACHE_DIR = os.path.join(os.path.dirname(os.path.abspath(__file__)), 'work', 'xcache')


class XAccountError(Exception):
    pass


def normalize_handle(raw):
    """@付きの名前か X のプロフィール URL を、取得先に安全に使える名前へ変換する。"""
    handle = (raw or '').strip()
    if re.match(r'^https?://', handle, re.I):
        url = urlparse(handle)
        if (url.hostname or '').lower() not in ('x.com', 'www.x.com', 'twitter.com', 'www.twitter.com') \
                or url.username or url.password or not re.fullmatch(r'/[A-Za-z0-9_]{1,15}/?', url.path):
            raise XAccountError('X のアカウント名か、プロフィールの URL を指定してください。')
        handle = url.path.split('/')[1]
    handle = re.sub(r'^[@＠]', '', handle).replace(' ', '').lower()
    if not re.fullmatch(r'[a-z0-9_]{1,15}', handle) or handle in RESERVED:
        raise XAccountError('アカウント名は半角英数字と _ の15文字以内です。')
    return handle


def _get(url, fetch, timeout=12):
    req = Request(url, headers={'User-Agent': UA, 'Accept': 'application/json'})
    try:
        with fetch(req, timeout=timeout) as res:
            body = res.read(2_000_000)
    except HTTPError as e:
        body = e.read(2_000_000)
    return json.loads(body.decode('utf-8', 'replace'))


def _get_retry(url, fetch, ok=lambda d: d.get('code') == 200, sleep=time.sleep):
    """FxEmbed の一時的な失敗（404・5xx・通信エラー）なら、少し待って取り直す。取れなければ最後の応答か None"""
    data = None
    for attempt in range(TRIES):
        try:
            data = _get(url, fetch)
            if ok(data):
                return data
        except (OSError, ValueError):
            data = None
        if attempt < TRIES - 1:
            sleep(RETRY_WAIT * (attempt + 1))
    return data


def _cache_path(handle):
    return os.path.join(CACHE_DIR, handle + '.json')


def _save_cache(handle, info):
    try:
        os.makedirs(CACHE_DIR, exist_ok=True)
        with open(_cache_path(handle), 'w', encoding='utf-8') as f:
            json.dump({'saved_at': int(time.time()), 'info': info}, f, ensure_ascii=False)
    except OSError:
        pass


def _load_cache(handle):
    try:
        with open(_cache_path(handle), encoding='utf-8') as f:
            return json.load(f)
    except (OSError, ValueError):
        return None


def _clean(text):
    text = re.sub(r'Museアプリ(?:から送信されました|で作成)[。.!！]?', '', text or '')
    text = re.sub(r'https?://\S+', '', text)
    return re.sub(r'[\x00-\x08\x0b-\x1f]', '', text).strip()


def profile(handle, fetch=urlopen):
    """取れなければ None（FxEmbed は混雑時に実在のアカウントでも 404 を返すことがある）"""
    data = _get_retry(f'https://api.fxtwitter.com/{handle}', fetch, ok=lambda d: d.get('code') == 200 and d.get('user'))
    if not data:
        return None
    user = data.get('user') or {}
    if data.get('code') != 200 or not user:
        return None
    if user.get('protected'):
        raise XAccountError('非公開アカウントは読めません。')
    website = user.get('website') or {}
    return {
        'handle': handle,
        'name': str(user.get('name') or handle)[:80],
        'bio': _clean(user.get('description'))[:400],
        'location': str(user.get('location') or '')[:80],
        'website': website.get('display_url') or website.get('url') or '',
        'followers': user.get('followers'),
        'joined': user.get('joined') or '',
    }


def own_posts(handle, fetch=urlopen, limit=MAX_POSTS):
    """焙煎室と同じく、本人の文章だけを新しい順に選ぶ。"""
    posts, seen, cursor = [], set(), None
    for _ in range(4):
        params = {'count': limit}
        if cursor:
            params['cursor'] = cursor
        url = f'https://api.fxtwitter.com/2/profile/{handle}/statuses?' + urlencode(params)
        # 1 ページ目は取り直す。追加ページの失敗なら、取れた分で終える
        data = _get_retry(url, fetch, ok=lambda d: d.get('code') == 200 and isinstance(d.get('results'), list)) if not cursor else None
        if cursor:
            try:
                data = _get(url, fetch)
            except (OSError, ValueError):
                break
        if not data or data.get('code') != 200 or not isinstance(data.get('results'), list):
            break
        for item in data['results']:
            author = item.get('author') or {}
            if item.get('type') != 'status' or item.get('reposted_by') or author.get('screen_name', '').lower() != handle:
                continue
            pid = str(item.get('id'))
            original = item.get('text') or ''
            if not re.fullmatch(r'\d{2,22}', pid) or pid in seen or re.match(r'RT\s+@', original, re.I):
                continue
            text = _clean(original)[:400]
            if len(text) < 8:
                continue
            seen.add(pid)
            posts.append({'text': text, 'time': item.get('created_at') or '', 'url': f'https://x.com/{handle}/status/{pid}'})
            if len(posts) >= limit:
                return posts, 'fxembed', ''
        nxt = (data.get('cursor') or {}).get('bottom')
        if not isinstance(nxt, str) or not nxt or nxt == cursor:
            break
        cursor = nxt
    if posts:
        return posts, 'fxembed', ''
    # FxEmbed の投稿一覧が取れないとき: 公開検索で本人の投稿を拾う
    try:
        found = xsearch.search('from:' + handle, limit=limit, fetch=fetch)
    except (OSError, ValueError, KeyError):
        found = []
    own = [p for p in found if p['user'].lower() == '@' + handle and len(p['text']) >= 8]
    name = own[0]['name'] if own else ''
    return [{'text': p['text'], 'time': p['time'], 'url': p['url']} for p in own], 'yahoo', name


def lookup(raw, fetch=urlopen):
    handle = normalize_handle(raw)
    info = profile(handle, fetch)
    result = own_posts(handle, fetch)
    posts, source = result[0], result[1]
    if info is None and not posts or info is not None and not posts:
        # どこからも投稿が取れない（FxEmbed の不調など）: 前に取れた結果があればそれを返す
        cached = _load_cache(handle)
        if cached and cached.get('info', {}).get('posts'):
            old = cached['info']
            old['post_source'] = 'cache'
            old['cached_at'] = time.strftime('%m/%d %H:%M', time.localtime(cached.get('saved_at', 0)))
            return old
    if info is None:
        if not posts:
            raise XAccountError(f'@{handle} のプロフィールも投稿も、今は取得できませんでした（取得サービスの混雑の可能性があります）。少し時間をおくか、アカウント名の綴りを確認してください。')
        info = {'handle': handle, 'name': (result[2] if len(result) > 2 else '') or handle, 'bio': '',
                'location': '', 'website': '', 'followers': None, 'joined': '', 'profile': 'unavailable'}
    info['posts'] = posts
    info['post_source'] = source
    if posts:
        _save_cache(handle, info)
    return info


if __name__ == '__main__':
    import sys
    print(json.dumps(lookup(sys.argv[1] if len(sys.argv) > 1 else 'nhk_news'), ensure_ascii=False, indent=1)[:2000])
