--[[--
Hacker News reader for KOReader.

Adds "Hacker News" at the top of the Tools menu (and a gesture action). Shows
the story list as a native KOReader list. A tap opens the article with the
comments below it, as an HTML file in the normal reader. A long press shows
more options.

Stories are downloaded in a background process, so most of them open at once.
Story files are kept out of the reading History.
]]

local ButtonDialog = require("ui/widget/buttondialog")
local DataStorage = require("datastorage")
local Device = require("device")
local Dispatcher = require("dispatcher")
local InfoMessage = require("ui/widget/infomessage")
local Menu = require("ui/widget/menu")
local NetworkMgr = require("ui/network/manager")
local UIManager = require("ui/uimanager")
local WidgetContainer = require("ui/widget/container/widgetcontainer")
local ffiutil = require("ffi/util")
local lfs = require("libs/libkoreader-lfs")
local logger = require("logger")
local _ = require("gettext")
local T = ffiutil.template

-- Local modules: these must be required here, at load time, because KOReader
-- adds the plugin folder to package.path only while it loads main.lua.
local HnApi = require("hn_api")
local HnRender = require("hn_render")

local CACHE_MAX_AGE = 7 * 24 * 3600 -- delete cached files after this many seconds
local OPEN_MAX_AGE = 6 * 3600       -- open a cached story without download if newer than this
local PREFETCH_SKIP_AGE = 30 * 60   -- background download skips stories newer than this
local PREFETCH_POLL = 10            -- seconds between checks of the background process
local DEFAULT_COMMENT_LIMIT = 300
local COMMENT_LIMITS = { 100, 300, 1000, 0 } -- 0 = all

local FULL = { article = true, comments = true }

local HackerNews = WidgetContainer:extend{
    name = "hackernews",
    is_doc_only = false,
}

--- Put our menu item first in the Tools tab. The order tables are shared
-- (cached by require), so this changes the order for the file manager and the reader.
local function putFirstInTools(order_module)
    local ok, order = pcall(require, order_module)
    if not ok or type(order) ~= "table" or type(order.tools) ~= "table" then return end
    for _i, id in ipairs(order.tools) do
        if id == "hackernews" then return end
    end
    table.insert(order.tools, 1, "hackernews")
end

function HackerNews:init()
    putFirstInTools("ui/elements/filemanager_menu_order")
    putFirstInTools("ui/elements/reader_menu_order")
    self:onDispatcherRegisterActions()
    self.ui.menu:registerToMainMenu(self)
end

function HackerNews:onDispatcherRegisterActions()
    Dispatcher:registerAction("hackernews_show", {
        category = "none",
        event = "ShowHackerNews",
        title = _("Hacker News"),
        general = true,
    })
end

function HackerNews:addToMainMenu(menu_items)
    menu_items.hackernews = {
        text = _("Hacker News"),
        sorting_hint = "tools", -- used only if a custom menu order leaves us out
        callback = function() self:onShowHackerNews() end,
    }
end

---------------------------------------------------------------------------
-- Files and settings
---------------------------------------------------------------------------

function HackerNews:currentFeedKey()
    return G_reader_settings:readSetting("hackernews_feed") or "top"
end

function HackerNews:commentLimit()
    local limit = G_reader_settings:readSetting("hackernews_comment_limit")
    if type(limit) ~= "number" then limit = DEFAULT_COMMENT_LIMIT end
    return limit
end

local function ensureDir(path)
    if lfs.attributes(path, "mode") ~= "directory" then
        lfs.mkdir(path)
    end
    return lfs.attributes(path, "mode") == "directory"
end

function HackerNews:cacheDir()
    local cache = DataStorage:getDataDir() .. "/cache"
    ensureDir(cache)
    local dir = cache .. "/hackernews"
    ensureDir(dir)
    -- Use the absolute path: the data folder can be "." on the Kindle.
    return ffiutil.realpath(dir) or dir
end

local function isStoryFile(path)
    return type(path) == "string" and path:match("/cache/hackernews/hn_[^/]+%.html$") ~= nil
end

local function kindOf(opts)
    if opts.article and opts.comments then return "full" end
    return opts.article and "article" or "comments"
end

function HackerNews:storyPath(story, opts)
    return string.format("%s/hn_%s_%s.html", self:cacheDir(), tostring(story.id), kindOf(opts))
end

