--[[--
Hacker News reader for KOReader.

Adds "Hacker News" to the Tools menu (and a gesture action). Shows the story
list as a native KOReader list. Articles and comments open as HTML files in the
normal reader, so pages, fonts and highlights work as for books.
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

local CACHE_MAX_AGE = 7 * 24 * 3600 -- seconds

local HackerNews = WidgetContainer:extend{
    name = "hackernews",
    is_doc_only = false,
}

function HackerNews:init()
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
        sorting_hint = "tools",
        callback = function() self:onShowHackerNews() end,
    }
end

---------------------------------------------------------------------------
-- Helpers
---------------------------------------------------------------------------

function HackerNews:currentFeedKey()
    return G_reader_settings:readSetting("hackernews_feed") or "top"
end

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
    return dir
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

local function writeFile(path, content)
    local f, err = io.open(path, "wb")
    if not f then error(err, 0) end
    f:write(content)
    f:close()
end

---------------------------------------------------------------------------
-- Story list
---------------------------------------------------------------------------

function HackerNews:onShowHackerNews()
    local key = self:currentFeedKey()
    if HnApi:hasFeed(key) then
        self:showList(key)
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
        end
    end)
end

function HackerNews:loadMore(key)
    NetworkMgr:runWhenOnline(function()
        local first_new = #HnApi:getStories(key) + 1
        local ok = self:withLoading(_("Loading more stories…"), function()
            return HnApi:loadMore(key)
        end)
        if ok then self:showList(key, first_new) end
    end)
end

function HackerNews:switchFeed(key)
    if HnApi:hasFeed(key) then
        G_reader_settings:saveSetting("hackernews_feed", key)
        self:showList(key, 1)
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
            callback = function() self:showStoryDialog(story) end,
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
    dialog = ButtonDialog:new{
        title = _("Hacker News"),
        buttons = buttons,
    }
    UIManager:show(dialog)
end

---------------------------------------------------------------------------
-- One story
---------------------------------------------------------------------------

function HackerNews:showStoryDialog(story)
    local dialog
    local function action(text, opts)
        return {{
            text = text,
            callback = function()
                UIManager:close(dialog)
                self:openStory(story, opts)
            end,
        }}
    end
    local buttons = {}
    if story.url then
        buttons[#buttons + 1] = action(_("Read article"), { article = true })
    end
    buttons[#buttons + 1] = action(T(_("Read comments (%1)"), story.comments or 0), { comments = true })
    if story.url then
        buttons[#buttons + 1] = action(_("Article + comments"), { article = true, comments = true })
    end
    buttons[#buttons + 1] = action(_("Save for offline"),
        { article = story.url ~= nil, comments = true, save = true })
    dialog = ButtonDialog:new{
        title = story.title .. "\n" .. HnRender.storyMeta(story),
        buttons = buttons,
    }
    UIManager:show(dialog)
end

--- Download what is needed and write the HTML file. Returns its path.
function HackerNews:buildStoryFile(story, opts)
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
    })
    local kind = (opts.article and opts.comments) and "full" or (opts.article and "article" or "comments")
    local dir = self:cacheDir()
    pcall(self.cleanCache, self, dir)
    local path = string.format("%s/hn_%s_%s.html", dir, tostring(story.id), kind)
    writeFile(path, html)
    return path
end

function HackerNews:openStory(story, opts)
    NetworkMgr:runWhenOnline(function()
        local ok, path = self:withLoading(_("Downloading…"), function()
            return self:buildStoryFile(story, opts)
        end)
        if not ok then return end
        if opts.save then
            local saved_ok, saved = pcall(self.saveCopy, self, path, story)
            UIManager:show(InfoMessage:new{
                text = saved_ok and T(_("Saved to:\n%1"), saved)
                    or T(_("Could not save the story.\n\n%1"), tostring(saved)),
            })
            return
        end
        self:openFile(path)
    end)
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

return HackerNews
