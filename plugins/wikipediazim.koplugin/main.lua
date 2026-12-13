--[[
ZIM Reader — main entry.

Auto-discovers ZIMs (and split-set parts) in the configured folder
(default /mnt/us/wikipedia/) and exposes a "ZIM Reader" submenu under Tools:
  * Search articles      (prefix search across all ZIMs in the folder)
  * Open main page       (of the active ZIM)
  * Loaded ZIMs…         (status — what was discovered + open state)
  * Reading settings…    (font, margins, spacing, theme, images, …)
  * Set Wikipedia folder…  (rarely needed)

Each logical ZIM is opened lazily on first search/article and kept open
for the rest of the session (one set of file handles per ZIM, regardless
of how many .zim?? part files it consists of on disk).
]]

local ConfirmBox = require("ui/widget/confirmbox")
local InfoMessage = require("ui/widget/infomessage")
local InputDialog = require("ui/widget/inputdialog")
local PathChooser = require("ui/widget/pathchooser")
local UIManager = require("ui/uimanager")
local WidgetContainer = require("ui/widget/container/widgetcontainer")
local Device = require("device")
local lfs = require("libs/libkoreader-lfs")
local logger = require("logger")
local util = require("util")
local _ = require("gettext")
local T = require("ffi/util").template

local Library = require("library")
local Viewer = require("viewer")
local HtmlClean = require("htmlclean")
local ReadingSettings = require("readingsettings")
local Dropdown = require("dropdown")
local UrlPath = require("urlpath")

local SETTING_FOLDER      = "wikipediazim_folder"
local SETTING_FONT        = "wikipediazim_font_size"
local SETTING_FACE        = "wikipediazim_font_face"
local SETTING_FONT_FILE   = "wikipediazim_font_file"
local SETTING_SPACING     = "wikipediazim_line_spacing"
local SETTING_MARGIN      = "wikipediazim_margin_em"
local SETTING_PARA        = "wikipediazim_paragraph_spacing"
local SETTING_ALIGN       = "wikipediazim_alignment"
local SETTING_HYPHEN      = "wikipediazim_hyphenation"
local SETTING_IMAGES      = "wikipediazim_show_images"
local SETTING_RENDER_STYLE = "wikipediazim_render_style"
local SETTING_SIDEWAYS    = "wikipediazim_sideways"
local SETTING_BOOKMARKS   = "wikipediazim_bookmarks"
local LEGACY_PATH_SETTING = "wikipediazim_path"   -- old single-file setting

local DEFAULT_FOLDER = "/mnt/us/wikipedia"
local DEFAULT_FONT_SIZE = 26
local DEFAULT_LINE_SPACING = 1.2
local DEFAULT_MARGIN = 0
local DEFAULT_PARA = 0.45
local DEFAULT_RENDER_STYLE = "simple"

local IMAGE_ROOT = "/tmp/wikipediazim_images"
local MAX_IMAGE_BYTES = 4 * 1024 * 1024
local MAX_IMAGE_TOTAL = 24 * 1024 * 1024

-- Seed font size from KOReader's global reading setting on first launch.
local function _defaultFontSize()
    local kr = G_reader_settings:readSetting("copt_font_size")
    if type(kr) == "number" and kr > 0 then return kr end
    return DEFAULT_FONT_SIZE
end

local function _defaultFontFace()
    return G_reader_settings:readSetting("copt_fontface")  -- may be nil
end

local WikipediaZim = WidgetContainer:extend{
    name = "wikipediazim",
    is_doc_only = false,
}

-- ---------- init ----------