--- True if the file exists and is newer than max_age seconds.
local function isFresh(path, max_age)
    local mtime = lfs.attributes(path, "modification")
    return mtime ~= nil and os.time() - mtime < max_age
end

--- Delete old cached stories and their KOReader sidecar folders.
function HackerNews:cleanCache(dir)
    local now = os.time()
    for name in lfs.dir(dir) do
        if name ~= "." and name ~= ".." then
            local path = dir .. "/" .. name
            local attr = lfs.attributes(path)
            if attr and now - attr.modification > CACHE_MAX_AGE then
                if attr.mode == "directory" then
                    ffiutil.purgeDir(path)
                else
                    os.remove(path)
                end
            end
        end
    end
end

--- Write to a temporary file, then rename. A reader never sees half a file.
local function writeFile(path, content)
    local tmp = path .. ".part"
    local f, err = io.open(tmp, "wb")
    if not f then error(err, 0) end
    f:write(content)
    f:close()
    local ok, rename_err = os.rename(tmp, path)
    if not ok then
        -- Linux replaces the old file; some other systems need it removed first.
        os.remove(path)
        ok, rename_err = os.rename(tmp, path)
    end
    if not ok then
        os.remove(tmp)
        error(rename_err, 0)
    end
end

--- Download what is needed and write the HTML file. Returns its path.
-- This function does not use the UI, so the background process can run it too.
function HackerNews:buildStoryFile(story, opts, comment_limit)
    local article, article_error, tree
    if opts.article and story.url then
        local ok, body, ctype = pcall(HnApi.fetchArticle, HnApi, story.url)
        if ok then
            article, article_error = HnRender.readableFromPage(body, ctype)
        else
            article_error = T(_("Could not download the article: %1"), tostring(body))
        end
    end
    if opts.comments then
        tree = HnApi:getItemTree(story.id)
    end
    local html = HnRender.buildDocument(story, {
        article = article,
        article_error = article_error,
        include_article = opts.article,
        tree = tree,
        include_comments = opts.comments,
        comment_limit = comment_limit or self:commentLimit(),
    })
    local path = self:storyPath(story, opts)
    writeFile(path, html)
    return path
end

---------------------------------------------------------------------------
-- Background download
---------------------------------------------------------------------------

-- Lives in the HnApi module, so it is shared by all plugin instances.
local bg = HnApi.state
bg.prefetch = bg.prefetch or { pid = nil, again = nil }

local function prefetchRunning()
    local p = bg.prefetch
    if p.pid and ffiutil.isSubProcessDone(p.pid) then
        p.pid = nil
    end
    return p.pid ~= nil
end

