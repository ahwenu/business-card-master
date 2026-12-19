import io
import json
import unittest
import timeline


class TimelineTest(unittest.TestCase):
    def test_author_filter_and_limit(self):
        def fetch(req, timeout):
            if 'yahoo' in req.full_url:
                raise OSError()
            page = 1 if 'cursor=' in req.full_url else 0
            rows = [dict(type='status', author={'screen_name': 'Test'}, id=i, text=str(i))
                    for i in range(100 - page*29, 70 - page*29, -1)]
            rows += [dict(rows[0], id=120, reposted_by='user'), dict(rows[0], id=121, text='RT @somebody'),
                     dict(rows[0], id=122, author={'screen_name': 'other'})]
            return io.BytesIO(json.dumps(dict(code=200, results=rows, cursor={'bottom':'more'})).encode())
        self.assertEqual(timeline.recent('@test', fetch), [str(i) for i in range(100, 50, -1)])

    def test_public_search_fallback(self):
        def fetch(req, timeout):
            if 'fxtwitter' in req.full_url:
                raise OSError()
            row = dict(id='1', screenName='test', displayTextBody='@\tSTART\tother\tEND\t陶芸にハマっています')
            data = {'head':{'totalResultsAvailable':2},'entry':[row, dict(row,id='2',screenName='other')]}
            obj = dict(props=dict(pageProps=dict(pageData=dict(timeline=data))))
            return io.BytesIO(('<script id="__NEXT_DATA__">'+json.dumps(obj)+'</script>').encode())
        self.assertEqual(timeline.recent('test', fetch), ['陶芸にハマっています'])

    def test_topics(self):
        result = timeline.extract(['珈琲が好きです。', '陶芸にハマっています'])
        self.assertIn('好き：珈琲', result)
        self.assertIn('最近：陶芸に夢中', result)
        self.assertEqual(timeline.extract([]), '')

    def test_invalid_account(self):
        self.assertEqual(timeline.recent('test/../other', lambda *args: self.fail()), [])

    def test_claude_before_local_extraction(self):
        from unittest.mock import patch
        with patch.object(timeline, 'recent', return_value=['陶芸にハマっています']):
            result = timeline.summarize('test', lambda *a, **kw: '話題：どんな器を作っていますか？')
            self.assertEqual(result['source'], 'claude')
            self.assertIn('器', result['digest'])
            def offline(*a, **kw):
                raise RuntimeError()
            result = timeline.summarize('test', offline)
            self.assertEqual(result['source'], 'extract')
            self.assertIn('陶芸', result['digest'])