function WikipediaZim:init()
    self.library     = Library.new()
    self.history     = {}
    self.forward_history = {}
    self.last_search = nil
    self.current_html  = nil
    self.current_entry = nil
    self.current_title = nil
    self.current_viewer = nil
    self.current_resource_dir = nil
    self.current_page_css = nil
    self.active_base = nil
    self.image_counter = 0

    logger.info("wikipediazim: plugin loaded (Kiwix-style toolbar)")

    self.font_size    = G_reader_settings:readSetting(SETTING_FONT)    or _defaultFontSize()
    self.font_face    = G_reader_settings:readSetting(SETTING_FACE)    or _defaultFontFace()
    self.font_file    = G_reader_settings:readSetting(SETTING_FONT_FILE) or nil
    self.line_spacing = G_reader_settings:readSetting(SETTING_SPACING) or DEFAULT_LINE_SPACING
    self.margin_em    = G_reader_settings:readSetting(SETTING_MARGIN)  or DEFAULT_MARGIN
    self.paragraph_spacing = G_reader_settings:readSetting(SETTING_PARA) or DEFAULT_PARA
    self.alignment    = G_reader_settings:readSetting(SETTING_ALIGN)   or "left"
    self.hyphenation  = G_reader_settings:isTrue(SETTING_HYPHEN)
    self.show_images  = G_reader_settings:isTrue(SETTING_IMAGES)
    -- Only two values; anything else (including a missing setting) is Simple.
    self.render_style = G_reader_settings:readSetting(SETTING_RENDER_STYLE) == "full"
        and "full" or DEFAULT_RENDER_STYLE
    self.sideways     = G_reader_settings:isTrue(SETTING_SIDEWAYS)

    -- Image cache lives on tmpfs: purge stale extractions from a previous run.
    os.execute("rm -rf " .. IMAGE_ROOT)

    -- One-shot migration from the old single-file setting:
    --   <folder>/<file>.zim  -->  folder = <folder>
    if not G_reader_settings:readSetting(SETTING_FOLDER) then
        local legacy = G_reader_settings:readSetting(LEGACY_PATH_SETTING)
        if legacy and legacy ~= "" then
            local dir = legacy:match("^(.+)[/\\][^/\\]+$")
            if dir then
                G_reader_settings:saveSetting(SETTING_FOLDER, dir)
                logger.info("wikipediazim: migrated folder from legacy path -> " .. dir)
            end
        end
    end

    self.ui.menu:registerToMainMenu(self)

    -- Expose "open main page" to KOReader's action system, so gestures,
    -- hotkeys, profiles and other UI plugins can launch it (they either use
    -- the registered Dispatcher action or send the event directly).
    local ok, Dispatcher = pcall(require, "dispatcher")
    if ok and Dispatcher then
        Dispatcher:registerAction("zim_reader_open_main_page", {
            category = "none",
            event = "OpenZimReaderMainPage",
            title = _("ZIM Reader: open main page"),
            general = true,
        })
    end
end

function WikipediaZim:_folder()
    return G_reader_settings:readSetting(SETTING_FOLDER) or DEFAULT_FOLDER
end

-- Lazy: only scans the folder the first time the user actually does anything.
-- Returns true if at least one logical ZIM was found.
function WikipediaZim:_ensureScanned()
    if self._scanned then return #self.library.zims > 0 end
    self._scanned = true
    self.library:scan(self:_folder())
    return #self.library.zims > 0
end

function WikipediaZim:_rescan()
    if self.current_viewer then
        UIManager:close(self.current_viewer)
        self.current_viewer = nil
    end
    self.library:closeAll()
    self.library = Library.new()
    self._scanned = false
    self.history = {}
    self.forward_history = {}
    self.current_entry = nil
    self.current_html = nil
    self.current_resource_dir = nil
    self.active_base = nil
    os.execute("rm -rf " .. IMAGE_ROOT)
    return self:_ensureScanned()
end

function WikipediaZim:onCloseDocument() self:_releaseAll(true) end
function WikipediaZim:onSuspend()       self:_releaseAll(false) end

function WikipediaZim:_releaseAll(full)
    -- On suspend, only drop file handles: the rendered viewer and the
    -- history must survive a sleep/wake cycle. On document close, tear
    -- everything down.
    self.library:closeAll()
    if full then
        if self.current_viewer then
            UIManager:close(self.current_viewer)
            self.current_viewer = nil
        end
        self.history = {}
        self.forward_history = {}
        self.current_entry = nil
        self.current_html  = nil
        self.current_resource_dir = nil
        os.execute("rm -rf " .. IMAGE_ROOT)
    end
end

-- ---------- settings ----------

function WikipediaZim:_fontFamily()
    if self.font_file then
        local ok, FontList = pcall(require, "fontlist")
        if ok and FontList.fontinfo and FontList.fontinfo[self.font_file] then
            local info = FontList.fontinfo[self.font_file][1]
            if info and info.name then return info.name end
        end
    end
    return self.font_face
end

-- Absolute path of the selected font file, for CSS @font-face.
-- MuPDF's HTML engine only maps a couple of built-in family names; loading
-- the actual file is what makes the font picker actually change glyphs.
function WikipediaZim:_fontFilePath()
    local function absolute(path)
        if not path or path == "" then return nil end
        if path:sub(1, 1) ~= "/" then
            path = lfs.currentdir() .. "/" .. path:gsub("^%./", "")
        end
        if lfs.attributes(path, "mode") == "file" then return path end
        return nil
    end

    local direct = absolute(self.font_file)
    if direct then return direct end

    -- Fall back to a file matching the family name (e.g. seeded from KOReader).
    if self.font_face then
        local ok, FontList = pcall(require, "fontlist")
        if ok and FontList.fontinfo then
            local fallback
            for file, coll in pairs(FontList.fontinfo) do
                local info = coll[1]
                if info and info.name == self.font_face then
                    if not info.bold and not info.italic then return absolute(file) end
                    fallback = fallback or file
                end
            end
            if fallback then return absolute(fallback) end
        end
    end
    return nil
