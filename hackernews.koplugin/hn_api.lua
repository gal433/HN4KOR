--[[--
Hacker News data access.

Story IDs come from the official Firebase API. Story details and comment trees
come from the Algolia HN API, because it returns many items in one request.

This module keeps its state (the loaded feeds) between KOReader screens,
because Lua caches required modules.

For tests, replace HnApi.http_get and HnApi.json_decode.
]]

local HnApi = {
    FIREBASE = "https://hacker-news.firebaseio.com/v0/",
    ALGOLIA = "https://hn.algolia.com/api/v1/",
    PAGE_SIZE = 30,
    USER_AGENT = "KOReader-HackerNews/0.1",
    -- Many news sites block unknown clients, so article downloads use a browser name.
    ARTICLE_USER_AGENT = "Mozilla/5.0 (X11; Linux armv7l) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/120.0 Safari/537.36",
    FEEDS = {
        { key = "top", name = "Top", path = "topstories" },
        { key = "new", name = "New", path = "newstories" },
        { key = "best", name = "Best", path = "beststories" },
        { key = "ask", name = "Ask HN", path = "askstories" },
        { key = "show", name = "Show HN", path = "showstories" },
    },
    state = { feeds = {} },
}

local function str(v) if type(v) == "string" and v ~= "" then return v end end
local function num(v) if type(v) == "number" then return v end end
local function tbl(v) if type(v) == "table" then return v end end

function HnApi.urlencode(s)
    return (tostring(s):gsub("[^%w%-_%.~]", function(c) return string.format("%%%02X", c:byte()) end))
end

function HnApi.resolveUrl(base, location)
    if location:match("^%a[%w+.-]*://") then return location end
    local scheme, host = base:match("^(%a[%w+.-]*)://([^/?#]+)")
    if not scheme then return location end
    if location:sub(1, 2) == "//" then return scheme .. ":" .. location end
    if location:sub(1, 1) == "/" then return scheme .. "://" .. host .. location end
    local dir = base:match("^(.*/)") or (base .. "/")
    if dir:match("^%a[%w+.-]*://$") or dir == scheme .. "://" then dir = base .. "/" end
    return dir .. location
end

--- Default HTTP GET for KOReader (LuaSocket + LuaSec). Follows redirects.
-- Returns body, headers or nil, error message.
function HnApi.http_get(url, user_agent)
    local http = require("socket.http")
    local ltn12 = require("ltn12")
    local socket = require("socket")
    local socketutil = require("socketutil")
    for _i = 1, 6 do
        local sink = {}
        socketutil:set_timeout(socketutil.LARGE_BLOCK_TIMEOUT, socketutil.LARGE_TOTAL_TIMEOUT)
        local code, headers = socket.skip(1, http.request{
            url = url,
            method = "GET",
            sink = ltn12.sink.table(sink),
            redirect = false,
            headers = {
                ["User-Agent"] = user_agent or HnApi.USER_AGENT,
                ["Accept"] = "text/html,application/xhtml+xml,application/json;q=0.9,*/*;q=0.8",
            },
        })
        socketutil:reset_timeout()
        if type(code) ~= "number" then
            return nil, "Network error: " .. tostring(code)
        end
        if code >= 300 and code < 400 and headers and headers.location then
            url = HnApi.resolveUrl(url, headers.location)
        elseif code >= 200 and code < 300 then
            return table.concat(sink), headers or {}
        else
            return nil, "HTTP error " .. code
        end
    end
    return nil, "Too many redirects"
end

function HnApi.json_decode(body)
    local ok, rapidjson = pcall(require, "rapidjson")
    if ok then return rapidjson.decode(body) end
    return require("json").decode(body)
end

function HnApi:fetchJson(url)
    local body, err = self.http_get(url)
    if not body then error(err or "Download failed", 0) end
    local ok, data = pcall(self.json_decode, body)
    if not ok or data == nil then error("Bad data from " .. url, 0) end
    return data
end

---------------------------------------------------------------------------
-- Normalized story: { id, title, url, points, comments, author, time, text }
---------------------------------------------------------------------------

function HnApi.storyFromAlgolia(hit)
    local id = tonumber(hit.objectID or hit.id)
    if not id then return nil end
    return {
        id = id,
        title = str(hit.title) or "Untitled",
        url = str(hit.url),
        points = num(hit.points) or 0,
        comments = num(hit.num_comments) or 0,
        author = str(hit.author),
        time = num(hit.created_at_i),
        text = str(hit.story_text) or str(hit.text),
    }
end

function HnApi.storyFromFirebase(item)
    local id = num(item.id)
    if not id or item.deleted == true or item.dead == true then return nil end
    return {
        id = id,
        title = str(item.title) or "Untitled",
        url = str(item.url),
        points = num(item.score) or 0,
        comments = num(item.descendants) or 0,
        author = str(item.by),
        time = num(item.time),
        text = str(item.text),
    }
