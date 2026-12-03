"""Run the plugin tests in LuaJIT 2.1 (the Lua engine that KOReader uses).

Needs: pip install lupa

    python tests/run_tests.py          offline tests
    python tests/run_tests.py --live   also call the real Hacker News APIs
"""
import json
import os
import sys
import tempfile
import urllib.request

try:
    from lupa import luajit21 as lupa
except ImportError:  # some platforms have no LuaJIT build
    from lupa import lua51 as lupa

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
PLUGIN_DIR = os.path.join(ROOT, "hackernews.koplugin").replace("\\", "/")
TESTS_DIR = os.path.join(ROOT, "tests").replace("\\", "/")


def new_runtime(tmp):
    lua = lupa.LuaRuntime(unpack_returned_tuples=True)
    g = lua.globals()
    g.package.path = PLUGIN_DIR + "/?.lua;" + g.package.path
    g.PLUGIN_DIR = PLUGIN_DIR
    g.TMP_DIR = tmp.replace("\\", "/")
    g.py_isdir = os.path.isdir
    g.py_mtime = lambda p: int(os.path.getmtime(p))

    def mkdir(p):
        try:
            os.mkdir(p)
            return True
        except OSError:
            return None

    g.py_mkdir = mkdir
    g.py_listdir = lambda p: lua.table_from([".", ".."] + os.listdir(p))
    return lua


def run_offline():
    with tempfile.TemporaryDirectory() as tmp:
        lua = new_runtime(tmp)
        return lua.execute(f'return dofile("{TESTS_DIR}/test_plugin.lua")')


def pair(res):
    """Lua returns 1 or 2 values; always give 2."""
    return res if isinstance(res, tuple) else (res, None)


def run_live():
    """Call the real APIs with Python HTTP, then parse and render with the plugin code."""
    print("\n--- live test ---")
    with tempfile.TemporaryDirectory() as tmp:
        lua = new_runtime(tmp)

        def http_get(url, user_agent=None):
            req = urllib.request.Request(url, headers={"User-Agent": user_agent or "KOReader-HackerNews/0.1 (test)"})
            with urllib.request.urlopen(req, timeout=30) as r:
                body = r.read().decode("utf-8", errors="replace")
                return body, lua.table_from({"content-type": r.headers.get("content-type", "")})

        def json_decode(body):
            return lua.table_from(json.loads(body), recursive=True)

        api = lua.eval('require("hn_api")')
        render = lua.eval('require("hn_render")')
        api.http_get = http_get
        api.json_decode = json_decode

        n = lua.eval('function(api) return api:loadFeed("top") end')(api)
        stories = api.getStories(api, "top")
        print(f"top stories loaded: {n}")
        assert n >= 25, "too few stories"
        for i in range(1, 6):
            s = stories[i]
            print(f"  {i}. {s.title}  ({s.points} points, {s.comments} comments)")
        # Pick the story with the most comments on page 1 that also has a URL.
        best = max((stories[i] for i in range(1, n + 1) if stories[i].url), key=lambda s: s.comments)
        tree = api.getItemTree(api, best.id)
        out = os.path.join(tmp, "story.html")
        article_err = None
        try:
            body, ctype = api.fetchArticle(api, best.url)
            article, article_err = pair(render.readableFromPage(body, ctype))
        except Exception as e:  # noqa: BLE001
            article, article_err = None, str(e)
        html = render.buildDocument(best, lua.table_from({
            "article": article, "article_error": article_err, "include_article": True,
            "tree": tree, "include_comments": True,
        }))
        with open(out, "w", encoding="utf-8") as f:
            f.write(html)
        rendered = lua.eval("function(r, t) local h, n = r.comments(t.children); return n end")(render, tree)
        print(f"story: {best.title}")
        print(f"  article: {'%d chars' % len(article) if article else 'none (' + str(article_err) + ')'}")
        print(f"  comments rendered: {rendered} (HN count {best.comments})")
        print(f"  HTML size: {len(html)} bytes")
        assert rendered > 0, "no comments rendered"
        # Article extraction on the first 10 linked stories.
        good = 0
        for i in range(1, min(n, 10) + 1):
            s = stories[i]
            if not s.url:
                continue
            try:
                body, ctype = api.fetchArticle(api, s.url)
                art, err = pair(render.readableFromPage(body, ctype))
            except Exception as e:  # noqa: BLE001
                art, err = None, str(e)
            good += 1 if art else 0
            print(f"  article {i}: {'%6d chars' % len(art) if art else 'none: ' + str(err)[:60]}  {render.domain(s.url)}")
        print(f"  articles extracted: {good}")
        keep = os.environ.get("HN_LIVE_OUT")
        if keep:
            with open(keep, "w", encoding="utf-8") as f:
                f.write(html)
            print(f"  saved to {keep}")
    return 0


if __name__ == "__main__":
    failures = run_offline()
    if "--live" in sys.argv:
        run_live()
    sys.exit(1 if failures else 0)