end

function WikipediaZim:_settingsTable()
    return {
        font_file = self.font_file,
        font_file_path = self:_fontFilePath(),
        font_face = self:_fontFamily(),
        font_size = self.font_size,
        margin_em = self.margin_em,
        line_spacing = self.line_spacing,
        paragraph_spacing = self.paragraph_spacing,
        alignment = self.alignment,
        hyphenation = self.hyphenation,
        show_images = self.show_images,
        render_style = self.render_style,
        sideways = self.sideways,
        dark = G_reader_settings:isTrue("night_mode"),
    }
end

function WikipediaZim:_saveSettings()
    G_reader_settings:saveSetting(SETTING_FONT,      self.font_size)
    G_reader_settings:saveSetting(SETTING_FACE,      self.font_face)
    G_reader_settings:saveSetting(SETTING_FONT_FILE, self.font_file)
    G_reader_settings:saveSetting(SETTING_SPACING,   self.line_spacing)
    G_reader_settings:saveSetting(SETTING_MARGIN,    self.margin_em)
    G_reader_settings:saveSetting(SETTING_PARA,      self.paragraph_spacing)
    G_reader_settings:saveSetting(SETTING_ALIGN,     self.alignment)
    G_reader_settings:saveSetting(SETTING_HYPHEN,    self.hyphenation)
    G_reader_settings:saveSetting(SETTING_IMAGES,    self.show_images)
    G_reader_settings:saveSetting(SETTING_RENDER_STYLE, self.render_style)
    G_reader_settings:saveSetting(SETTING_SIDEWAYS,  self.sideways)
    -- saveSetting() only updates the in-memory table; flush() writes it to
    -- settings.reader.lua so the values survive a restart.
    G_reader_settings:flush()
end

function WikipediaZim:_setNightMode(on)
    local current = G_reader_settings:isTrue("night_mode")
    if current == on then return end
    Device.screen:toggleNightMode()
    UIManager:ToggleNightMode(on)
    G_reader_settings:saveSetting("night_mode", on)
    G_reader_settings:flush()
    UIManager:setDirty("all", "full")
end

function WikipediaZim:_resetSettings()
    self.font_size = _defaultFontSize()
    self.font_face = _defaultFontFace()
    self.font_file = nil
    self.line_spacing = DEFAULT_LINE_SPACING
    self.margin_em = DEFAULT_MARGIN
    self.paragraph_spacing = DEFAULT_PARA
    self.alignment = "left"
    self.hyphenation = false
    self.show_images = false
    self.render_style = DEFAULT_RENDER_STYLE
    self.sideways = false
    self:_saveSettings()
    self:_setNightMode(false)
    if self.current_viewer then
        -- The HTML was cleaned with the old style/image settings; read it
        -- again so the reset is reflected in the article, not just the CSS.
        self:_refreshCurrent()
    end
    return self:_settingsTable()
end

function WikipediaZim:_applySetting(key, value)
    if key == "font" then
        self.font_file = value and value.file or nil
        self.font_face = value and value.face or _defaultFontFace()
    elseif key == "font_size" then
        self.font_size = value
    elseif key == "margin_em" then
        self.margin_em = value
    elseif key == "line_spacing" then
        self.line_spacing = value
    elseif key == "paragraph_spacing" then
        self.paragraph_spacing = value
    elseif key == "alignment" then
        self.alignment = value
    elseif key == "hyphenation" then
        self.hyphenation = value
    elseif key == "show_images" then
        self.show_images = value
    elseif key == "render_style" then
        self.render_style = value == "full" and "full" or DEFAULT_RENDER_STYLE
    elseif key == "sideways" then
        self.sideways = value
    elseif key == "dark" then
        self:_setNightMode(value)
        return
    end

    self:_saveSettings()
    if key == "show_images" or key == "render_style" then
        -- Both change the cleaned HTML, so the article has to be re-read.
        self:_refreshCurrent()
    elseif self.current_viewer then
        self.current_viewer:updateSettings(self:_settingsTable())
    end
end

function WikipediaZim:openReadingSettings(anchor)
    ReadingSettings.show{
        settings = self:_settingsTable(),
        anchor = anchor,
        on_change = function(key, value) self:_applySetting(key, value) end,
        on_reset = function() return self:_resetSettings() end,
        on_close = function() self:_saveSettings() end,
    }
