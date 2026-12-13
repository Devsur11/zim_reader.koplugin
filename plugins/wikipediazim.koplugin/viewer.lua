--[[
Article viewer with a Kiwix-style top toolbar.

Layout (single bar, no bottom bar):

  [<] [>] [shuffle] [toc] [home]   [ 🔍  current title ……… ☆  tune ]   [glasses] [folder] [...]

Everything is a touch target; the bar stays visible while reading.
]]

local Blitbuffer = require("ffi/blitbuffer")
local CenterContainer = require("ui/widget/container/centercontainer")
local Device = require("device")
local Font = require("ui/font")
local FrameContainer = require("ui/widget/container/framecontainer")
local Geom = require("ui/geometry")
local GestureRange = require("ui/gesturerange")
local HorizontalScrollBar = require("ui/widget/horizontalscrollbar")
local HorizontalGroup = require("ui/widget/horizontalgroup")
local HorizontalSpan = require("ui/widget/horizontalspan")
local IconWidget = require("ui/widget/iconwidget")
local InputContainer = require("ui/widget/container/inputcontainer")
local InputText = require("ui/widget/inputtext")
local LineWidget = require("ui/widget/linewidget")
local RenderText = require("ui/rendertext")
local ScrollHtmlWidget = require("ui/widget/scrollhtmlwidget")
local ScrollTextWidget = require("ui/widget/scrolltextwidget")
local Size = require("ui/size")
local TextWidget = require("ui/widget/textwidget")
local UIManager = require("ui/uimanager")
local VerticalGroup = require("ui/widget/verticalgroup")
local VerticalSpan = require("ui/widget/verticalspan")
local Screen = Device.screen
local _ = require("gettext")

local PLUGIN_DIR = (debug.getinfo(1, "S").source:match("^@(.*)[/\\][^/\\]+$")) or "."
local ICON_DIR = PLUGIN_DIR .. "/icons"

-- Generic CSS keyword families must NOT be quoted.
local CSS_GENERIC = {
    serif = true, ["sans-serif"] = true, monospace = true,
    cursive = true, fantasy = true, ["system-ui"] = true,
}

-- A touchable icon (file path or KOReader icon name), with a dimmed state.
local BarButton = InputContainer:extend{
    icon = nil,
    file = nil,
    disabled_file = nil,
    width = nil,
    height = nil,
    padding = 0,
    enabled = true,
    callback = nil,
    show_parent = nil,
}

function BarButton:init()
    self.width = self.width or Screen:scaleBySize(34)
    self.height = self.height or self.width
    self:_makeIcon()
    self[1] = FrameContainer:new{
        bordersize = 0,
        padding = self.padding,
        margin = 0,
        self.icon_widget,
    }
    self.dimen = Geom:new{
        w = self.width + 2 * self.padding,
        h = self.height + 2 * self.padding,
    }
    self.ges_events = {
        TapIcon = {
            GestureRange:new{ ges = "tap", range = function() return self.dimen end },
        },
    }
end

function BarButton:_makeIcon()
    local icon, file = self.icon, self.file
    if not self.enabled and self.disabled_file then
        icon, file = nil, self.disabled_file
    end
    self.icon_widget = IconWidget:new{
        icon = icon,
        file = file,
        width = self.width,
        height = self.height,
        alpha = true,
    }
end

function BarButton:setIcon(icon, file)
    self.icon = icon
    self.file = file
    if self.icon_widget then self.icon_widget:free() end
    self:_makeIcon()
    self[1][1] = self.icon_widget
    UIManager:setDirty(self.show_parent or self, function() return "ui", self.dimen end)
end

function BarButton:onTapIcon()
    if not self.enabled then return true end
    if self.callback then self.callback() end
    return true
end

-- Build a valid CSS font-family value.
local function cssFamily(face)
    if not face or face == "" then return "serif" end
    if CSS_GENERIC[face] then return face end
    return string.format('"%s", serif', (face:gsub('"', "")))
end

