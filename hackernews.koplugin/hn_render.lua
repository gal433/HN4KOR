--[[--
HTML building for the Hacker News plugin.

Pure Lua: no KOReader modules, so it can be unit tested on a PC.
]]

local HnRender = {
    MAX_INDENT = 6,     -- comment levels that get more indentation
    MIN_ARTICLE_TEXT = 400, -- below this many characters, try a wider container
}

-- JSON null values (rapidjson.null) are not strings/numbers/tables, so these
-- helpers return nil for them.
local function str(v) if type(v) == "string" and v ~= "" then return v end end
local function num(v) if type(v) == "number" then return v end end
local function tbl(v) if type(v) == "table" then return v end end

local ENTITIES = { ["&"] = "&amp;", ["<"] = "&lt;", [">"] = "&gt;", ['"'] = "&quot;" }

function HnRender.escape(s)
    if s == nil then return "" end
    return (tostring(s):gsub('[&<>"]', ENTITIES))
end
local escape = HnRender.escape

function HnRender.timeAgo(ts, now)
    if type(ts) ~= "number" then return "" end
    local d = math.max(0, (now or os.time()) - ts)
    if d < 3600 then return string.format("%dm", math.max(1, math.floor(d / 60))) end
    if d < 86400 then return string.format("%dh", math.floor(d / 3600)) end
    return string.format("%dd", math.floor(d / 86400))
end

function HnRender.domain(url)
    if type(url) ~= "string" then return nil end
    local host = url:match("^%a[%w+.-]*://([^/?#:]+)")
    if not host then return nil end
    return (host:lower():gsub("^www%.", ""))
end