end

-- ---------- bookmarks ----------

function WikipediaZim:_bookmarks()
    local list = G_reader_settings:readSetting(SETTING_BOOKMARKS)
    return type(list) == "table" and list or {}
end

function WikipediaZim:_saveBookmarks(list)
    G_reader_settings:saveSetting(SETTING_BOOKMARKS, list)
    G_reader_settings:flush()
end

function WikipediaZim:_isBookmarked()
    local e = self.current_entry
    if not e then return false end
    for _i, b in ipairs(self:_bookmarks()) do
        if b.base == e._base and b.url == e.url then return true end
    end
    return false
end

function WikipediaZim:_toggleBookmark()
    local e = self.current_entry
    if not e then return end
    local list = self:_bookmarks()
    local found
    for i, b in ipairs(list) do
        if b.base == e._base and b.url == e.url then found = i; break end
    end
    if found then
        table.remove(list, found)
    else
        list[#list + 1] = {
            base = e._base,
            url = e.url,
            title = self.current_title or e.url,
        }
    end
    self:_saveBookmarks(list)
    if self.current_viewer then self.current_viewer:setBookmarked(not found) end
    UIManager:show(InfoMessage:new{
        text = found and _("Bookmark removed") or _("Bookmarked"),
        timeout = 1.5,
    })
end

function WikipediaZim:_openBookmark(b)
    local z = self.library:open(b.base)
    if not z then
        UIManager:show(InfoMessage:new{ text = _("This ZIM is no longer available.") })
        return
    end
    local idx, exact = z:findUrlIndex("C", b.url)
    if not exact then
        UIManager:show(InfoMessage:new{
            text = T(_("Bookmark target not found:\n%1"), b.url),
        })
        return
    end
    local entry = z:getEntryByIndex(idx)
    if not entry then return end
    entry._base = b.base
    self:openEntry(entry, true)
end