local function makeCss(opts)
    local hyph = opts.hyphenation and "auto" or "manual"
    local family = cssFamily(opts.font_face)
    local font_face_css = ""
    if opts.font_file_path and opts.font_file_path ~= "" then
        local path = opts.font_file_path:gsub('"', "%%22")
        font_face_css = string.format(
            '@font-face { font-family:"WZIMSelected"; src:url("%s"); }\n', path)
        family = '"WZIMSelected", serif'
    end
    local base = string.format([[
        /* MuPDF's default page margin would leave an unremovable gutter even
           when the side-margin setting is 0. Zero it so 0 em means 0. */
        @page { margin:0; }
        body { margin:%.2fem; font-family:%s; line-height:%.2f;
               text-align:%s; hyphens:%s; -webkit-hyphens:%s; }
        img  { max-width:100%%; height:auto; }
    ]], opts.margin_em or 0, family, opts.line_spacing or 1.2,
        opts.alignment == "justify" and "justify" or "left", hyph, hyph)

    if opts.render_style == "full" then
        -- Full style keeps every element and the page's own CSS (passed in
        -- via page_css), so only the reading settings are imposed here. No
        -- heading/paragraph overrides and no display:none: the document styles
        -- itself and MuPDF ignores whatever CSS it cannot implement.
        return font_face_css .. base .. "a { text-decoration:underline; }\n"
    end

    return font_face_css .. base .. string.format([[
        h1   { font-size:1.35em; margin:0.5em 0 0.25em; }
        h2   { font-size:1.2em;  margin:0.7em 0 0.25em;
               border-bottom:1px solid #aaa; padding-bottom:0.1em; }
        h3   { font-size:1.05em; margin:0.5em 0 0.2em; }
        p    { margin:0 0 %.2fem; }
        a    { text-decoration:underline; color:inherit; }
        ul,ol{ margin:0.25em 0 0.45em 1em; padding:0; }
        sup,sub{ font-size:75%%; }
        .reference,.mw-editsection,.noprint{ display:none; }
    ]], opts.paragraph_spacing or 0.45)
end

-- CenterContainer that also records its own position, so progress-bar
-- repaints can target the right region.
local PositionedCenterContainer = CenterContainer:extend{}

function PositionedCenterContainer:paintTo(bb, x, y)
    if self.dimen then
        self.dimen.x = x
        self.dimen.y = y
    end
    CenterContainer.paintTo(self, bb, x, y)
end

-- HTML widget used for the article. In sideways mode the vertical scroll bar
-- is replaced by a horizontal one at the bottom, and horizontal swipes turn
-- pages.
local ViewerHtmlWidget = ScrollHtmlWidget:extend{
    sideways = false,
    on_progress = nil,
}

function ViewerHtmlWidget:_updateScrollBar(draw)
    ScrollHtmlWidget._updateScrollBar(self, draw)
    if self.on_progress then self.on_progress(self) end
end

function ViewerHtmlWidget:onScrollText(arg, ges)
    if self.sideways then
        -- Swipe left (west) advances, swipe right (east) goes back -- so the
        -- page moves in the same direction as the finger, like vertical mode.
        if ges.direction == "west" then
            self:scrollText(1)
            return true
        elseif ges.direction == "east" then
            self:scrollText(-1)
            return true
        end
        return false
    end
    return ScrollHtmlWidget.onScrollText(self, arg, ges)
end

-- Jump to a 1-based page of the laid-out HTML (used by #anchor links).
function ViewerHtmlWidget:scrollToPage(page_num)
    local box = self.htmlbox_widget
    if not box then return end
    local count = math.max(box.page_count, 1)
    page_num = math.max(1, math.min(page_num, count))
    -- scrollToRatio() maps a ratio to 1 + floor(count * ratio), so the centre
    -- of the page gives exactly the requested page.
    self:scrollToRatio((page_num - 0.5) / count)
end

-- InputText that turns the toolbar field into a real inline text box.
local SearchInput = InputText:extend{}

-- InputText recreates its dimen on every re-layout and drops its position,
-- which made the gesture hit box drift to (0,0) after each keystroke (tapping
-- between letters then missed the widget). Keep the on-screen position.
function SearchInput:initTextBox(...)
    local x = self.dimen and self.dimen.x
    local y = self.dimen and self.dimen.y
    InputText.initTextBox(self, ...)
    if x and self.dimen then
        self.dimen.x = x
        self.dimen.y = y
    end
end

function SearchInput:onTapTextBox(arg, ges)
    if self.on_activate then self.on_activate() end
    local ok = InputText.onTapTextBox(self, arg, ges)
    -- After activate()/typing the inner frame was just re-laid out and has no
    -- dimen until the next paint; place the cursor using our own dimen.
    if self._frame_textwidget and not self._frame_textwidget.dimen
        and self.dimen and ges and ges.pos then
        local off = self.margin + self.bordersize + self.padding
        self.text_widget:moveCursorToXY(
            ges.pos.x - self.dimen.x - off,
            ges.pos.y - self.dimen.y - off, true)
        self:resyncPos()
    end
    return ok
end

function SearchInput:onCloseWidget()
    local kb = self.keyboard
    if kb then
        if kb:isVisible() then
            UIManager:close(kb)
        end
        kb:free()
        self.keyboard = nil
    end
    Device:stopTextInput()
end

-- Full-width tap catcher is not needed: while editing, the Viewer is flagged
-- is_always_active and cancels the search on any tap its children did not
-- consume (keyboard keys live above it and consume their own taps).

-- The inline search field: shows the article title when idle; tapping it puts
-- a cursor in the text and opens KOReader's own virtual keyboard. Tapping
-- between letters moves the cursor (handled by InputText).
local SearchField = InputContainer:extend{
    width = nil,
    height = nil,
    title = "",
    viewer = nil,
    last_query = "",
    on_submit = nil,
    on_star = nil,
    on_settings = nil,
    editing = false,
}

function SearchField:init()
    local face = Font:getFace("cfont", 16)
    local icon_size = Screen:scaleBySize(22)
    local icon_pad = Screen:scaleBySize(10)
    local small_icon = Screen:scaleBySize(22)
    local small_pad = Screen:scaleBySize(5)
    local small_btn = small_icon + 2 * small_pad
    local icon_btn = icon_size + 2 * icon_pad
    local gap = Screen:scaleBySize(2)
    local border = 1
    local inner_h = self.height - 2 * border
    local inner_w = self.width - 2 * border
    local input_w = math.max(inner_w - icon_btn - 2 * small_btn - 2 * gap,
        Screen:scaleBySize(80))

    local line_h = TextWidget:new{ text = "Ag", face = face }:getSize().h
    local hint_w = input_w - ScrollTextWidget.scroll_bar_width
        - ScrollTextWidget.text_scroll_span
    local hint = RenderText:truncateTextByWidth(self.title or "", face,
        math.max(hint_w, Screen:scaleBySize(40)), true)

    self.input = SearchInput:new{
        text = "",
        hint = hint,
        face = face,
        width = input_w,
        height = line_h,
        scroll = true,
        cursor_at_end = true,
        focused = false,
        padding = 0,
        margin = 0,
        bordersize = 0,
        parent = self.viewer,
        enter_callback = function() self:submit() end,
    }
    self.input.on_activate = function() self:activate() end

    -- TextWidget/TextBoxWidget reserve descender space below the glyphs, so a
    -- vertically centered line box still looks a few pixels too high. Nudge
    -- the line down to center the visible ink in the field.
    local text_shift = math.max(1, math.floor(line_h * 0.12 + 0.5))
    local input_box = CenterContainer:new{
        dimen = Geom:new{ w = input_w, h = inner_h },
        FrameContainer:new{
            bordersize = 0,
            margin = 0,
            padding = 0,
            padding_top = 2 * text_shift,
            padding_bottom = 0,
            self.input,
        },
    }

    self.icon = FrameContainer:new{
        bordersize = 0,
        padding = 0,
        margin = 0,
        CenterContainer:new{
            dimen = Geom:new{ w = icon_btn, h = inner_h },
            IconWidget:new{
                icon = "appbar.search",
                width = icon_size,
                height = icon_size,
                alpha = true,
            },
        },
    }

    self.star = BarButton:new{
        icon = "star.empty",
        width = small_icon,
        height = small_icon,
        padding = small_pad,
        callback = self.on_star,
        show_parent = self.viewer,
    }
    self.settings = BarButton:new{
        file = ICON_DIR .. "/tune.svg",
        width = small_icon,
        height = small_icon,
        padding = small_pad,
        callback = self.on_settings,
        show_parent = self.viewer,
    }

    local row = HorizontalGroup:new{
        align = "center",
        self.icon,
        input_box,
        self.star,
        self.settings,
    }
    self[1] = FrameContainer:new{
        width = self.width,
        height = self.height,
        bordersize = border,
        radius = Screen:scaleBySize(9),
        color = Blitbuffer.COLOR_DARK_GRAY,
        background = Blitbuffer.COLOR_WHITE,
        padding = 0,
        margin = 0,
        CenterContainer:new{
            dimen = Geom:new{ w = inner_w, h = inner_h },
            row,
        },
    }
    self.dimen = Geom:new{ w = self.width, h = self.height }

    self.ges_events = {
        TapField = {
            GestureRange:new{ ges = "tap", range = function() return self.dimen end },
        },
    }

    -- Closing KOReader's keyboard (globe/back) also ends editing and restores
    -- the title placeholder.
    local kb = self.input.keyboard
    if kb then
        local orig_close = kb.onCloseWidget
        kb.onCloseWidget = function(...)
            orig_close(...)
            if self.editing then self:deactivate() end
        end
    end
end

function SearchField:setTitle(title)
    self.title = title or ""
    self.input.hint = RenderText:truncateTextByWidth(self.title,
        self.input.face,
        math.max(self.input.width - ScrollTextWidget.scroll_bar_width
            - ScrollTextWidget.text_scroll_span, Screen:scaleBySize(40)), true)
    if not self.editing then
        self.input:setText("")
    end
end

function SearchField:refresh()
    if self.dimen then
        UIManager:setDirty(self.viewer, function() return "ui", self.dimen end)
    end
end

function SearchField:activate()
    if self.editing then return end
    self.editing = true
    self.input:setText(self.last_query or "")
    self.input:focus()
    if self.viewer and self.viewer.setSearchMode then
        self.viewer:setSearchMode(true)
    end
    if not self.input:isKeyboardVisible() then
        self.input:onShowKeyboard()
    end
    self:refresh()
end

function SearchField:deactivate()
    if not self.editing then return end
    self.editing = false
    self.last_query = self.input:getText() or self.last_query
    self.input:onCloseKeyboard()
    self.input:unfocus()
    self.input:setText("")
    if self.viewer and self.viewer.setSearchMode then
        self.viewer:setSearchMode(false)
    end
    self:refresh()
end

function SearchField:submit()
    local q = self.input:getText() or ""
    q = q:gsub("^%s+", ""):gsub("%s+$", "")
    self.last_query = q
    self:deactivate()
    if q ~= "" and self.on_submit then self.on_submit(q) end
end

function SearchField:onTapField(_arg, ges)
    if self.editing and self.icon.dimen and ges.pos
        and ges.pos:intersectWith(self.icon.dimen) then
        self:submit()
    else
        self:activate()
    end
    return true
end

local Viewer = InputContainer:extend{
    title = "",
    html = "",
    page_css = nil,
    html_resource_directory = nil,
    font_size = 26,
    font_face = nil,
    font_file_path = nil,
    line_spacing = 1.2,
    margin_em = 0,
    paragraph_spacing = 0.45,
    alignment = "left",
    hyphenation = false,
    render_style = "simple",
    sideways = false,
    is_bookmarked = false,
    last_query = nil,
    can_go_back = false,
    can_go_forward = false,
    on_link = nil,
    on_back = nil,
    on_forward = nil,
    on_random = nil,
    on_toc = nil,
    on_home = nil,
    on_search = nil,
    on_search_submit = nil,
    on_bookmark = nil,
    on_settings = nil,
    on_bookmarks = nil,
    on_folder = nil,
    on_menu = nil,
    on_close = nil,
}

function Viewer:init()
    self.dimen = Geom:new{
        x = 0, y = 0,
        w = Screen:getWidth(),
        h = Screen:getHeight(),
    }
    self:_build()
end

function Viewer:_build()
    local W, H = Screen:getWidth(), Screen:getHeight()

    local icon_size = Screen:scaleBySize(30)
    local icon_pad = Screen:scaleBySize(8)
    local btn = icon_size + 2 * icon_pad
    local h_pad = Screen:scaleBySize(4)
    local v_pad = Screen:scaleBySize(7)
    local gap = Screen:scaleBySize(8)
    local line_h = Size.line.medium

    -- The toolbar content area is everything above its bottom separator line.
    local bar_h = btn + 2 * v_pad + line_h
    local top_pad = math.floor((bar_h - btn) / 2)
    local bottom_pad = bar_h - line_h - btn - top_pad
    self.bar_h = bar_h

    -- Center a widget against the full toolbar height, not against its own
    -- (smaller) height. Every icon/element gets the same vertical center.
    local function vcenter(widget)
        local size = widget:getSize()
        return CenterContainer:new{
            dimen = Geom:new{ w = size.w, h = btn },
            widget,
        }
    end

    -- Keep the search field at most 25% of the screen wide; this lets the
    -- layout stay inside the screen even when KOReader reports a high DPI.
    local min_field = math.min(Screen:scaleBySize(220), math.floor(W * 0.25))
    local field_w = math.max(W - 2 * h_pad - 8 * btn - 2 * gap - 2, min_field)
    local field_h = btn - 2

    local function nav_button(icon, file, enabled, callback, disabled_file)
        return BarButton:new{
            icon = icon,
            file = file,
            disabled_file = disabled_file,
            width = icon_size,
            height = icon_size,
            padding = icon_pad,
            enabled = enabled ~= false,
            callback = callback,
            show_parent = self,
        }
    end

    local toc, bookmarks, folder, more

    -- Any toolbar action outside the search box also cancels an active search.
    local function outside_action(fn)
        return function()
            if self.search_field then self.search_field:deactivate() end
            if fn then fn() end
        end
    end

    local back = nav_button("chevron.left", nil, self.can_go_back,
        outside_action(function() if self.on_back then self.on_back() end end),
        ICON_DIR .. "/chevron.left.gray.svg")
    local forward = nav_button("chevron.right", nil, self.can_go_forward,
        outside_action(function() if self.on_forward then self.on_forward() end end),
        ICON_DIR .. "/chevron.right.gray.svg")
    local random = nav_button(nil, ICON_DIR .. "/shuffle.svg", true,
        outside_action(function() if self.on_random then self.on_random() end end))
    toc = nav_button(nil, ICON_DIR .. "/toc.svg", true,
        outside_action(function()
            if self.on_toc then self.on_toc(self:_anchor(toc)) end
        end))
    local home = nav_button("home", nil, true,
        outside_action(function() if self.on_home then self.on_home() end end))
    bookmarks = nav_button(nil, ICON_DIR .. "/glasses.svg", true,
        outside_action(function()
            if self.on_bookmarks then self.on_bookmarks(self:_anchor(bookmarks)) end
        end))
    folder = nav_button(nil, ICON_DIR .. "/folder.svg", true,
        outside_action(function()
            if self.on_folder then self.on_folder(self:_anchor(folder)) end
        end))
    more = nav_button(nil, ICON_DIR .. "/more.svg", true,
        outside_action(function()
            if self.on_menu then self.on_menu(self:_anchor(more)) end
        end))

    local search_field
    search_field = SearchField:new{
        width = field_w,
        height = field_h,
        title = self.title,
        last_query = self.last_query,
        viewer = self,
        on_star = function() if self.on_bookmark then self.on_bookmark() end end,
        on_settings = function()
            if self.search_field then self.search_field:deactivate() end
            if self.on_settings then self.on_settings(self:_anchor(search_field)) end
        end,
        on_submit = function(q)
            if self.on_search_submit then
                self.on_search_submit(q, self:_anchor(search_field))
            end
        end,
    }
    search_field.star:setIcon(self.is_bookmarked and "star.full" or "star.empty")
    self.search_field = search_field
    self.search_button = search_field
    self.star_button = search_field.star
    self.settings_button = search_field.settings

    local row = HorizontalGroup:new{
        align = "center",
        vcenter(back), vcenter(forward), vcenter(random), vcenter(toc),
        vcenter(home),
        HorizontalSpan:new{ width = gap },
        vcenter(search_field),
        HorizontalSpan:new{ width = gap },
        vcenter(bookmarks), vcenter(folder), vcenter(more),
    }

    local bar = FrameContainer:new{
        bordersize = 0,
        padding = 0,
        margin = 0,
        background = Blitbuffer.COLOR_LIGHT_GRAY,
        VerticalGroup:new{
            align = "center",
            VerticalSpan:new{ width = top_pad },
            row,
            VerticalSpan:new{ width = bottom_pad },
            LineWidget:new{
                dimen = Geom:new{ w = W, h = line_h },
                background = Blitbuffer.COLOR_GRAY,
            },
        },
    }

    -- Content: full width below the bar; settings changes replace only this
    -- child widget, never the top toolbar.
    self.content_h = math.max(H - bar_h, Screen:scaleBySize(100))
    self.h_pad_content = Screen:scaleBySize(2)
    self.v_pad_content = Screen:scaleBySize(2)

    self.content_frame = FrameContainer:new{
        bordersize = 0,
        padding_left = self.h_pad_content,
        padding_right = self.h_pad_content,
        padding_top = self.v_pad_content,
        padding_bottom = 0,
    }
    self:_rebuildContent()

    self[1] = FrameContainer:new{
        background = Blitbuffer.COLOR_WHITE,
        bordersize = 0,
        padding = 0,
        margin = 0,
        VerticalGroup:new{
            align = "left",
            bar,
            self.content_frame,
        },
    }

    self.ges_events = {
        TapCancelSearch = {
            GestureRange:new{
                ges = "tap",
                range = function()
                    return Geom:new{ x = 0, y = 0,
                        w = Screen:getWidth(), h = Screen:getHeight() }
                end,
            },
        },
    }

    if Device:hasKeys() then
        self.key_events = { Close = { { Device.input.group.Back } } }
    end
end

function Viewer:_rebuildContent()
    if self.html_widget and self.html_widget.htmlbox_widget then
        self.html_widget.htmlbox_widget:free()
    end
    local W = Screen:getWidth()
    local content_w = W - 2 * self.h_pad_content
    local bar_block_h = 0

    if self.sideways then
        self.sideways_bar = HorizontalScrollBar:new{
            width = content_w,
            height = Screen:scaleBySize(6),
            scroll_callback = function(ratio)
                if self.html_widget then self.html_widget:scrollToRatio(ratio) end
            end,
        }
        bar_block_h = self.sideways_bar:getSize().h + Screen:scaleBySize(4)
    else
        self.sideways_bar = nil
    end

    self.html_widget = self:_makeHtmlWidget(
        content_w, self.content_h - self.v_pad_content - bar_block_h)

    if self.sideways then
        local box = self.html_widget.htmlbox_widget
        local count = math.max(box.page_count, 1)
        self.sideways_bar:set((box.page_number - 1) / count,
            box.page_number / count)
        self.sideways_bar_box = PositionedCenterContainer:new{
            dimen = Geom:new{ w = content_w, h = bar_block_h
                - Screen:scaleBySize(4) },
            self.sideways_bar,
        }
        self.content_frame[1] = VerticalGroup:new{
            align = "left",
            self.html_widget,
            VerticalSpan:new{ width = Screen:scaleBySize(4) },
            self.sideways_bar_box,
        }
    else
        self.sideways_bar_box = nil
        self.content_frame[1] = self.html_widget
    end
    -- The outer vertical group caches its height; content height may change
    -- when switching between vertical and sideways modes.
    if self[1] and self[1][1] then
        self[1][1]._size = nil
    end
end

function Viewer:_makeHtmlWidget(w, h)
    local sideways = self.sideways
    -- Declared before the constructor: the link callback below needs to refer
    -- to this widget, and a `local` only enters scope after its initialiser.
    local widget
    widget = ViewerHtmlWidget:new{
        html_body = self.html,
        -- Page CSS (Full style) has to go through this slot: MuPDF only reads
        -- stylesheets from <head>, which HtmlBoxWidget builds around the body.
        -- Keep it before the reader CSS so the reading settings still win.
        css = (self.page_css or "") .. makeCss(self),
        default_font_size = self.font_size,
        width = w,
        height = h,
        dialog = self,
        sideways = sideways,
        scroll_bar_width = sideways and 0 or Screen:scaleBySize(6),
        text_scroll_span = sideways and 0 or Screen:scaleBySize(12),
        html_resource_directory = self.html_resource_directory,
        html_link_tapped_callback = function(link)
            if not link then return end
            -- In-document anchors (#section) resolve to a page/position in
            -- the laid-out HTML; scroll there instead of treating them as
            -- ZIM lookups.
            if link.page ~= nil then
                widget:scrollToPage(link.page + 1) -- MuPDF pages are 0-based
                return
            end
            local href = link.uri or link.url
            if href and href ~= "" then
                if self.on_link then self.on_link(href) end
            end
        end,
    }
    widget.on_progress = function(html_widget)
        local box = self.sideways_bar_box
        if not box or not box.dimen then return end
        local hbox = html_widget.htmlbox_widget
        local count = math.max(hbox.page_count, 1)
        self.sideways_bar:set((hbox.page_number - 1) / count,
            hbox.page_number / count)
        UIManager:setDirty(self, function() return "ui", box.dimen end)
    end
    if self.search_field and self.search_field.editing then
        widget:setTapScrollEnabled(false)
        if widget.htmlbox_widget then
            widget.htmlbox_widget.html_link_tapped_callback = nil
        end
    end
    return widget
end

function Viewer:_anchor(widget)
    local d = widget and widget.dimen
    if not d then return nil end
    return {
        x = d.x, y = d.y, w = d.w, h = d.h,
        bar_bottom = self.bar_h,
    }
end

function Viewer:updateContent(opts, new_html, resource_dir)
    local ratio = self.html_widget and self.html_widget:getCurrentRatio() or 0
    if new_html then self.html = new_html end
    if resource_dir ~= nil then self.html_resource_directory = resource_dir end
    if opts then
        for k, v in pairs(opts) do self[k] = v end
    end

    self:_rebuildContent()

    if ratio > 0 then self.html_widget:scrollToRatio(ratio) end

    local target = self.content_frame
    if target.dimen then
        UIManager:setDirty(self, function() return "ui", target.dimen end)
    else
        UIManager:setDirty(self, "ui")
    end
end

function Viewer:updateSettings(opts)
    self:updateContent(opts)
end

function Viewer:setHtml(html, opts, resource_dir)
    self:updateContent(opts, html, resource_dir)
end

function Viewer:setBookmarked(is_bookmarked)
    self.is_bookmarked = is_bookmarked
    if self.star_button then
        self.star_button:setIcon(is_bookmarked and "star.full" or "star.empty")
    end
end

function Viewer:openInlineSearch()
    if self.search_field then self.search_field:activate() end
end

-- While the inline search is active the Viewer is flagged `is_always_active`
-- so taps above the virtual keyboard still reach it (KOReader only forwards
-- unhandled events to always-active widgets, not to ordinary lower ones).
-- Content tap-paging and link following are suspended so that the first tap
-- in the article cancels the search instead of opening a link or turning a
-- page.
function Viewer:setSearchMode(on)
    self.is_always_active = on and true or nil
    local html = self.html_widget
    if not html then return end
    html:setTapScrollEnabled(not on)
    local box = html.htmlbox_widget
    if not box then return end
    if on then
        self._saved_link_callback = box.html_link_tapped_callback
        box.html_link_tapped_callback = nil
    else
        box.html_link_tapped_callback = self._saved_link_callback
        self._saved_link_callback = nil
    end
end

function Viewer:onTapCancelSearch()
    if self.search_field and self.search_field.editing then
        self.search_field:deactivate()
        return true
    end
    return false
end

-- Called by the inline InputText when the hardware/keyboard Back closes the
-- edit box: end editing instead of closing the viewer.
function Viewer:onCloseDialog()
    if self.search_field then self.search_field:deactivate() end
    return true
end

function Viewer:scrollToText(text)
    local htmlbox = self.html_widget and self.html_widget.htmlbox_widget
    if not htmlbox or not text or text == "" then return false end
    local found = htmlbox:findText(text)
    htmlbox:clearSearch()
    if found then
        htmlbox:freeBb()
        self.html_widget:_updateScrollBar()
        if self.content_frame and self.content_frame.dimen then
            UIManager:setDirty(self,
                function() return "ui", self.content_frame.dimen end)
        else
            UIManager:setDirty(self, "ui")
        end
        return true
    end
    return false
end

function Viewer:onShow()
    UIManager:setDirty(self, function() return "ui", self.dimen end)
    return true
end

function Viewer:onCloseWidget()
    self.is_always_active = nil
    UIManager:setDirty(nil, function() return "partial", self.dimen end)
end

function Viewer:onClose()
    UIManager:close(self)
    if self.on_close then self.on_close() end
    return true
end

return Viewer