--- One line of story details: "389 points · 241 comments · 5h · sqlite.org".
function HnRender.storyMeta(story, now)
    local parts = {
        string.format("%d points", story.points or 0),
        string.format("%d comments", story.comments or 0),
    }
    local ago = HnRender.timeAgo(story.time, now)
    if ago ~= "" then parts[#parts + 1] = ago end
    local dom = HnRender.domain(story.url)
    if dom then parts[#parts + 1] = dom end
    return table.concat(parts, " · ")
end

--- Make a title safe to use as a file name (max 80 bytes, valid UTF-8 end).
function HnRender.safeFilename(title)
    local name = tostring(title or "story"):gsub('[\\/:*?"<>|%c]', ""):gsub("%s+", " ")
    name = name:gsub("^[%s%.]+", ""):gsub("[%s%.]+$", "")
    if #name > 80 then
        name = name:sub(1, 80)
        -- Remove a cut multi-byte character at the end.
        name = name:gsub("[\192-\255][\128-\191]*$", "")
    end
    if name == "" then name = "story" end
    return name
end

---------------------------------------------------------------------------
-- Simple article extraction ("readability lite")
---------------------------------------------------------------------------

-- Case-insensitive Lua pattern for a plain word: "nav" -> "[Nn][Aa][Vv]".
local function ci(s)
    return (s:gsub("%a", function(c) return "[" .. c:upper() .. c:lower() .. "]" end))
end

-- Index of the last character of the element whose open tag starts at `start`.
-- Counts nested elements of the same tag. Returns nil when there is no close tag.
local function matchingEnd(html, tag, start)
    local open_pat = "<" .. ci(tag) .. "[%s/>]"
    local close_pat = "</" .. ci(tag) .. "%s*>"
    local depth, pos = 0, start
    while true do
        local os_ = html:find(open_pat, pos)
        local cs, ce = html:find(close_pat, pos)
        if not cs then return nil end
        if os_ and os_ < cs then
            depth = depth + 1
            pos = os_ + 1
        else
            depth = depth - 1
            pos = ce + 1
            if depth <= 0 then return ce end
        end
    end
end

--- Remove all elements of one tag, with their content.
function HnRender.removeBlocks(html, tag)
    local open_pat = "<" .. ci(tag) .. "[%s/>]"
    local out, pos = {}, 1
    while true do
        local s = html:find(open_pat, pos)
        if not s then break end
        out[#out + 1] = html:sub(pos, s - 1)
        local e = matchingEnd(html, tag, s)
        if not e then
            e = html:find(">", s, true) or #html
        end
        pos = e + 1
    end
    out[#out + 1] = html:sub(pos)
    return table.concat(out)
end

--- Content of the first element of one tag, or nil.
function HnRender.innerOf(html, tag)
    local s = html:find("<" .. ci(tag) .. "[%s>]")
    if not s then return nil end
    local gt = html:find(">", s, true)
    if not gt then return nil end
    local e = matchingEnd(html, tag, s)
    if not e then return html:sub(gt + 1) end
    local cs = e
    while cs > gt and html:sub(cs, cs) ~= "<" do cs = cs - 1 end
    return html:sub(gt + 1, cs - 1)
end

--- Number of visible text characters (approximate).
function HnRender.textLength(html)
    local text = html:gsub("<[^>]*>", " "):gsub("&%w+;", " "):gsub("%s+", " ")
    return #text
end

local STRIP_TAGS = {
    "script", "style", "noscript", "template", "svg", "math", "iframe", "object",
    "form", "nav", "header", "footer", "aside", "button", "select", "textarea",
    "picture", "video", "audio", "canvas", "dialog", "head",
}
local VOID_TAGS = { "img", "source", "input", "link", "meta", "embed", "track", "wbr" }

--- Get the main text of a web page. Returns an HTML fragment or nil.
function HnRender.extractReadable(html)
    if type(html) ~= "string" or html == "" then return nil end
    html = html:gsub("<!%-%-.-%-%->", "")
    for _i, tag in ipairs(STRIP_TAGS) do
        html = HnRender.removeBlocks(html, tag)
    end
    for _i, tag in ipairs(VOID_TAGS) do
        html = html:gsub("<" .. ci(tag) .. "[^>]*>", "")
    end
    -- Inline styles and classes fight with the reader's own fonts and margins.
    html = html:gsub("%s" .. ci("style") .. "%s*=%s*\"[^\"]*\"", "")
               :gsub("%s" .. ci("style") .. "%s*=%s*'[^']*'", "")
               :gsub("%s" .. ci("class") .. "%s*=%s*\"[^\"]*\"", "")

    for _i, tag in ipairs({ "article", "main", "body" }) do
        local inner = HnRender.innerOf(html, tag)
        if inner and HnRender.textLength(inner) >= HnRender.MIN_ARTICLE_TEXT then
            return inner
        end
    end
    if HnRender.textLength(html) > 0 then return html end
    return nil
end

--- Convert ISO-8859-1 / Windows-1252 bytes to UTF-8 (approximate for 0x80-0x9F).
function HnRender.latin1ToUtf8(s)
    return (s:gsub("[\128-\255]", function(c)
        local b = c:byte()
        return string.char(0xC0 + math.floor(b / 64), 0x80 + (b % 64))
    end))
end

--- Find the character set of a page from its Content-Type or <meta> tag.
function HnRender.charset(html, content_type)
    local cs = type(content_type) == "string" and content_type:lower():match("charset=[\"']?([%w_%-]+)")
    if not cs and type(html) == "string" then
        cs = html:sub(1, 4096):lower():match("<meta[^>]-charset=[\"']?([%w_%-]+)")
    end
    return cs or "utf-8"
end

--- Turn a downloaded page into readable HTML. Returns fragment, or nil and a reason.
function HnRender.readableFromPage(body, content_type)
    local ctype = type(content_type) == "string" and content_type:lower() or ""
    if ctype ~= "" and not ctype:find("html", 1, true) and not ctype:find("xml", 1, true) then
        return nil, "This link is not a web page (" .. (ctype:match("^[^;]+") or ctype) .. ")."
    end
    local cs = HnRender.charset(body, content_type)
    if cs == "iso-8859-1" or cs == "latin1" or cs == "windows-1252" then
        body = HnRender.latin1ToUtf8(body)
    end
    local content = HnRender.extractReadable(body)
    if not content or HnRender.textLength(content) < 100 then
        return nil, "Could not find the article text on this page."
    end
    return content
end

---------------------------------------------------------------------------
-- Documents
---------------------------------------------------------------------------

local CSS = [[
body { margin: 0; }
h1 { font-size: 1.3em; margin: 0 0 0.3em 0; text-align: left; }
h2 { font-size: 1.1em; margin: 1.2em 0 0.4em 0; border-bottom: 1px solid #000; page-break-before: always; }
.meta { font-family: sans-serif; font-size: 0.75em; margin: 0 0 0.2em 0; text-indent: 0; }
.link { font-family: sans-serif; font-size: 0.7em; word-wrap: break-word; }
.selftext { margin-top: 0.8em; }
.c { margin-top: 0.6em; padding-left: 0.5em; border-left: 1px solid #000; }
.ct { margin-top: 0.9em; border-top: 1px solid #888; padding-top: 0.4em; }
.ca { font-family: sans-serif; font-size: 0.7em; font-weight: bold; margin: 0; text-indent: 0; }
.c p, .ct p { margin: 0.2em 0; text-indent: 0; }
.gone { font-style: italic; }
.note { font-family: sans-serif; font-size: 0.8em; border: 1px solid #000; padding: 0.4em; }
pre { white-space: pre-wrap; font-size: 0.75em; }
blockquote { margin: 0.4em 0 0.4em 1em; }
]]

function HnRender.document(title, body)
    return table.concat({
        '<!DOCTYPE html>\n<html><head><meta charset="utf-8"/>',
        "<title>", escape(title), "</title>",
        "<style>", CSS, "</style></head><body>",
        body,
        "</body></html>\n",
    })
end

-- Number of comments with text in a tree.
local function countTree(nodes)
    local n = 0
    for _i, c in ipairs(nodes or {}) do
        if type(c) == "table" then
            if str(c.text) then n = n + 1 end
            n = n + countTree(tbl(c.children))
        end
    end
    return n
end
HnRender.countComments = countTree

-- counter: { n = shown, limit = max shown, per_thread = max shown per top-level thread }
-- budget: what is left for the current top-level thread.
local function renderComments(nodes, depth, out, now, counter, budget)
    for _i, c in ipairs(nodes or {}) do
        if counter.n >= counter.limit then return end
        if type(c) == "table" then
            local text = str(c.text)
            local kids = tbl(c.children)
            if text or (kids and #kids > 0) then
                if depth == 0 then budget = { left = counter.per_thread } end
                if budget.left <= 0 then return end
                if text then
                    counter.n = counter.n + 1
                    budget.left = budget.left - 1
                end
                local level = math.min(depth, HnRender.MAX_INDENT)
                local head = escape(str(c.author) or "[deleted]")
                local ago = HnRender.timeAgo(num(c.created_at_i), now)
                if ago ~= "" then head = head .. " · " .. ago end
                if depth > HnRender.MAX_INDENT then
                    head = head .. string.format(" · level %d", depth + 1)
                end
                out[#out + 1] = string.format('<div class="c%s" style="margin-left: %dem">',
                    depth == 0 and "t" or "", level)
                out[#out + 1] = '<p class="ca">' .. head .. "</p>"
                out[#out + 1] = text or '<p class="gone">[deleted]</p>'
                out[#out + 1] = "</div>"
                renderComments(kids, depth + 1, out, now, counter, budget)
            end
        end
    end
end

--[[--
HTML for a comment tree. Returns html, number shown, total number.

With a limit, each top-level thread can use at most 1/5 of the limit (at least
10), so one very long thread does not push out all the other threads.
Use limit nil or 0 for no limit.
]]
function HnRender.comments(nodes, now, limit)
    local total = countTree(nodes)
    if not limit or limit <= 0 then limit = math.huge end
    local per_thread = limit == math.huge and math.huge or math.max(10, math.ceil(limit / 5))
    local out, counter = {}, { n = 0, limit = limit, per_thread = per_thread }
    renderComments(nodes, 0, out, now, counter, nil)
    return table.concat(out, "\n"), counter.n, total
end

--[[--
Build the full HTML file for a story.

@param story normalized story (see hn_api)
@param opts table:
  article (string|nil)        readable article HTML
  article_error (string|nil)  why there is no article
  include_article (bool)
  tree (table|nil)            Algolia item with .children
  include_comments (bool)
  comment_limit (number|nil)  max comments to show, nil or 0 for all
  now (number|nil)
]]
function HnRender.buildDocument(story, opts)
    opts = opts or {}
    local now = opts.now
    local out = {}
    out[#out + 1] = "<h1>" .. escape(story.title or "Untitled") .. "</h1>"
    out[#out + 1] = '<p class="meta">' .. escape(HnRender.storyMeta(story, now))
        .. (story.author and (" · by " .. escape(story.author)) or "") .. "</p>"
    if story.url then
        out[#out + 1] = '<p class="link">' .. escape(story.url) .. "</p>"
    end
    out[#out + 1] = string.format('<p class="link">news.ycombinator.com/item?id=%s</p>', tostring(story.id))
    local selftext = story.text or (opts.tree and str(opts.tree.text))
    if selftext then
        out[#out + 1] = '<div class="selftext">' .. selftext .. "</div>"
    end

    if opts.include_article and story.url then
        if opts.include_comments then out[#out + 1] = "<h2>Article</h2>" end
        if opts.article then
            out[#out + 1] = '<div class="article">' .. opts.article .. "</div>"
        else
            out[#out + 1] = '<p class="note">' .. escape(opts.article_error or "The article could not be loaded.")
                .. " Open the link above on another device to read it.</p>"
        end
    end

    if opts.include_comments then
        local html, shown, total = HnRender.comments(opts.tree and tbl(opts.tree.children), now, opts.comment_limit)
        if shown < total then
            out[#out + 1] = string.format("<h2>Comments (%d of %d)</h2>", shown, total)
        else
            out[#out + 1] = string.format("<h2>Comments (%d)</h2>", total)
        end
        out[#out + 1] = shown > 0 and html or '<p class="note">No comments yet.</p>'
        if shown < total then
            out[#out + 1] = string.format('<p class="note">Showing %d of %d comments. '
                .. "To see more, change the comment limit in the Hacker News menu, "
                .. "or read them at news.ycombinator.com/item?id=%s</p>", shown, total, tostring(story.id))
        end
    end
    return HnRender.document(story.title or "Hacker News", table.concat(out, "\n"))
end

return HnRender