function WikipediaZim:openBookmarks(anchor)
    local list = self:_bookmarks()
    if #list == 0 then
        UIManager:show(InfoMessage:new{ text = _("No bookmarks yet.\nTap the star to add one.") })
        return
    end
    local multi = self.library:isMultiZim()
    local items = {}
    for _i, b in ipairs(list) do
        local label = b.title or b.url
        if multi then
            local short = (b.base or ""):match("^([^_%.]+)") or b.base or ""
            label = "[" .. short:sub(1, 10) .. "] " .. label
        end
        items[#items + 1] = {
            kind = "row",
            text = label,
            on_select = function() self:_openBookmark(b) end,
        }
    end
    items[#items + 1] = { kind = "separator" }
    items[#items + 1] = {
        kind = "row",
        text = _("Clear all bookmarks"),
        on_select = function()
            UIManager:show(ConfirmBox:new{
                text = _("Remove all bookmarks?"),
                ok_text = _("Remove"),
                ok_callback = function()
                    self:_saveBookmarks({})
                    if self.current_viewer then self.current_viewer:setBookmarked(false) end
                end,
            })
        end,
    }
    Dropdown.show{
        title = _("Bookmarks"),
        anchor = anchor,
        width = math.floor(Device.screen:getWidth() * 0.66),
        max_height = math.floor(Device.screen:getHeight() * 0.75),
        scrollable = true,
        items = items,
    }
end

-- ---------- HTML / images ----------

function WikipediaZim:_imageExtractor(entry)
    local z = self.library:open(entry._base)
    if not z then return nil end
    lfs.mkdir(IMAGE_ROOT)
    self.image_counter = (self.image_counter or 0) + 1
    local dir = string.format("%s/%d_%d", IMAGE_ROOT, os.time(), self.image_counter)
    if not lfs.mkdir(dir) then return nil end
    lfs.mkdir(dir .. "/img")

    local n, total = 0, 0
    local function src(path)
        local target = UrlPath.resolve(entry.url, path)
        if not target then return nil end
        local content, mime = z:readContentByUrl(target)
        if not content or not mime or not mime:match("^image/") then return nil end
        if #content > MAX_IMAGE_BYTES or total + #content > MAX_IMAGE_TOTAL then
            return nil
        end
        n = n + 1
        local ext = mime:match("^image/([%w.+-]+)") or "bin"
        ext = ext:gsub("%+.*$", "")
        local name = string.format("img/%04d.%s", n, ext)
        local f = io.open(dir .. "/" .. name, "wb")
        if not f then return nil end
        f:write(content)
        f:close()
        total = total + #content
        return name
    end
    return dir, src
end

function WikipediaZim:_cleanHtml(html, entry)
    local full = self.render_style == "full"
    local opts = { keep_images = self.show_images, full = full }
    -- Full style needs the page's stylesheets, which live inside the ZIM.
    if full and html and entry and entry._base then
        local z = self.library:open(entry._base)
        if z then
            opts.load_css = function(href)
                local path = UrlPath.resolve(entry.url, href)
                if not path then return nil end
                return z:readContentByUrl(path)
            end
        end
    end
    local resource_dir
    if self.show_images and html and html:lower():find("<img", 1, true) then
        local dir, image_src = self:_imageExtractor(entry)
        if dir then
            resource_dir = dir
            opts.image_src = image_src
        end
    end
    local cleaned, page_css = HtmlClean.clean(html, opts)
    return cleaned, resource_dir, page_css
end

function WikipediaZim:_refreshCurrent()
    local e = self.current_entry
    if not e then return end
    local z = self.library:open(e._base)
    if not z then return end
    local ok, html, mime = pcall(function() return z:readArticle(e) end)
    if not ok or not html or not mime or not mime:match("^text/html") then return end
    local cleaned, resource_dir, page_css = self:_cleanHtml(html, e)
    self.current_html = cleaned
    self.current_resource_dir = resource_dir
    self.current_page_css = page_css
    if self.current_viewer then
        local opts = self:_settingsTable()
        opts.page_css = page_css
        self.current_viewer:setHtml(cleaned, opts, resource_dir)
    else
        self:_showViewer()
    end
end

-- ---------- menu ----------

function WikipediaZim:addToMainMenu(menu_items)
    menu_items.wikipediazim = {
        text = _("ZIM Reader"),
        sorting_hint = "tools",
        sub_item_table_func = function() return self:_buildSubMenu() end,
    }
end

function WikipediaZim:_buildSubMenu()
    self:_ensureScanned()
    local items = {
        {
            text = _("Search articles"),
            enabled_func = function() return #self.library.zims > 0 end,
            callback = function() self:_searchFromMenu() end,
        },
        {
            text = _("Open main page"),
            enabled_func = function() return #self.library.zims > 0 end,
            callback = function() self:openMainPage() end,
        },
        {
            text = _("Reading settings…"),
            keep_menu_open = true,
            callback = function() self:openReadingSettings() end,
        },
        {
            text = _("Bookmarks…"),
            keep_menu_open = true,
            callback = function() self:openBookmarks() end,
        },
        {
            text_func = function()
                local n = #self.library.zims
                if n == 0 then
                    return _("No ZIM files found in folder")
                end
                local opened = self.library:openedCount()
                return string.format(_("Loaded ZIMs: %d (%d open)"), n, opened)
            end,
            keep_menu_open = true,
            callback = function() self:showLoadedZims() end,
        },
        {
            text = _("Set Wikipedia folder…"),
            keep_menu_open = true,
            callback = function() self:chooseFolder() end,
        },
        {
            text_func = function() return _("Folder: ") .. self:_folder() end,
            enabled_func = function() return false end,
        },
    }
    return items
end

function WikipediaZim:showLoadedZims(anchor)
    self:_ensureScanned()
    if #self.library.zims == 0 then
        UIManager:show(InfoMessage:new{
            text = string.format(_("No .zim or .zim?? files in:\n%s\n\nDrop your ZIM (or its split parts) into that folder, then re-open this menu."),
                self:_folder()),
        })
        return
    end
    local items = {}
    for _, e in ipairs(self.library.zims) do
        local state = e.zim and "● open" or "○ closed"
        local layout
        if e.single then
            layout = "single file"
        else
            layout = string.format("%d parts", #e.paths)
        end
        local active = (e.base == self.active_base) and "  ★" or ""
        local meta = ""
        if e.zim then
            meta = string.format(" — %d articles", e.zim.article_count)
        end
        items[#items + 1] = {
            kind = "row",
            text = string.format("%s %s%s (%s)%s",
                state, e.base, active, layout, meta),
            select_enabled = false,
        }
    end
    Dropdown.show{
        title = _("Loaded ZIMs"),
        anchor = anchor,
        width = math.floor(Device.screen:getWidth() * 0.72),
        max_height = math.floor(Device.screen:getHeight() * 0.7),
        scrollable = true,
        items = items,
    }
end

function WikipediaZim:chooseFolder()
    local picker
    picker = PathChooser:new{
        title = _("Folder containing your ZIM file(s)"),
        select_directory = true,
        select_file = false,
        path = self:_folder(),
        onConfirm = function(folder)
            G_reader_settings:saveSetting(SETTING_FOLDER, folder)
            G_reader_settings:flush()
            self:_rescan()
            UIManager:show(InfoMessage:new{
                text = string.format(_("Folder set: %s\nFound %d ZIM(s)."),
                    folder, #self.library.zims),
                timeout = 2,
            })
        end,
    }
    UIManager:show(picker)
end

-- ---------- search ----------

local function query_to_url(q)
    q = q:gsub("^%s+", ""):gsub("%s+$", "")
    q = q:gsub(" ", "_")
    if #q > 0 then q = q:sub(1, 1):upper() .. q:sub(2) end
    return q
end

function WikipediaZim:_searchFromMenu(anchor)
    if self.current_viewer then
        self.current_viewer:openInlineSearch()
        return
    end
    self:openSearchDialog(anchor)
end

function WikipediaZim:openSearchDialog(anchor)
    self._search_anchor = anchor
    if not self:_ensureScanned() then
        UIManager:show(InfoMessage:new{
            text = string.format(_("No ZIM files in:\n%s"), self:_folder()),
        })
        return
    end
    local dialog
    dialog = InputDialog:new{
        title = _("Search articles"),
        input = self.last_search or "",
        input_hint = _("Article title prefix"),
        buttons = {{
            { text = _("Cancel"), id = "close",
              callback = function() UIManager:close(dialog) end },
            { text = _("Search"), is_enter_default = true,
              callback = function()
                  local q = dialog:getInputText()
                  UIManager:close(dialog)
                  self.last_search = q
                  self:runSearch(q)
              end },
        }},
    }
    UIManager:show(dialog)
    dialog:onShowKeyboard()
end

function WikipediaZim:runSearch(query, anchor)
    if not self:_ensureScanned() then return end
    local url = query_to_url(query)
    if url == "" then return end
    local results = self.library:prefixSearch("C", url, 60)
    if #results == 0 then
        UIManager:show(InfoMessage:new{ text = _("No matches for: ") .. query })
        return
    end
    self:showResultsMenu(results, query, anchor or self._search_anchor)
end

function WikipediaZim:showResultsMenu(results, query, anchor)
    local multi = self.library:isMultiZim()
    local items = {}
    for _i, entry in ipairs(results) do
        local title = entry.title ~= "" and entry.title or entry.url
        if entry.kind == "redirect" then title = title .. " ⇒" end
        if multi then
            local short = (entry._base or ""):match("^([^_%.]+)") or entry._base or ""
            title = "[" .. short:sub(1, 10) .. "] " .. title
        end
        items[#items + 1] = {
            kind = "row",
            text = title,
            on_select = function() self:openEntry(entry, true) end,
        }
    end
    Dropdown.show{
        title = string.format(_("Results for “%s” (%d)"), query, #results),
        anchor = anchor,
        width = math.floor(Device.screen:getWidth() * 0.7),
        max_height = math.floor(Device.screen:getHeight() * 0.75),
        scrollable = true,
        items = items,
    }
end

-- ---------- article opening + navigation ----------

function WikipediaZim:openMainPage()
    if not self:_ensureScanned() then return end
    local base = self.active_base
    if not base or not self.library.by_base[base] then
        local first = self.library.zims[1]
        base = first and first.base
    end
    if not base then return end
    local z, err = self.library:open(base)
    if not z then
        UIManager:show(InfoMessage:new{ text = tostring(err) })
        return
    end
    local entry = z:getMainPageEntry()
    if not entry then
        UIManager:show(InfoMessage:new{ text = _("This ZIM has no main page.") })
        return
    end
    entry._base = base
    self.active_base = base
    self:openEntry(entry, self.current_entry ~= nil)
end

-- Handles the Dispatcher action above and a direct
-- Event:new("OpenZimReaderMainPage") from other plugins.
function WikipediaZim:onOpenZimReaderMainPage()
    self:openMainPage()
    return true
end

function WikipediaZim:openEntry(entry, push_history)
    local base = entry._base
    if not base then
        base = self.active_base or (self.library.zims[1] and self.library.zims[1].base)
    end
    local z, err = self.library:open(base)
    if not z then
        UIManager:show(InfoMessage:new{ text = tostring(err) })
        return
    end
    local resolved = z:resolveRedirect(entry)
    if not resolved or resolved.kind ~= "article" then
        UIManager:show(InfoMessage:new{ text = _("Article not found.") })
        return
    end
    local ok, html_or_err, mime = pcall(function() return z:readArticle(resolved) end)
    if not ok then
        UIManager:show(InfoMessage:new{ text = tostring(html_or_err) })
        return
    end
    local html = html_or_err
    if not html or not mime or not mime:match("^text/html") then
        UIManager:show(InfoMessage:new{ text = _("Article is not HTML.") })
        return
    end
    resolved._base = base
    self.active_base = base

    if push_history and self.current_entry then
        self.history[#self.history + 1] = self.current_entry
        self.forward_history = {}
    end

    local cleaned, resource_dir, page_css = self:_cleanHtml(html, resolved)
    self.current_entry = resolved
    self.current_title = resolved.title ~= "" and resolved.title or resolved.url
    self.current_html  = cleaned
    self.current_resource_dir = resource_dir
    self.current_page_css = page_css
    self:_showViewer()
end

function WikipediaZim:_showViewer()
    if not self.current_html then return end
    if self.current_viewer then
        UIManager:close(self.current_viewer)
        self.current_viewer = nil
    end
    local opts = self:_settingsTable()
    opts.title        = self.current_title or ""
    opts.html         = self.current_html
    opts.page_css     = self.current_page_css
    opts.html_resource_directory = self.current_resource_dir
    opts.can_go_back  = #self.history > 0
    opts.can_go_forward = #self.forward_history > 0
    opts.is_bookmarked = self:_isBookmarked()
    opts.last_query   = self.last_search
    opts.on_link      = function(href) self:_followLink(href) end
    opts.on_back      = function() self:_goBack() end
    opts.on_forward   = function() self:_goForward() end
    opts.on_random    = function() self:openRandom() end
    opts.on_toc       = function(anchor) self:openToc(anchor) end
    opts.on_home      = function() self:openMainPage() end
    opts.on_search    = function() self:_searchFromMenu(nil) end
    opts.on_search_submit = function(q, anchor)
        self.last_search = q
        self:runSearch(q, anchor)
    end
    opts.on_bookmark  = function() self:_toggleBookmark() end
    opts.on_settings  = function(anchor) self:openReadingSettings(anchor) end
    opts.on_bookmarks = function(anchor) self:openBookmarks(anchor) end
    opts.on_folder    = function(anchor) self:openFolderMenu(anchor) end
    opts.on_menu      = function(anchor) self:openOverflowMenu(anchor) end
    opts.on_close     = function() self.current_viewer = nil end

    self.current_viewer = Viewer:new(opts)
    UIManager:show(self.current_viewer)
end

function WikipediaZim:_goBack()
    local prev = table.remove(self.history)
    if not prev then return end
    if self.current_entry then
        self.forward_history[#self.forward_history + 1] = self.current_entry
    end
    self:openEntry(prev, false)
end

function WikipediaZim:_goForward()
    local nxt = table.remove(self.forward_history)
    if not nxt then return end
    if self.current_entry then
        self.history[#self.history + 1] = self.current_entry
    end
    self:openEntry(nxt, false)
end

function WikipediaZim:openRandom()
    self:_ensureScanned()
    local base = self.active_base
    if not base or not self.library.by_base[base] then
        local first = self.library.zims[1]
        base = first and first.base
    end
    if not base then return end
    local z = self.library:open(base)
    local entry = z and z:randomArticleEntry()
    if not entry then
        UIManager:show(InfoMessage:new{ text = _("Could not find a random article.") })
        return
    end
    entry._base = base
    self:openEntry(entry, true)
end

function WikipediaZim:_extractHeadings(html)
    local headings = {}
    for level, inner in html:gmatch("<h([1-6])[^>]*>(.-)</h[1-6]>") do
        local text = util.htmlToPlainText(inner or "")
        text = text:gsub("%[edit%]", ""):gsub("^%s+", ""):gsub("%s+$", "")
        if text ~= "" then
            headings[#headings + 1] = { level = tonumber(level), text = text }
        end
    end
    return headings
end

function WikipediaZim:openToc(anchor)
    if not self.current_html then return end
    local headings = self:_extractHeadings(self.current_html)
    if #headings == 0 then
        UIManager:show(InfoMessage:new{ text = _("This article has no headings.") })
        return
    end
    local items = {}
    for _i, h in ipairs(headings) do
        items[#items + 1] = {
            kind = "row",
            text = string.rep("    ", math.max(h.level - 1, 0)) .. h.text,
            on_select = function()
                if self.current_viewer and not self.current_viewer:scrollToText(h.text) then
                    UIManager:show(InfoMessage:new{
                        text = T(_("Could not jump to: %1"), h.text), timeout = 2,
                    })
                end
            end,
        }
    end
    Dropdown.show{
        title = _("Table of contents"),
        anchor = anchor,
        width = math.floor(Device.screen:getWidth() * 0.7),
        max_height = math.floor(Device.screen:getHeight() * 0.75),
        scrollable = true,
        items = items,
    }
end

function WikipediaZim:openFolderMenu(anchor)
    self:_ensureScanned()
    local items = {}
    for _i, e in ipairs(self.library.zims) do
        items[#items + 1] = {
            kind = "row",
            text = e.base,
            checked_func = function() return e.base == self.active_base end,
            selected_func = function() return e.base == self.active_base end,
            on_select = function()
                self.active_base = e.base
                self:openMainPage()
            end,
        }
    end
    items[#items + 1] = { kind = "separator" }
    items[#items + 1] = {
        kind = "row",
        text = _("Set Wikipedia folder…"),
        on_select = function() self:chooseFolder() end,
    }
    items[#items + 1] = {
        kind = "row",
        text = _("Rescan ZIM files"),
        on_select = function()
            self:_rescan()
            UIManager:show(InfoMessage:new{
                text = string.format(_("Found %d ZIM(s)."), #self.library.zims),
                timeout = 2,
            })
        end,
    }
    Dropdown.show{
        title = _("ZIM library"),
        anchor = anchor,
        width = math.floor(Device.screen:getWidth() * 0.66),
        max_height = math.floor(Device.screen:getHeight() * 0.7),
        scrollable = true,
        items = items,
    }
end

function WikipediaZim:openOverflowMenu(anchor)
    local items = {}
    local function add(text, fn)
        items[#items + 1] = {
            kind = "row",
            text = text,
            on_select = fn,
        }
    end
    add(_("Search articles"), function() self:_searchFromMenu(anchor) end)
    add(_("Table of contents"), function() self:openToc(anchor) end)
    add(_("Bookmarks"), function() self:openBookmarks(anchor) end)
    add(_("Random article"), function() self:openRandom() end)
    add(_("Reading settings…"), function() self:openReadingSettings(anchor) end)
    add(_("Loaded ZIMs…"), function() self:showLoadedZims(anchor) end)
    add(_("Set Wikipedia folder…"), function() self:chooseFolder() end)
    add(_("Close viewer"), function()
        if self.current_viewer then
            UIManager:close(self.current_viewer)
            self.current_viewer = nil
        end
    end)
    add(_("About"), function()
        UIManager:show(InfoMessage:new{
            text = _("ZIM Reader\n\nReads Kiwix ZIM files (Wikipedia, Wiktionary, …) directly in KOReader."),
        })
    end)
    Dropdown.show{
        title = _("Menu"),
        anchor = anchor,
        width = math.floor(Device.screen:getWidth() * 0.55),
        max_height = math.floor(Device.screen:getHeight() * 0.75),
        items = items,
    }
end

function WikipediaZim:_followLink(href)
    if not href or href == "" or href:sub(1, 1) == "#" then return end
    if UrlPath.isExternal(href) then
        UIManager:show(InfoMessage:new{
            text = _("External link (offline):\n") .. href, timeout = 2,
        })
        return
    end
    -- Links are relative to the *current article's* URL: a page stored at
    -- "f/foo.html" links to its neighbours as "../b/bar/index.html". Resolve
    -- that against the current URL before searching the ZIM.
    local base_url = self.current_entry and self.current_entry.url
    local targets = UrlPath.candidates(base_url, href)
    if #targets == 0 then return end
    -- Look up in the same ZIM as the current article first; if not found,
    -- fall back to scanning the others (rare with one Wikipedia ZIM).
    local function find_in(z)
        for _i, target in ipairs(targets) do
            local idx, exact = z:findUrlIndex("C", target)
            if exact then
                return z:getEntryByIndex(idx), target
            end
        end
    end
    local base = self.current_entry and self.current_entry._base
    local tried = {}
    if base then
        local z = self.library:open(base)
        if z then
            local entry = find_in(z)
            if entry then
                entry._base = base
                self:openEntry(entry, true)
                return
            end
            tried[base] = true
        end
    end
    for _, e in ipairs(self.library.zims) do
        if not tried[e.base] then
            local z = self.library:open(e.base)
            if z then
                local entry = find_in(z)
                if entry then
                    entry._base = e.base
                    self:openEntry(entry, true)
                    return
                end
            end
        end
    end
    logger.warn("wikipediazim: linked article not found: " .. tostring(href)
        .. " (tried " .. table.concat(targets, ", ") .. ")")
    UIManager:show(InfoMessage:new{
        text = _("Linked article not found:\n") .. targets[1], timeout = 3,
    })
end

return WikipediaZim
