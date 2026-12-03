# HN4KOR: Hacker News for KOReader

A KOReader plugin to read Hacker News on an e-ink device (made for a jailbroken
Kindle Paperwhite). It needs no server and no account.

- The story list is a native KOReader list: Top, New, Best, Ask HN, Show HN.
- A tap opens the article with the comments below it, in the normal KOReader
  reader. Pages, fonts, margins and highlights work as they do for books.
- A background process downloads the stories of the list, so most stories
  open at once.
- Story files do not show in your History, so History keeps only your books.
- The plugin removes menus, ads, scripts and images from articles.
- A comment limit (default 300) keeps long threads fast to open.
- "Save for offline" copies a story to the `Hacker News` folder in your library.

## Install

1. Copy the `hackernews.koplugin` folder to `koreader/plugins/` on the device.
   Use USB, or use `deploy.ps1` (see below).
2. Restart KOReader.
3. Open the top menu, select the Tools tab, then select **Hacker News** (the
   first item).

Optional: add a gesture. Go to Settings > Taps and gestures > Gesture manager,
select a gesture, then select General > **Hacker News**.

## Use

| Where | Action |
|---|---|
| Story list | Tap a story to open the article with the comments below it. |
| Story list | Hold a story for more: article only, comments only, download again, save for offline. |
| Story list | Tap the menu icon (top left) to change the feed, refresh, or set the comment limit. |
| Story list | Tap **Load more stories…** at the end of the list for the next 30. |
| Reader | Use "Open previous document" to go back to your book. |

Every number in the list is "points · comments".

## How it works

```
Firebase API (topstories.json)  ->  story IDs, in HN order
Algolia API  (search, tags=story_ID,...) ->  details for 30 stories in 1 request
Algolia API  (items/ID)          ->  full comment tree in 1 request
Firebase API (item/ID.json)      ->  rank order of the top-level comments
```

Files:

| File | Purpose |
|---|---|
| `hackernews.koplugin/_meta.lua` | Plugin name and description. |
| `hackernews.koplugin/main.lua` | KOReader UI: menu entry, story list, dialogs, opening files. |
| `hackernews.koplugin/hn_api.lua` | Network and data. No UI. |
| `hackernews.koplugin/hn_render.lua` | HTML for articles and comments. Pure Lua. |

Cache: `koreader/cache/hackernews/`. The plugin deletes files that are older
than 7 days. The cache folder is not in your library.

Background download: when the list shows, a child process (KOReader's
`runInSubProcess`) downloads each story that has no file newer than 30 minutes.
A tap opens the cached file if it is newer than 6 hours, else it downloads the
story first.

## Development

### Deploy to the Kindle over SSH

1. On the Kindle, in KOReader: Tools > More tools > SSH server > Start SSH server.
   Turn on "Login without password" (then press Enter at the password prompt),
   or add your public key to `koreader/settings/SSH/authorized_keys`.
2. On the PC:

```powershell
./deploy.ps1 -KindleHost 192.168.1.50
```

3. Restart KOReader.

Debug output goes to `koreader/crash.log`. For more detail, turn on
verbose debug logs in Tools > More tools > Developer options.

### Tests

The tests run the plugin code in LuaJIT 2.1 (the Lua engine of KOReader)
through the Python package `lupa`. KOReader modules are replaced by small fakes.

```powershell
pip install lupa
python tests/run_tests.py          # offline tests
python tests/run_tests.py --live   # also call the real Hacker News APIs
```

## Known limits

- Some sites block automatic downloads (for example with HTTP 403). The
  file then shows a note and the link.
- Article images are not downloaded, to keep files small and fast on e-ink.
- Article extraction is a simple heuristic, not a full Readability port.
- Only the top-level comments are in Hacker News rank order. Replies are in
  time order.
- With a comment limit, one top-level thread can use at most 1/5 of the limit,
  so long threads do not push out the others.
- A custom Tools menu order (in `settings/filemanager_menu_order.lua`)
  replaces ours; the item then shows at the end of the Tools tab.
