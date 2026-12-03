--[[
Offline tests for the Hacker News plugin. Run with tests/run_tests.py.

The Python runner gives these globals:
  TMP_DIR                 a temporary folder
  py_isdir, py_mkdir, py_listdir, py_mtime   file system helpers
]]

local failures, passed = 0, 0
local function test(name, fn)
    local ok, err = pcall(fn)
    if ok then
        passed = passed + 1
        print("ok   " .. name)
    else
        failures = failures + 1
        print("FAIL " .. name .. "\n     " .. tostring(err))
    end
end
local function eq(a, b, msg)
    if a ~= b then error((msg or "values differ") .. ": expected [" .. tostring(b) .. "], got [" .. tostring(a) .. "]", 2) end
end
local function has(s, sub, msg)
    if type(s) ~= "string" or not s:find(sub, 1, true) then
        error((msg or "missing text") .. ": [" .. sub .. "]", 2)
    end
end
local function hasnot(s, sub, msg)
    if s:find(sub, 1, true) then error((msg or "unwanted text") .. ": [" .. sub .. "]", 2) end
end

local HnRender = require("hn_render")
local HnApi = require("hn_api")

---------------------------------------------------------------------------
-- hn_render
---------------------------------------------------------------------------

test("escape", function()
    eq(HnRender.escape('<a href="x">&</a>'), "&lt;a href=&quot;x&quot;&gt;&amp;&lt;/a&gt;")
    eq(HnRender.escape(nil), "")
end)

test("timeAgo", function()
    eq(HnRender.timeAgo(1000, 1000), "1m")
    eq(HnRender.timeAgo(1000, 1000 + 5 * 60), "5m")
    eq(HnRender.timeAgo(1000, 1000 + 3 * 3600 + 5), "3h")
    eq(HnRender.timeAgo(1000, 1000 + 2 * 86400), "2d")
    eq(HnRender.timeAgo(nil, 1000), "")
end)

test("domain", function()
    eq(HnRender.domain("https://www.SQLite.org/whentouse.html"), "sqlite.org")
    eq(HnRender.domain("http://example.com:8080/x"), "example.com")
    eq(HnRender.domain("not a url"), nil)
    eq(HnRender.domain(nil), nil)
end)

test("storyMeta", function()
    local m = HnRender.storyMeta({ points = 10, comments = 2, time = 0, url = "https://a.com/x" }, 7200)
    eq(m, "10 points · 2 comments · 2h · a.com")
end)