--- Download the stories of a feed in a background process.
-- The child process writes the files to the cache. The UI does not wait.
function HackerNews:startPrefetch(key)
    if prefetchRunning() then
        bg.prefetch.again = key -- run once more when the current run ends
        return
    end
    local connected = false
    pcall(function() connected = NetworkMgr:isConnected() end)
    if not connected then return end

    local todo = {}
    for _i, story in ipairs(HnApi:getStories(key)) do
        if not isFresh(self:storyPath(story, FULL), PREFETCH_SKIP_AGE) then
            todo[#todo + 1] = story
        end
    end
    if #todo == 0 then return end

    local limit = self:commentLimit()
    self:cacheDir() -- make the folder in the parent
    local pid, err = ffiutil.runInSubProcess(function()
        for _i, story in ipairs(todo) do
            local ok, e = pcall(self.buildStoryFile, self, story, FULL, limit)
            if not ok then
                logger.warn("HackerNews prefetch:", story.id, e)
            end
        end
    end)
    if not pid then
        logger.warn("HackerNews: could not start background download:", err)
        return
    end
    logger.info("HackerNews: background download of", #todo, "stories, pid", pid)
    bg.prefetch.pid = pid
    bg.prefetch.again = nil

    local function poll()
        if prefetchRunning() then
            UIManager:scheduleIn(PREFETCH_POLL, poll)
        elseif bg.prefetch.again then
            local again = bg.prefetch.again
            bg.prefetch.again = nil
            self:startPrefetch(again)
        end
    end
    UIManager:scheduleIn(PREFETCH_POLL, poll)
end

---------------------------------------------------------------------------
-- UI helpers
---------------------------------------------------------------------------

--- Run fn while a message is on screen. Shows an error message on failure.
-- Returns ok, result.
function HackerNews:withLoading(text, fn)
    local info = InfoMessage:new{ text = text }
    UIManager:show(info)
    UIManager:forceRePaint()
    local ok, res = pcall(fn)
    UIManager:close(info)
    if not ok then
        logger.warn("HackerNews:", res)
        UIManager:show(InfoMessage:new{
            text = T(_("Could not load from Hacker News.\n\n%1"), tostring(res)),
        })
    end
    return ok, res
end

---------------------------------------------------------------------------
-- Story list
---------------------------------------------------------------------------

function HackerNews:onShowHackerNews()
    local key = self:currentFeedKey()
    if HnApi:hasFeed(key) then
        self:showList(key)
        self:startPrefetch(key)
    else
        self:loadFeed(key, false)
    end
    return true
end

function HackerNews:loadFeed(key, refresh)
    NetworkMgr:runWhenOnline(function()
        local ok = self:withLoading(_("Loading stories…"), function()
            return HnApi:loadFeed(key, refresh)
        end)
        if ok then
            G_reader_settings:saveSetting("hackernews_feed", key)
            self:showList(key, 1)
            self:startPrefetch(key)
        end
    end)
end

function HackerNews:loadMore(key)
    NetworkMgr:runWhenOnline(function()
        local first_new = #HnApi:getStories(key) + 1
        local ok = self:withLoading(_("Loading more stories…"), function()
            return HnApi:loadMore(key)
        end)
        if ok then
            self:showList(key, first_new)
            self:startPrefetch(key)
        end
    end)
end

function HackerNews:switchFeed(key)
    if HnApi:hasFeed(key) then
        G_reader_settings:saveSetting("hackernews_feed", key)
        self:showList(key, 1)
        self:startPrefetch(key)
    else
        self:loadFeed(key, false)
    end
end

function HackerNews:buildItems(key)
    local items = {}
    for i, story in ipairs(HnApi:getStories(key)) do
        items[#items + 1] = {
            text = string.format("%d. %s", i, story.title),
            mandatory = string.format("%d · %d", story.points or 0, story.comments or 0),
            story = story,
            callback = function() self:openStory(story, FULL) end,
        }
    end
    if HnApi:hasMore(key) then
        items[#items + 1] = {
            text = _("Load more stories…"),
            callback = function() self:loadMore(key) end,
        }
    end
    return items
end

function HackerNews:showList(key, itemnumber)
    local feed = HnApi:getFeed(key)
    local title = T(_("Hacker News · %1"), feed.name)
    local items = self:buildItems(key)
    if self.menu then
        self.menu:switchItemTable(title, items, itemnumber)
        return
    end
    self.menu = Menu:new{
        title = title,
        item_table = items,
        is_borderless = true,
        is_popout = false,
        covers_fullscreen = true,
        title_bar_fm_style = true,
        title_bar_left_icon = "appbar.menu",
        onLeftButtonTap = function() self:showFeedDialog() end,
        onMenuHold = function(_menu, item)
            if item.story then self:showStoryDialog(item.story) end
            return true
        end,
        multilines_show_more_text = true,
        close_callback = function() self:closeList() end,
    }
    UIManager:show(self.menu)
    if itemnumber and itemnumber > 1 then
        self.menu:switchItemTable(title, items, itemnumber)
    end
end

function HackerNews:closeList()
    if self.menu then
        UIManager:close(self.menu)
        self.menu = nil
    end
end

local function limitText(limit)
    return limit > 0 and tostring(limit) or _("all")
end

function HackerNews:showFeedDialog()
    local current = self:currentFeedKey()
    local dialog
    local buttons = {}
    for _i, feed in ipairs(HnApi.FEEDS) do
        local key = feed.key
        buttons[#buttons + 1] = {{
            text = key == current and T(_("%1 (current)"), feed.name) or feed.name,
            callback = function()
                UIManager:close(dialog)
                self:switchFeed(key)
            end,
        }}
    end
    buttons[#buttons + 1] = {{
        text = _("Refresh"),
        callback = function()
            UIManager:close(dialog)
            self:loadFeed(current, true)
        end,
    }}
    buttons[#buttons + 1] = {{
        text = T(_("Comment limit: %1"), limitText(self:commentLimit())),
        callback = function()
            UIManager:close(dialog)
            self:showLimitDialog()
        end,
    }}
    dialog = ButtonDialog:new{
        title = _("Hacker News"),
        buttons = buttons,
    }
    UIManager:show(dialog)
