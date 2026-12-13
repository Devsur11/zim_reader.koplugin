--[[
Reading-settings dropdown.

All options live in one dropdown panel, with the numeric controls rendered
inline (a real draggable slider flanked by − and + buttons). Changing a
setting refreshes only that row (and the article content), never the panel.
]]

local Device = require("device")
local Dropdown = require("dropdown")
local Font = require("ui/font")
local FontChooser = require("ui/widget/fontchooser")
local FontList = require("fontlist")
local Screen = Device.screen
local ffiUtil = require("ffi/util")
local _ = require("gettext")
local T = require("ffi/util").template

local M = {}

local function fontLabel(settings)
    if settings.font_file then
        return FontChooser.getFontNameText(settings.font_file) or settings.font_file
    end
    return settings.font_face or _("Serif (default)")
end

local function anchorFor(widget)
    local d = widget and widget.dimen
    if not d then return nil end
    return { x = d.x, y = d.y, w = d.w, h = d.h }
end

local function showFontDropdown(settings, font_row, on_change, bar_bottom)
    local entries = {}
    for file in pairs(FontList.fontinfo) do
        entries[#entries + 1] = {
            file = file,
            name = FontChooser.getFontNameText(file) or file,
        }
    end
    table.sort(entries, function(a, b) return ffiUtil.strcoll(a.name, b.name) end)

    local items = {}
    for _i, e in ipairs(entries) do
        local file = e.file
        items[#items + 1] = {
            kind = "row",
            text = e.name,
            face = Font:getFace(file, 18),
            checked_func = function() return settings.font_file == file end,
            selected_func = function() return settings.font_file == file end,
            on_select = function()
                local info = FontList.fontinfo[file]
                local face = info and info[1] and info[1].name
                settings.font_file = file
                settings.font_face = face
                on_change("font", { file = file, face = face })
                font_row:refresh()
            end,
        }
    end

    local anchor = anchorFor(font_row)
    if anchor and bar_bottom then anchor.bar_bottom = bar_bottom end
    Dropdown.show{
        title = _("Font"),
        anchor = anchor,
        width = math.floor(Screen:getWidth() * 0.55),
        max_height = math.floor(Screen:getHeight() * 0.8),
        scrollable = true,
        items = items,
    }
end

function M.show(opts)
    local settings = opts.settings
    local on_change = opts.on_change
    local bar_bottom = opts.anchor and opts.anchor.bar_bottom
    local dd

    local function refreshRows()
        if not dd then return end
        local font_row = dd.rows_by_id.font
        if font_row then font_row:refresh() end
        for _i, id in ipairs({ "font_size", "margin_em", "line_spacing", "paragraph_spacing" }) do
            local row = dd.rows_by_id[id]
            if row and settings[id] ~= nil then row:setValue(settings[id], false) end
        end
        for _i, id in ipairs({ "alignment", "theme", "sideways", "hyphenation",
            "show_images", "render_style" }) do
            local row = dd.rows_by_id[id]
            if row then row:refresh() end
        end
    end

    local items = {
        {
            kind = "row",
            id = "font",
            close_on_select = false,
            text_func = function() return T(_("Font: %1"), fontLabel(settings)) end,
            on_select = function(row) showFontDropdown(settings, row, on_change, bar_bottom) end,
        },
        {
            kind = "slider",
            id = "font_size",
            title = _("Font size"),
            value = settings.font_size,
            value_min = 10,
            value_max = 150,
            value_step = 1,
            precision = "%d",
            on_change = function(v)
                settings.font_size = v
                on_change("font_size", v)
            end,
        },
        {
            kind = "slider",
            id = "margin_em",
            title = _("Side margins"),
            value = settings.margin_em,
            value_min = 0,
            value_max = 3,
            value_step = 0.1,
            precision = "%.1f",
            unit = "em",
            on_change = function(v)
                settings.margin_em = v
                on_change("margin_em", v)
            end,
        },
        {
            kind = "slider",
            id = "line_spacing",
            title = _("Line spacing"),
            value = settings.line_spacing,
            value_min = 1.0,
            value_max = 2.5,
            value_step = 0.05,
            precision = "%.2f",
            on_change = function(v)
                settings.line_spacing = v
                on_change("line_spacing", v)
            end,
        },
        {
            kind = "slider",
            id = "paragraph_spacing",
            title = _("Paragraph spacing"),
            value = settings.paragraph_spacing,
            value_min = 0,
            value_max = 1.5,
            value_step = 0.05,
            precision = "%.2f",
            unit = "em",
            on_change = function(v)
                settings.paragraph_spacing = v
                on_change("paragraph_spacing", v)
            end,
        },
        {
            kind = "row",
            id = "alignment",
            close_on_select = false,
            text_func = function()
                return T(_("Alignment: %1"),
                    settings.alignment == "justify" and _("Justify") or _("Left"))
            end,
            on_select = function(row)
                settings.alignment = settings.alignment == "justify" and "left" or "justify"
                on_change("alignment", settings.alignment)
                row:refresh()
            end,
        },
        {
            kind = "row",
            id = "theme",
            close_on_select = false,
            text_func = function()
                return T(_("Theme: %1"), settings.dark and _("Dark") or _("Light"))
            end,
            on_select = function(row)
                settings.dark = not settings.dark
                on_change("dark", settings.dark)
                row:refresh()
            end,
        },
        {
            kind = "row",
            id = "sideways",
            close_on_select = false,
            text_func = function()
                return T(_("Sideways paging: %1"),
                    settings.sideways and _("On") or _("Off"))
            end,
            on_select = function(row)
                settings.sideways = not settings.sideways
                on_change("sideways", settings.sideways)
                row:refresh()
            end,
        },
        {
            kind = "row",
            id = "hyphenation",
            close_on_select = false,
            text_func = function()
                return T(_("Hyphenation: %1"), settings.hyphenation and _("On") or _("Off"))
            end,
            on_select = function(row)
                settings.hyphenation = not settings.hyphenation
                on_change("hyphenation", settings.hyphenation)
                row:refresh()
            end,
        },
        {
            kind = "row",
            id = "show_images",
            close_on_select = false,
            text_func = function()
                return T(_("Show images: %1"), settings.show_images and _("On") or _("Off"))
            end,
            on_select = function(row)
                settings.show_images = not settings.show_images
                on_change("show_images", settings.show_images)
                row:refresh()
            end,
        },
        {
            kind = "row",
            id = "render_style",
            close_on_select = false,
            text_func = function()
                return T(_("Render style: %1"),
                    settings.render_style == "full"
                        and _("Full")
                        or _("Simple (default)"))
            end,
            on_select = function(row)
                settings.render_style = settings.render_style == "full"
                    and "simple" or "full"
                on_change("render_style", settings.render_style)
                row:refresh()
            end,
        },
        {
            kind = "row",
            id = "reset",
            close_on_select = false,
            text = _("Reset to defaults"),
            on_select = function()
                settings = opts.on_reset() or settings
                refreshRows()
            end,
        },
    }

    dd = Dropdown.show{
        title = _("Reading settings"),
        anchor = opts.anchor,
        width = math.floor(Screen:getWidth() * 0.62),
        max_height = math.floor(Screen:getHeight() * 0.8),
        items = items,
        on_close = opts.on_close,
    }
    return dd
end

return M