test("safeFilename", function()
    eq(HnRender.safeFilename('Ask HN: What/why? "x" <y>'), "Ask HN Whatwhy x y")
    eq(HnRender.safeFilename("..."), "story")
    local long = string.rep("é", 60) -- 120 bytes
    local name = HnRender.safeFilename(long)
    assert(#name <= 80, "too long")
    eq(#name % 2, 0, "cut in the middle of a UTF-8 character")
end)

test("removeBlocks handles nesting and case", function()
    local html = "a<NAV class=x>b<nav>c</nav>d</Nav>e<script>x</script>f"
    html = HnRender.removeBlocks(html, "nav")
    html = HnRender.removeBlocks(html, "script")
    eq(html, "aef")
end)

test("removeBlocks keeps similar tag names", function()
    eq(HnRender.removeBlocks("<navigation>x</navigation><nav>y</nav>", "nav"), "<navigation>x</navigation>")
end)

test("innerOf", function()
    eq(HnRender.innerOf("<body><div>x<div>y</div></div></body>", "div"), "x<div>y</div>")
    eq(HnRender.innerOf("<p>x", "div"), nil)
end)

local PAGE = [[
<html><head><title>T</title><style>body{}</style><script>var a="<article>";</script></head>
<body class="b"><header><nav><a href="/">Home</a></nav></header>
<!-- comment <article> -->
<article style="color:red"><h1>Real title</h1><img src="x.png" alt="pic">
<p>]] .. string.rep("Real article text. ", 40) .. [[</p>
<aside>Related links</aside><figure>Figure caption</figure></article>
<footer>Copyright</footer></body></html>]]

test("extractReadable picks article and removes clutter", function()
    local out = HnRender.extractReadable(PAGE)
    has(out, "Real title")
    has(out, "Real article text.")
    has(out, "Figure caption")
    for _i, bad in ipairs({ "Home", "Related links", "Copyright", "<img", "style=", "var a", "<!--" }) do
        hasnot(out, bad)
    end
end)

test("extractReadable falls back to body when article is short", function()
    local html = "<body><article>tiny</article><div>" .. string.rep("Body text here. ", 40) .. "</div></body>"
    local out = HnRender.extractReadable(html)
    has(out, "Body text here.")
    has(out, "tiny")
end)

test("readableFromPage rejects PDF and empty pages", function()
    local out, err = HnRender.readableFromPage("%PDF-1.4", "application/pdf")
    eq(out, nil)
    has(err, "application/pdf")
    out, err = HnRender.readableFromPage("<html><body><nav>x</nav></body></html>", "text/html")
    eq(out, nil)
    has(err, "Could not find")
end)

test("readableFromPage converts Latin-1", function()
    local body = "<body><p>" .. string.rep("caf\233 ", 40) .. "</p></body>"
    local out = HnRender.readableFromPage(body, "text/html; charset=ISO-8859-1")
    has(out, "café")
end)

local TREE = {
    id = 1, title = "Story", text = nil,
    children = {
        { id = 2, author = "alice", created_at_i = 0, text = "<p>Top comment</p>", children = {
            { id = 3, author = "bob", created_at_i = 0, text = "<p>Reply</p>", children = {} },
        } },
        { id = 4, author = false, text = false, children = {} }, -- deleted, no replies: hidden
        { id = 5, author = false, text = false, children = {      -- deleted with a reply: shown
            { id = 6, author = "carol", created_at_i = 0, text = "<p>Orphan reply</p>", children = {} },
        } },
    },
}

test("comments renders tree, skips empty deleted comments", function()
    local html, count = HnRender.comments(TREE.children, 3600)
    eq(count, 3)
    has(html, "alice · 1h")
    has(html, "<p>Top comment</p>")
    has(html, 'class="ct" style="margin-left: 0em"')
    has(html, 'class="c" style="margin-left: 1em"')
    has(html, "[deleted]")
    has(html, "Orphan reply")
end)

test("comments caps indentation for deep threads", function()
    local node = { author = "z", text = "<p>deep</p>", children = {} }
    local root = node
    for i = 1, 10 do
        node = { author = "a" .. i, text = "<p>x</p>", children = { node } }
    end
    local html = HnRender.comments({ node }, 0)
    hasnot(html, "margin-left: 7em")
    has(html, "level 11")
    assert(root)
end)

test("comment limit: global cap and per-thread cap", function()
    local function thread(id, replies)
        local kids = {}
        for i = 1, replies do kids[i] = { id = id * 100 + i, author = "r", text = "<p>r</p>", children = {} } end
        return { id = id, author = "t" .. id, text = "<p>top" .. id .. "</p>", children = kids }
    end
    local nodes = { thread(1, 50), thread(2, 50), thread(3, 2) }
    local html, shown, total = HnRender.comments(nodes, 0)
    eq(shown, 105); eq(total, 105)
    html, shown, total = HnRender.comments(nodes, 0, 50) -- 10 per thread
    eq(total, 105)
    eq(shown, 23)
    has(html, "top1"); has(html, "top2"); has(html, "top3")
    html, shown = HnRender.comments(nodes, 0, 12) -- global cap stops in thread 2
    eq(shown, 12)
    hasnot(html, "top3")
end)

test("buildDocument shows a note when comments are cut", function()
    local nodes = {}
    for i = 1, 30 do nodes[i] = { id = i, author = "a", text = "<p>x</p>", children = {} } end
    local doc = HnRender.buildDocument({ id = 5, title = "T" },
        { include_comments = true, tree = { children = nodes }, comment_limit = 20 })
    has(doc, "<h2>Comments (20 of 30)</h2>")
    has(doc, "Showing 20 of 30 comments.")
    doc = HnRender.buildDocument({ id = 5, title = "T" },
        { include_comments = true, tree = { children = nodes }, comment_limit = 0 })
    has(doc, "<h2>Comments (30)</h2>")
    hasnot(doc, "Showing")
end)

test("buildDocument article + comments", function()
    local story = { id = 1, title = "A <b> title", url = "https://x.com/a", points = 5, comments = 3, author = "dan", time = 0 }
    local doc = HnRender.buildDocument(story, {
        article = "<p>Body</p>", include_article = true, tree = TREE, include_comments = true, now = 60,
    })
    has(doc, '<meta charset="utf-8"/>')
    has(doc, "<h1>A &lt;b&gt; title</h1>")
    has(doc, "by dan")
    has(doc, "<h2>Article</h2>")
    has(doc, "<p>Body</p>")
    has(doc, "<h2>Comments (3)</h2>")
    has(doc, "news.ycombinator.com/item?id=1")
end)

test("buildDocument shows article error and self text", function()
    local story = { id = 2, title = "Ask HN: x", text = "<p>Question?</p>" }
    local doc = HnRender.buildDocument(story, { include_comments = true, tree = { children = {} } })
    has(doc, "<p>Question?</p>")
    has(doc, "No comments yet.")
    hasnot(doc, "<h2>Article</h2>")
    story = { id = 3, title = "Link", url = "https://x.com" }
    doc = HnRender.buildDocument(story, { include_article = true, article_error = "Nope." })
    has(doc, "Nope.")
end)

---------------------------------------------------------------------------
-- hn_api with a fake network
---------------------------------------------------------------------------

local responses, requested = {}, {}
HnApi.http_get = function(url)
    requested[#requested + 1] = url
    local r = responses[url]
    if r == nil then return nil, "no fake response for " .. url end
    if type(r) == "table" and r._body then return r._body, r._headers end
    return r, {}
end
HnApi.json_decode = function(body) return body end -- fake responses are already tables

local F, A = HnApi.FIREBASE, HnApi.ALGOLIA
local function searchUrl(ids)
    local tags = {}
    for i, id in ipairs(ids) do tags[i] = "story_" .. id end
    return A .. "search?hitsPerPage=" .. #ids .. "&tags=" .. HnApi.urlencode("(" .. table.concat(tags, ",") .. ")")
end

test("urlencode and resolveUrl", function()
    eq(HnApi.urlencode("(story_1,story_2)"), "%28story_1%2Cstory_2%29")
    eq(HnApi.resolveUrl("https://a.com/x/y", "https://b.com/z"), "https://b.com/z")
    eq(HnApi.resolveUrl("https://a.com/x/y", "/z"), "https://a.com/z")
    eq(HnApi.resolveUrl("https://a.com/x/y", "//c.com/z"), "https://c.com/z")
    eq(HnApi.resolveUrl("https://a.com/x/y", "z"), "https://a.com/x/z")
    eq(HnApi.resolveUrl("https://a.com", "z"), "https://a.com/z")
end)

test("loadFeed keeps feed order and fills gaps from Firebase", function()
    HnApi.PAGE_SIZE = 3
    responses[F .. "topstories.json"] = { 30, 10, 20, 40, 50 }
    responses[searchUrl({ 30, 10, 20 })] = { hits = {
        { objectID = "10", title = "Ten", url = "https://ten.com", points = 1, num_comments = 2, author = "a", created_at_i = 5 },
        { objectID = "30", title = "Thirty", points = 3, num_comments = 0, story_text = "<p>self</p>" },
    } }
    responses[F .. "item/20.json"] = { id = 20, title = "Twenty (job)", score = 7, by = "j", time = 9 }
    eq(HnApi:loadFeed("top"), 3)
    local s = HnApi:getStories("top")
    eq(#s, 3)
    eq(s[1].title, "Thirty"); eq(s[1].text, "<p>self</p>"); eq(s[1].url, nil)
    eq(s[2].title, "Ten"); eq(s[2].comments, 2)
    eq(s[3].title, "Twenty (job)"); eq(s[3].points, 7)
    eq(HnApi:hasMore("top"), true)
end)

test("loadMore loads the next page and stops at the end", function()
    responses[searchUrl({ 40, 50 })] = { hits = {
        { objectID = "50", title = "Fifty" }, { objectID = "40", title = "Forty" },
    } }
    eq(HnApi:loadMore("top"), 2)
    local s = HnApi:getStories("top")
    eq(#s, 5)
    eq(s[4].title, "Forty"); eq(s[5].title, "Fifty")
    eq(HnApi:hasMore("top"), false)
end)

test("loadFeed uses cache, refresh failure keeps old list", function()
    local before = #requested
    eq(HnApi:loadFeed("top"), 5)
    eq(#requested, before, "used the network when the feed was cached")
    responses[F .. "topstories.json"] = nil
    local ok = pcall(HnApi.loadFeed, HnApi, "top", true)
    eq(ok, false)
    eq(#HnApi:getStories("top"), 5)
end)

test("deleted Firebase items are skipped", function()
    eq(HnApi.storyFromFirebase({ id = 1, deleted = true }), nil)
    eq(HnApi.storyFromFirebase({ id = 1, dead = true }), nil)
end)

test("getItemTree sorts top-level comments by HN rank", function()
    responses[A .. "items/77"] = { id = 77, children = {
        { id = 1, text = "one" }, { id = 2, text = "two" }, { id = 3, text = "three" }, { id = 4, text = "new" },
    } }
    responses[F .. "item/77.json"] = { id = 77, kids = { 3, 1, 2 } }
    local tree = HnApi:getItemTree(77)
    eq(tree.children[1].id, 3); eq(tree.children[2].id, 1)
    eq(tree.children[3].id, 2); eq(tree.children[4].id, 4)
end)

test("getItemTree still works when Firebase fails", function()
    responses[A .. "items/78"] = { id = 78, children = { { id = 2 }, { id = 1 } } }
    local tree = HnApi:getItemTree(78)
    eq(tree.children[1].id, 2)
end)

---------------------------------------------------------------------------
-- main.lua with fake KOReader modules
---------------------------------------------------------------------------

local shown, closed, opened, actions, settings = {}, {}, {}, {}, {}
local function new(cls, o) o = o or {}; setmetatable(o, { __index = cls }); return o end

local lfs_stub = {
    attributes = function(path, key)
        if not py_isdir(path) then
            local f = io.open(path, "rb")
            if not f then return nil end
            f:close()
            local attr = { mode = "file", modification = py_mtime(path) }
            if key then return attr[key] end
            return attr
        end
        local attr = { mode = "directory", modification = py_mtime(path) }
        if key then return attr[key] end
        return attr
    end,
    mkdir = function(path) return py_mkdir(path) end,
    dir = function(path)
        local names, i = py_listdir(path), 0
        return function() i = i + 1; return names[i] end
    end,
}

local net = { connected = false }
local scheduled, removed_history, subprocesses = {}, {}, {}
local order_fm = { tools = { "read_timer", "calibre", "more_tools" } }
local order_reader = { tools = { "read_timer", "more_tools" } }

local stubs = {
    ["ui/widget/buttondialog"] = { new = function(cls, o) o.kind = "ButtonDialog"; return new(cls, o) end },
    ["datastorage"] = { getDataDir = function() return TMP_DIR .. "/koreader" end },
    ["device"] = { home_dir = TMP_DIR .. "/documents" },
    ["dispatcher"] = { registerAction = function(_, name, a) actions[name] = a end },
    ["ui/widget/infomessage"] = { new = function(cls, o) o.kind = "InfoMessage"; return new(cls, o) end },
    ["ui/widget/menu"] = {
        new = function(cls, o) o.kind = "Menu"; return new(cls, o) end,
        switchItemTable = function(self, title, items, n) self.title, self.item_table, self.itemnumber = title, items, n end,
    },
    ["ui/network/manager"] = {
        runWhenOnline = function(_, cb) cb() end,
        isConnected = function() return net.connected end,
    },
    ["ui/uimanager"] = {
        show = function(_, w) shown[#shown + 1] = w end,
        close = function(_, w) closed[#closed + 1] = w end,
        forceRePaint = function() end,
        scheduleIn = function(_, sec, fn) scheduled[#scheduled + 1] = { sec = sec, fn = fn } end,
    },
    ["ui/widget/container/widgetcontainer"] = {
        extend = function(cls, o) o = o or {}; o.__index = o; return setmetatable(o, { __index = cls }) end,
        new = function(cls, o) o = o or {}; setmetatable(o, cls); if o.init then o:init() end; return o end,
    },
    ["ffi/util"] = {
        template = function(s, ...)
            local args = { ... }
            return (s:gsub("%%(%d)", function(i) return tostring(args[tonumber(i)]) end))
        end,
        purgeDir = function() end,
        realpath = function(p) return p end,
        -- Runs the "child" at once, in this process.
        runInSubProcess = function(fn)
            local pid = 1000 + #subprocesses
            subprocesses[#subprocesses + 1] = { pid = pid, done = false }
            fn(pid)
            return pid
        end,
        isSubProcessDone = function(pid)
            for _i, sp in ipairs(subprocesses) do
                if sp.pid == pid then return sp.done end
            end
            return true
        end,
    },
    ["libs/libkoreader-lfs"] = lfs_stub,
    ["logger"] = { warn = function(...) print("     [warn]", ...) end, dbg = function() end, info = function() end },
    ["gettext"] = setmetatable({}, { __call = function(_, s) return s end }),
    ["apps/reader/readerui"] = { showReader = function(_, path) opened[#opened + 1] = { how = "showReader", path = path } end },
    ["readhistory"] = { removeItemByPath = function(_, path) removed_history[#removed_history + 1] = path end },
    ["ui/elements/filemanager_menu_order"] = order_fm,
    ["ui/elements/reader_menu_order"] = order_reader,
}
stubs["ui/widget/container/widgetcontainer"].__index = stubs["ui/widget/container/widgetcontainer"]
for name, mod in pairs(stubs) do
    package.preload[name] = function() return mod end
end
G_reader_settings = { -- luacheck: ignore
    readSetting = function(_, k) return settings[k] end,
    saveSetting = function(_, k, v) settings[k] = v end,
}

local function last(kind)
    for i = #shown, 1, -1 do
        if shown[i].kind == kind then return shown[i] end
    end
end

local function readFile(path)
    local f = assert(io.open(path, "rb")); local data = f:read("*a"); f:close()
    return data
end

-- On a device these folders always exist.
py_mkdir(TMP_DIR .. "/koreader")
py_mkdir(TMP_DIR .. "/documents")

local menu_registered
local fake_fm = { menu = { registerToMainMenu = function(_, p) menu_registered = p end } }

test("main.lua loads and registers menu and gesture action", function()
    local Plugin = dofile(PLUGIN_DIR .. "/main.lua")
    local plugin = Plugin:new{ ui = fake_fm }
    eq(menu_registered, plugin)
    local items = {}
    plugin:addToMainMenu(items)
    eq(items.hackernews.text, "Hacker News")
    eq(items.hackernews.sorting_hint, "tools")
    eq(actions.hackernews_show.event, "ShowHackerNews")
    _G.__plugin = plugin
end)

test("menu item is first in the Tools tab, once", function()
    Plugin2 = getmetatable(_G.__plugin).__index
    Plugin2:new{ ui = fake_fm } -- a second instance must not add it again
    eq(order_fm.tools[1], "hackernews"); eq(order_fm.tools[2], "read_timer"); eq(#order_fm.tools, 4)
    eq(order_reader.tools[1], "hackernews"); eq(#order_reader.tools, 3)
end)

test("menu shows the cached story list", function()
    local plugin = _G.__plugin
    plugin:onShowHackerNews()
    local menu = last("Menu")
    assert(menu, "no menu shown")
    eq(menu.title, "Hacker News · Top")
    eq(#menu.item_table, 5)
    eq(menu.item_table[2].text, "2. Ten")
    eq(menu.item_table[2].mandatory, "1 · 2")
end)

test("feed dialog switches to a new feed", function()
    local plugin = _G.__plugin
    responses[F .. "askstories.json"] = { 90 }
    responses[searchUrl({ 90 })] = { hits = { { objectID = "90", title = "Ask HN: Why?" } } }
    plugin.menu.onLeftButtonTap()
    local dialog = last("ButtonDialog")
    eq(dialog.buttons[1][1].text, "Top (current)")
    eq(dialog.buttons[7][1].text, "Comment limit: 300")
    dialog.buttons[4][1].callback() -- Ask HN
    eq(settings.hackernews_feed, "ask")
    eq(plugin.menu.title, "Hacker News · Ask HN")
    eq(#plugin.menu.item_table, 1)
end)

test("comment limit dialog saves the setting", function()
    local plugin = _G.__plugin
    plugin:showLimitDialog()
    local dialog = last("ButtonDialog")
    eq(dialog.buttons[1][2].text, "[300]")
    eq(dialog.buttons[1][4].text, "all")
    dialog.buttons[1][1].callback()
    eq(settings.hackernews_comment_limit, 100)
    eq(plugin:commentLimit(), 100)
    settings.hackernews_comment_limit = nil
end)

responses[A .. "items/10"] = { id = 10, children = { { id = 11, author = "x", text = "<p>Nice</p>" } } }
responses["https://ten.com"] = { _body = "<html><body><article><p>" .. string.rep("Words. ", 100)
    .. "</p></article></body></html>", _headers = { ["content-type"] = "text/html; charset=utf-8" } }

test("long press shows the story options", function()
    local plugin = _G.__plugin
    settings.hackernews_feed = "top"
    plugin:onShowHackerNews()
    local item = plugin.menu.item_table[2]
    eq(plugin.menu:onMenuHold(item), true)
    local dialog = last("ButtonDialog")
    eq(#dialog.buttons, 5)
    eq(dialog.buttons[1][1].text, "Open (article + comments)")
    eq(dialog.buttons[3][1].text, "Comments only (2)")
    dialog.buttons[3][1].callback()
    local o = opened[#opened]
    eq(o.how, "showReader")
    has(o.path, "/koreader/cache/hackernews/hn_10_comments.html")
    has(readFile(o.path), "<p>Nice</p>")
    eq(plugin.menu, nil, "list was not closed")
end)

test("tap opens article + comments, in the reader with switchDocument", function()
    local switched
    local plugin = getmetatable(_G.__plugin).__index:new{ ui = {
        menu = fake_fm.menu, document = {},
        switchDocument = function(_, path) switched = path end,
    } }
    plugin:onShowHackerNews()
    plugin.menu.item_table[2].callback() -- a tap
    has(switched, "hn_10_full.html")
    local html = readFile(switched)
    has(html, "<h2>Article</h2>"); has(html, "Words."); has(html, "<h2>Comments (1)</h2>")
    assert(html:find("Words.", 1, true) < html:find("Nice", 1, true), "comments must be below the article")
end)

test("a fresh cached story opens without the network", function()
    local plugin = _G.__plugin
    plugin:onShowHackerNews()
    local before_req, before_open = #requested, #opened
    plugin.menu.item_table[2].callback()
    eq(#requested, before_req, "used the network")
    eq(#opened, before_open + 1)
    has(opened[#opened].path, "hn_10_full.html")
end)

test("download again ignores the cache", function()
    local plugin = _G.__plugin
    local before = #requested
    plugin:openStory(HnApi:getStories("top")[2], { article = true, comments = true }, { reload = true })
    assert(#requested > before, "did not download")
end)

test("save for offline copies to the home folder", function()
    local plugin = _G.__plugin
    local story = HnApi:getStories("top")[2]
    local before = #opened
    plugin:openStory(story, { article = true, comments = true }, { save = true })
    eq(#opened, before, "save should not open the file")
    local msg = last("InfoMessage")
    has(msg.text, "Saved to:")
    has(msg.text, "/documents/Hacker News/Ten.html")
end)

test("network errors show a message and do not open anything", function()
    local plugin = _G.__plugin
    local before = #opened
    plugin:openStory({ id = 999, title = "Gone" }, { comments = true })
    eq(#opened, before)
    has(last("InfoMessage").text, "Could not load from Hacker News.")
end)

test("story files are removed from History, books are not", function()
    local plugin = _G.__plugin
    plugin.ui.document = { file = TMP_DIR .. "/koreader/cache/hackernews/hn_10_full.html" }
    plugin:onReaderReady()
    eq(#removed_history, 1)
    has(removed_history[1], "hn_10_full.html")
    plugin.ui.document = { file = TMP_DIR .. "/documents/Hacker News/Ten.html" }
    plugin:onReaderReady()
    plugin.ui.document = { file = "/mnt/us/documents/book.epub" }
    plugin:onReaderReady()
    eq(#removed_history, 1)
    plugin.ui.document = nil
end)

test("background download writes the missing stories only", function()
    local plugin = _G.__plugin
    net.connected = true
    for _i, id in ipairs({ 30, 20, 40, 50 }) do
        responses[A .. "items/" .. id] = { id = id, children = { { id = id * 10, author = "u", text = "<p>c" .. id .. "</p>" } } }
    end
    local before_sp, before_req = #subprocesses, #requested
    plugin:startPrefetch("top")
    eq(#subprocesses, before_sp + 1, "no background process")
    for _i, id in ipairs({ 30, 20, 40, 50 }) do
        local html = readFile(plugin:storyPath({ id = id }, { article = true, comments = true }))
        has(html, "<p>c" .. id .. "</p>")
    end
    -- hn_10_full.html was fresh, so story 10 was not downloaded again.
    for i = before_req + 1, #requested do
        assert(not requested[i]:find("items/10", 1, true), "downloaded a fresh story again")
    end
    eq(#scheduled > 0, true, "no poll scheduled")
end)

test("background download waits for a running one, then runs again", function()
    local plugin = _G.__plugin
    local sp = subprocesses[#subprocesses]
    local before_sp = #subprocesses
    HnApi.state.prefetch.again = nil
    plugin:startPrefetch("top") -- still "running"
    eq(#subprocesses, before_sp)
    eq(HnApi.state.prefetch.again, "top")
    sp.done = true
    scheduled[#scheduled].fn() -- poll: done, so it starts again (nothing left to do)
    eq(HnApi.state.prefetch.again, nil)
    eq(#subprocesses, before_sp, "all stories are fresh, so no new process")
end)

test("no background download without a network", function()
    local plugin = _G.__plugin
    net.connected = false
    local before_sp = #subprocesses
    os.remove(plugin:storyPath({ id = 30 }, { article = true, comments = true }))
    plugin:startPrefetch("top")
    eq(#subprocesses, before_sp)
end)

print(string.format("\n%d passed, %d failed", passed, failures))
return failures