end

function HackerNews:showLimitDialog()
    local current = self:commentLimit()
    local dialog
    local row = {}
    for _i, limit in ipairs(COMMENT_LIMITS) do
        local text = limitText(limit)
        row[#row + 1] = {
            text = limit == current and ("[" .. text .. "]") or text,
            callback = function()
                UIManager:close(dialog)
                G_reader_settings:saveSetting("hackernews_comment_limit", limit)
            end,
        }
    end
    dialog = ButtonDialog:new{
        title = _("Maximum number of comments in a story.\nThe new limit applies to stories that you download from now on."),
        buttons = { row },
    }
    UIManager:show(dialog)
end

---------------------------------------------------------------------------
-- One story
---------------------------------------------------------------------------

function HackerNews:showStoryDialog(story)
    local dialog
    local function action(text, opts, extra)
        return {{
            text = text,
            callback = function()
                UIManager:close(dialog)
                self:openStory(story, opts, extra)
            end,
        }}
    end
    local buttons = {}
    buttons[#buttons + 1] = action(_("Open (article + comments)"), FULL)
    if story.url then
        buttons[#buttons + 1] = action(_("Article only"), { article = true })
    end
    buttons[#buttons + 1] = action(T(_("Comments only (%1)"), story.comments or 0), { comments = true })
    buttons[#buttons + 1] = action(_("Download again"), FULL, { reload = true })
    buttons[#buttons + 1] = action(_("Save for offline"), FULL, { save = true })
    dialog = ButtonDialog:new{
        title = story.title .. "\n" .. HnRender.storyMeta(story),
        buttons = buttons,
    }
    UIManager:show(dialog)
end

--- Open a story. Uses the cached file when it is new enough, else downloads it.
-- extra: { reload = true } to always download, { save = true } to save a copy.
function HackerNews:openStory(story, opts, extra)
    extra = extra or {}
    local path = self:storyPath(story, opts)
    if not extra.reload and isFresh(path, OPEN_MAX_AGE) then
        if extra.save then
            self:saveAndTell(path, story)
        else
            self:openFile(path)
        end
        return
    end
    NetworkMgr:runWhenOnline(function()
        local ok, new_path = self:withLoading(_("Downloading…"), function()
            local p = self:buildStoryFile(story, opts)
            pcall(self.cleanCache, self, self:cacheDir())
            return p
        end)
        if not ok then return end
        if extra.save then
            self:saveAndTell(new_path, story)
        else
            self:openFile(new_path)
        end
    end)
end

function HackerNews:saveAndTell(path, story)
    local ok, saved = pcall(self.saveCopy, self, path, story)
    UIManager:show(InfoMessage:new{
        text = ok and T(_("Saved to:\n%1"), saved)
            or T(_("Could not save the story.\n\n%1"), tostring(saved)),
    })
end

function HackerNews:saveCopy(path, story)
    local home = G_reader_settings:readSetting("home_dir") or Device.home_dir or DataStorage:getDataDir()
    local dir = home .. "/Hacker News"
    if not ensureDir(dir) then error("Cannot make folder " .. dir, 0) end
    local dest = dir .. "/" .. HnRender.safeFilename(story.title) .. ".html"
    local f = assert(io.open(path, "rb"))
    local content = f:read("*a")
    f:close()
    writeFile(dest, content)
    return dest
end

function HackerNews:openFile(path)
    self:closeList()
    if self.ui.document then
        -- In the reader: replace the current document. KOReader keeps the
        -- book's position, and "Open previous document" goes back to it.
        self.ui:switchDocument(path)
    else
        local ReaderUI = require("apps/reader/readerui")
        ReaderUI:showReader(path)
    end
end

--- Keep story files out of the reading History. ReaderUI adds the file to
-- the History just before it sends ReaderReady, so we remove it here.
function HackerNews:onReaderReady()
    local file = self.ui.document and self.ui.document.file
    if not isStoryFile(file) then return end
    local ok, err = pcall(function()
        local ReadHistory = require("readhistory")
        ReadHistory:removeItemByPath(ffiutil.realpath(file) or file)
    end)
    if not ok then logger.warn("HackerNews: could not remove story from history:", err) end
end

return HackerNews