end

--- Details for a list of story IDs, in the same order. 2 requests in most cases.
function HnApi:fetchStories(ids)
    local by_id = {}
    if #ids > 0 then
        local tags = {}
        for i, id in ipairs(ids) do tags[i] = "story_" .. id end
        local url = self.ALGOLIA .. "search?hitsPerPage=" .. #ids
            .. "&tags=" .. HnApi.urlencode("(" .. table.concat(tags, ",") .. ")")
        local ok, data = pcall(self.fetchJson, self, url)
        if ok and tbl(data) then
            for _i, hit in ipairs(tbl(data.hits) or {}) do
                local s = HnApi.storyFromAlgolia(hit)
                if s then by_id[s.id] = s end
            end
        end
    end
    local out = {}
    for _i, id in ipairs(ids) do
        local s = by_id[id]
        if not s then
            -- Algolia can be a few minutes late for new stories, and it does not
            -- index jobs. Use the official API for each missing item.
            local ok, item = pcall(self.fetchJson, self, self.FIREBASE .. "item/" .. id .. ".json")
            if ok and tbl(item) then s = HnApi.storyFromFirebase(item) end
        end
        if s then out[#out + 1] = s end
    end
    return out
end

---------------------------------------------------------------------------
-- Feeds
---------------------------------------------------------------------------

function HnApi:getFeed(key)
    for _i, feed in ipairs(self.FEEDS) do
        if feed.key == key then return feed end
    end
    return self.FEEDS[1]
end

function HnApi:hasFeed(key)
    return self.state.feeds[key] ~= nil
end

function HnApi:getStories(key)
    local f = self.state.feeds[key]
    return f and f.stories or {}
end

function HnApi:hasMore(key)
    local f = self.state.feeds[key]
    return f ~= nil and f.next_index <= #f.ids
end

--- Load the next page of a feed. Returns the number of new stories.
function HnApi:loadMore(key)
    local f = self.state.feeds[key]
    if not f then return self:loadFeed(key) end
    local slice = {}
    local last = math.min(#f.ids, f.next_index + self.PAGE_SIZE - 1)
    for i = f.next_index, last do slice[#slice + 1] = f.ids[i] end
    local stories = self:fetchStories(slice)
    for _i, s in ipairs(stories) do f.stories[#f.stories + 1] = s end
    f.next_index = last + 1
    return #stories
end

--- Load (or reload) a feed from the start. Returns the number of stories.
function HnApi:loadFeed(key, refresh)
    if self.state.feeds[key] and not refresh then return #self.state.feeds[key].stories end
    local feed = self:getFeed(key)
    local ids = self:fetchJson(self.FIREBASE .. feed.path .. ".json")
    if not tbl(ids) then error("Bad story list", 0) end
    local clean = {}
    for _i, id in ipairs(ids) do
        if num(id) then clean[#clean + 1] = id end
    end
    local old = self.state.feeds[key]
    self.state.feeds[key] = { ids = clean, stories = {}, next_index = 1, loaded_at = os.time() }
    local ok, res = pcall(self.loadMore, self, key)
    if not ok then
        self.state.feeds[key] = old -- keep the old list if the new one failed
        error(res, 0)
    end
    return res
end

---------------------------------------------------------------------------
-- Items and articles
---------------------------------------------------------------------------

--- Story with its full comment tree (Algolia). Top-level comments are put in
-- Hacker News rank order with one extra request to the official API.
function HnApi:getItemTree(id)
    local tree = self:fetchJson(self.ALGOLIA .. "items/" .. id)
    if not tbl(tree) then error("Bad comment data", 0) end
    local children = tbl(tree.children)
    if children and #children > 1 then
        local ok, item = pcall(self.fetchJson, self, self.FIREBASE .. "item/" .. id .. ".json")
        local kids = ok and tbl(item) and tbl(item.kids)
        if kids then
            local rank = {}
            for i, kid in ipairs(kids) do rank[kid] = i end
            local big = #kids + 1
            for i, c in ipairs(children) do c._pos = i end
            table.sort(children, function(a, b)
                local ra, rb = rank[num(a.id)] or big, rank[num(b.id)] or big
                if ra ~= rb then return ra < rb end
                return a._pos < b._pos
            end)
        end
    end
    return tree
end

--- Download a linked page. Returns body, content type.
function HnApi:fetchArticle(url)
    local body, headers = self.http_get(url, self.ARTICLE_USER_AGENT)
    if not body then error(headers or "Download failed", 0) end
    local ctype = type(headers) == "table" and (headers["content-type"] or headers["Content-Type"]) or nil
    return body, ctype
end

return HnApi
