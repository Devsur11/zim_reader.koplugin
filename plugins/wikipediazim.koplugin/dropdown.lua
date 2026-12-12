--[[
Reusable dropdown panel + rows for the ZIM viewer.

Unlike KOReader's full-screen Menu, a Dropdown only occupies the small panel
region it paints: opening/closing and row updates refresh just that region,
not the whole screen. It also closes on an outside tap or the Back key.

Row kinds:
  * title      (panel header)
  * row        (text / toggle / selectable item)
  * slider     (label + value + − [track] +)
  * separator

The dropdown only repaints the row that changed; the caller is responsible
for updating the viewer content separately.
]]

local Blitbuffer = require("ffi/blitbuffer")
local Button = require("ui/widget/button")
local CenterContainer = require("ui/widget/container/centercontainer")
local Device = require("device")
local Font = require("ui/font")
local FrameContainer = require("ui/widget/container/framecontainer")
local Geom = require("ui/geometry")
local GestureRange = require("ui/gesturerange")
local HorizontalGroup = require("ui/widget/horizontalgroup")
local HorizontalSpan = require("ui/widget/horizontalspan")
local InputContainer = require("ui/widget/container/inputcontainer")
local LineWidget = require("ui/widget/linewidget")
local ScrollableContainer = require("ui/widget/container/scrollablecontainer")
local Size = require("ui/size")
local TextWidget = require("ui/widget/textwidget")
local UIManager = require("ui/uimanager")
local VerticalGroup = require("ui/widget/verticalgroup")
local VerticalSpan = require("ui/widget/verticalspan")
local _ = require("gettext")
local Screen = Device.screen

local M = {}

local function makeLine(width)
    return LineWidget:new{
        dimen = Geom:new{ w = width, h = Size.line.thin },
        background = Blitbuffer.COLOR_GRAY,
    }
end

-- ── text / toggle row ─────────────────────────────────────────────────────────

local Row = InputContainer:extend{
    id = nil,
    show_parent = nil,
    text = nil,
    text_func = nil,
    checked_func = nil,
    selected_func = nil,
    width = nil,
    face = nil,             -- optional per-row font (used by the font picker)
    on_select = nil,
    select_enabled = true,
}

function Row:init()
    self.face = self.face or Font:getFace("cfont", 18)
    self.check_face = Font:getFace("cfont", 18)
    self.row_height = Screen:scaleBySize(46)
    self.padding_h = Screen:scaleBySize(12)
    self.check_width = Screen:scaleBySize(30)
    self.label_max_width = self.width - 2 * self.padding_h - self.check_width

    self.label = TextWidget:new{
        text = self:_text(),
        face = self.face,
        max_width = self.label_max_width,
    }
    self.check = TextWidget:new{
        text = self:_check(),
        face = self.check_face,
        bold = true,
    }
    self.gap = HorizontalSpan:new{ width = 0 }
    self.content = HorizontalGroup:new{
        align = "center",
        self.label,
        self.gap,
        self.check,
    }

    -- Center the content inside a fixed-height row. The frame must never be
    -- taller than its contents: FrameContainer paints its background using
    -- `height`, which used to overflow into the next row (the selection
    -- highlight visibly cut into the following option).
    local content_h = self.content:getSize().h
    local min_pad = Size.padding.small
    local pad_v = math.max(min_pad,
        math.floor((self.row_height - content_h) / 2))
    local pad_bottom = math.max(min_pad,
        self.row_height - content_h - pad_v)
    self.frame = FrameContainer:new{
        width = self.width,
        bordersize = 0,
        padding_left = self.padding_h,
        padding_right = self.padding_h,
        padding_top = pad_v,
        padding_bottom = pad_bottom,
        background = self:_selected() and Blitbuffer.COLOR_LIGHT_GRAY
            or Blitbuffer.COLOR_WHITE,
        self.content,
    }
    self.line = makeLine(self.width)
    self[1] = VerticalGroup:new{
        align = "left",
        self.frame,
        self.line,
    }
    local size = self[1]:getSize()
    self.dimen = Geom:new{ w = size.w, h = size.h }
    self.ges_events = {
        TapRow = {
            GestureRange:new{ ges = "tap", range = function() return self.dimen end },
        },
    }
    self:_fixGap()
end

function Row:setLast(is_last)
    if not is_last or not self.line then return end
    for i, child in ipairs(self[1]) do
        if child == self.line then
            table.remove(self[1], i)
            break
        end
    end
    self.line = nil
    self[1]._size = nil
    local size = self[1]:getSize()
    self.dimen = Geom:new{ w = size.w, h = size.h }
end

function Row:_text()
    if self.text_func then return self.text_func() end
    return self.text or ""
end

function Row:_check()
    return self.checked_func and self.checked_func() and "✓" or ""
end

function Row:_selected()
    return self.selected_func and self.selected_func() or false
end

function Row:_fixGap()
    local gap = math.max(self.width - 2 * self.padding_h
        - self.label:getSize().w - self.check:getSize().w, 0)
    self.gap.width = gap
    if self.content then
        self.content._size = nil
        self.content:getSize()
    end
end

function Row:refresh()
    self.label:setText(self:_text())
    self.check:setText(self:_check())
    self.frame.background = self:_selected() and Blitbuffer.COLOR_LIGHT_GRAY
        or Blitbuffer.COLOR_WHITE
    self:_fixGap()
    UIManager:setDirty(self.show_parent or self, function() return "ui", self.dimen end)
end

function Row:onTapRow()
    if not self.select_enabled then return true end
    if self.on_select then self.on_select(self) end
    return true
end

-- ── slider row ────────────────────────────────────────────────────────────────

local SliderTrack = InputContainer:extend{
    value = 0,
    show_parent = nil,
    value_min = 0,
    value_max = 100,
    value_step = 1,
    precision = "%d",
    width = nil,
    height = nil,
    on_change = nil,
}

function SliderTrack:init()
    self.dimen = Geom:new{ w = self.width, h = self.height }
    self.ges_events = {
        TapTrack = {
            GestureRange:new{ ges = "tap", range = function() return self.dimen end },
        },
        PanTrack = {
            GestureRange:new{ ges = "pan", range = function() return self.dimen end },
        },
        PanReleaseTrack = {
            GestureRange:new{ ges = "pan_release", range = function() return self.dimen end },
        },
        SwipeTrack = {
            GestureRange:new{ ges = "swipe", range = function() return self.dimen end },
        },
    }
end

function SliderTrack:round(v)
    if v < self.value_min then v = self.value_min end
    if v > self.value_max then v = self.value_max end
    local n = math.floor((v - self.value_min) / self.value_step + 0.5)
    v = self.value_min + n * self.value_step
    return tonumber(string.format(self.precision, v))
end

function SliderTrack:setValue(v, notify)
    v = self:round(v)
    if v == self.value then return end
    self.value = v
    UIManager:setDirty(self.show_parent or self, function() return "ui", self.dimen end)
    if self.on_change then self.on_change(v, notify and true or false) end
    if not notify then self._dirty = true end
end

function SliderTrack:valueAtX(x)
    local frac = (x - self.dimen.x) / math.max(self.dimen.w, 1)
    if frac < 0 then frac = 0 elseif frac > 1 then frac = 1 end
    return self:round(self.value_min + frac * (self.value_max - self.value_min))
end

function SliderTrack:onTapTrack(_, ges)
    self:setValue(self:valueAtX(ges.pos.x), true)
    return true
end

function SliderTrack:onPanTrack(_, ges)
    if ges.pos then
        self:setValue(self:valueAtX(ges.pos.x), false)
    elseif ges.relative then
        local delta = ges.relative.x / math.max(self.dimen.w, 1)
        self:setValue(self.value + delta * (self.value_max - self.value_min), false)
    end
    return true
end

-- Commit the value that was changed while dragging. This used to happen only
-- from `onPanReleaseTrack`, but KOReader reports any drag shorter than the
-- swipe interval (~900 ms) as a `swipe`, not a `pan_release`. Quick slider
-- drags therefore moved the knob but never told the app about the new value.
function SliderTrack:_commit()
    if not self._dirty then return end
    self._dirty = false
    if self.on_change then self.on_change(self.value, true, true) end
end

function SliderTrack:onSwipeTrack(_, ges)
    local dir = ges.direction or ""
    -- Horizontal flicks position the knob at the lift point. Vertical ones are
    -- left alone so the surrounding container can scroll.
    if not (dir:find("east", 1, true) or dir:find("west", 1, true)) then
        return false
    end
    local x = ges.end_pos and ges.end_pos.x
    if x then
        local v = self:valueAtX(x)
        if v ~= self.value then
            self:setValue(v, false)
        end
    end
    self:_commit()
    return true
end

function SliderTrack:onPanReleaseTrack()
    self:_commit()
    return true
end

function SliderTrack:paintTo(bb, x, y)
    self.dimen.x = x
    self.dimen.y = y
    local w, h = self.dimen.w, self.dimen.h
    local track_h = math.max(Screen:scaleBySize(4), 2)
    local knob_r = math.min(Screen:scaleBySize(10), math.floor(h / 2) - 1)
    local cy = y + math.floor(h / 2)
    local frac = (self.value - self.value_min)
        / math.max(self.value_max - self.value_min, 0.0001)
    local filled_w = math.floor(w * frac)

    bb:paintRoundedRect(x, cy - math.floor(track_h / 2), w, track_h,
        Blitbuffer.COLOR_LIGHT_GRAY, math.floor(track_h / 2))
    if filled_w > 0 then
        bb:paintRoundedRect(x, cy - math.floor(track_h / 2),
            math.max(filled_w, track_h), track_h,
            Blitbuffer.COLOR_DARK_GRAY, math.floor(track_h / 2))
    end
    bb:paintCircle(x + filled_w, cy, knob_r, Blitbuffer.COLOR_BLACK)
end

local SliderRow = InputContainer:extend{
    id = nil,
    show_parent = nil,
    title = "",
    value = 0,
    value_min = 0,
    value_max = 100,
    value_step = 1,
    precision = "%d",
    unit = nil,
    width = nil,
    on_change = nil,
}

function SliderRow:init()
    self.label_face = Font:getFace("cfont", 18)
    self.value_face = Font:getFace("cfont", 18)

    self.value_widget = TextWidget:new{
        text = self:formatValue(self.value),
        face = self.value_face,
        bold = true,
    }
    self.title_widget = TextWidget:new{
        text = self.title,
        face = self.label_face,
        max_width = self.width - self.value_widget:getSize().w
            - Screen:scaleBySize(24),
    }
    self.label_gap = HorizontalSpan:new{ width = 0 }
    self.label_row = HorizontalGroup:new{
        align = "center",
        self.title_widget,
        self.label_gap,
        self.value_widget,
    }
    local label_row = self.label_row

    local btn_w = Screen:scaleBySize(48)
    local btn_h = Screen:scaleBySize(36)
    local gap = Screen:scaleBySize(8)
    local track_w = math.max(self.width - 2 * btn_w - 2 * gap, Screen:scaleBySize(80))

    self.track = SliderTrack:new{
        value = self.value,
        value_min = self.value_min,
        value_max = self.value_max,
        value_step = self.value_step,
        precision = self.precision,
        width = track_w,
        height = btn_h,
        show_parent = self.show_parent,
        on_change = function(v, final, force) self:setValue(v, final, force) end,
    }

    self.minus = Button:new{
        text = "−",
        width = btn_w,
        height = btn_h,
        bordersize = 0,
        radius = 0,
        padding = 0,
        text_font_size = 20,
        callback = function() self:setValue(self.value - self.value_step, true) end,
        show_parent = self.show_parent,
    }
    self.plus = Button:new{
        text = "+",
        width = btn_w,
        height = btn_h,
        bordersize = 0,
        radius = 0,
        padding = 0,
        text_font_size = 20,
        callback = function() self:setValue(self.value + self.value_step, true) end,
        show_parent = self.show_parent,
    }

    local control_row = HorizontalGroup:new{
        align = "center",
        self.minus,
        HorizontalSpan:new{ width = gap },
        CenterContainer:new{
            dimen = Geom:new{ w = track_w, h = btn_h },
            self.track,
        },
        HorizontalSpan:new{ width = gap },
        self.plus,
    }

    self.line = makeLine(self.width)
    self[1] = VerticalGroup:new{
        align = "left",
        label_row,
        control_row,
        self.line,
    }
    local size = self[1]:getSize()
    self.dimen = Geom:new{ w = size.w, h = size.h }
    self:_fixGap()
end

function SliderRow:setLast(is_last)
    if not is_last or not self.line then return end
    for i, child in ipairs(self[1]) do
        if child == self.line then
            table.remove(self[1], i)
            break
        end
    end
    self.line = nil
    self[1]._size = nil
    local size = self[1]:getSize()
    self.dimen = Geom:new{ w = size.w, h = size.h }
end

function SliderRow:formatValue(v)
    local s = string.format(self.precision, v)
    if self.unit and self.unit ~= "" then
        s = s .. "\u{202F}" .. self.unit
    end
    return s
end

function SliderRow:_fixGap()
    local gap = math.max(self.width
        - self.title_widget:getSize().w
        - self.value_widget:getSize().w, 0)
    self.label_gap.width = gap
    if self.label_row then
        self.label_row._size = nil
        self.label_row:getSize()
    end
end

function SliderRow:setValue(v, notify, force)
    v = self.track:round(v)
    if v == self.value and not (notify and force) then return end
    self.value = v
    self.track.value = v
    self.value_widget:setText(self:formatValue(v))
    self.title_widget:setMaxWidth(self.width - self.value_widget:getSize().w
        - Screen:scaleBySize(24))
    self:_fixGap()
    UIManager:setDirty(self.show_parent or self, function() return "ui", self.dimen end)
    if notify and self.on_change then self.on_change(v) end
end

-- ── dropdown panel ────────────────────────────────────────────────────────────

local Dropdown = InputContainer:extend{
    anchor = nil,       -- {x, y, w, h}
    title = nil,
    items = {},
    width = nil,
    max_height = nil,
    scrollable = false,
    on_close = nil,
    rows = {},
    rows_by_id = {},
}

function Dropdown:init()
    self.rows = {}
    self.rows_by_id = {}
    local W, H = Screen:getWidth(), Screen:getHeight()
    local margin = Screen:scaleBySize(10)
    local padding = Size.padding.large

    local face = Font:getFace("cfont", 18)
    local function measure_text(text, text_face)
        local tw = TextWidget:new{ text = text or "", face = text_face or face }
        local w = tw:getSize().w
        tw:free()
        return w
    end
    local row_chrome = 2 * Screen:scaleBySize(12) + Screen:scaleBySize(30)
    local slider_min = 2 * Screen:scaleBySize(48)
        + 2 * Screen:scaleBySize(8) + Screen:scaleBySize(80)
    local max_content = Screen:scaleBySize(140)
    for _i, spec in ipairs(self.items) do
        if spec.kind == "row" then
            local text = spec.text_func and spec.text_func() or spec.text or ""
            local w = row_chrome + measure_text(text, spec.face)
            if w > max_content then max_content = w end
        elseif spec.kind == "slider" then
            local value = string.format(spec.precision or "%d", spec.value)
            if spec.unit and spec.unit ~= "" then
                value = value .. "\u{202F}" .. spec.unit
            end
            local w = math.max(
                measure_text(spec.title or "") + measure_text(value)
                    + Screen:scaleBySize(24),
                slider_min)
            if w > max_content then max_content = w end
        end
    end

    -- Panel width follows the widest row text plus 5% right padding.
    local right_pad = math.floor(W * 0.05)
    local scrollbar_w = self.scrollable and ScrollableContainer:getScrollbarWidth() or 0
    local panel_w = max_content + math.max(right_pad, 2 * padding) + scrollbar_w
    panel_w = math.min(panel_w, W - 2 * margin)
    local inner_w = panel_w - 2 * padding
    local row_w = inner_w - scrollbar_w

    local content = VerticalGroup:new{ align = "left" }
    for _i, spec in ipairs(self.items) do
        if spec.kind == "separator" then
            content[#content + 1] = VerticalGroup:new{
                align = "left",
                VerticalSpan:new{ width = Screen:scaleBySize(4) },
                makeLine(row_w),
                VerticalSpan:new{ width = Screen:scaleBySize(4) },
            }
        elseif spec.kind == "row" then
            local row
            row = Row:new{
                id = spec.id,
                show_parent = self,
                text = spec.text,
                text_func = spec.text_func,
                checked_func = spec.checked_func,
                selected_func = spec.selected_func,
                select_enabled = spec.select_enabled ~= false,
                width = row_w,
                face = spec.face,
                on_select = function(r)
                    if spec.on_select then spec.on_select(r) end
                    if spec.close_on_select ~= false then self:close() end
                end,
            }
            content[#content + 1] = row
            self.rows[#self.rows + 1] = row
            if spec.id then self.rows_by_id[spec.id] = row end
        elseif spec.kind == "slider" then
            local slider = SliderRow:new{
                id = spec.id,
                show_parent = self,
                title = spec.title,
                value = spec.value,
                value_min = spec.value_min,
                value_max = spec.value_max,
                value_step = spec.value_step,
                precision = spec.precision,
                unit = spec.unit,
                width = row_w,
                on_change = spec.on_change,
            }
            content[#content + 1] = slider
            self.rows[#self.rows + 1] = slider
            if spec.id then self.rows_by_id[spec.id] = slider end
        end
    end

    local last_row = self.rows[#self.rows]
    if last_row and last_row.setLast then
        last_row:setLast(true)
    end
    content._size = nil
    local content_h = content:getSize().h
    local anchor = self.anchor
    local panel_x, panel_y
    if anchor then
        if anchor.x + anchor.w / 2 > W / 2 then
            panel_x = anchor.x + anchor.w - panel_w
        else
            panel_x = anchor.x
        end
        if anchor.bar_bottom then
            panel_y = anchor.bar_bottom + Screen:scaleBySize(2)
        else
            panel_y = anchor.y + anchor.h + Screen:scaleBySize(6)
        end
    else
        panel_x = math.floor((W - panel_w) / 2)
        panel_y = Screen:scaleBySize(10)
    end
    panel_x = math.max(margin, math.min(panel_x, W - panel_w - margin))

    local available = H - panel_y - margin - 2 * padding
    local max_content_h = math.min(self.max_height or math.floor(H * 0.75),
        math.max(available, math.floor(H * 0.3)))
    local display_h = math.min(content_h, max_content_h)

    local body = content
    if content_h > max_content_h then
        self.cropping_widget = ScrollableContainer:new{
            dimen = Geom:new{ w = inner_w, h = display_h },
            show_parent = self,
            content,
        }
        body = self.cropping_widget
    end

    self.panel = FrameContainer:new{
        width = panel_w,
        bordersize = Size.border.window,
        radius = 0,
        background = Blitbuffer.COLOR_WHITE,
        padding = padding,
        margin = 0,
        VerticalGroup:new{
            align = "left",
            body,
        },
    }
    local panel_h = self.panel:getSize().h
    if panel_y + panel_h > H - margin then
        panel_y = math.max(margin, H - margin - panel_h)
    end

    self.panel_x = panel_x
    self.panel_y = panel_y
    self.dimen = Geom:new{ x = panel_x, y = panel_y, w = panel_w, h = panel_h }
    self[1] = self.panel

    self.ges_events = {
        TapClose = {
            GestureRange:new{
                ges = "tap",
                range = Geom:new{ x = 0, y = 0, w = W, h = H },
            },
        },
    }
    if Device:hasKeys() then
        self.key_events = { Close = { { Device.input.group.Back } } }
    end
end

function Dropdown:paintTo(bb, _x, _y)
    self.panel:paintTo(bb, self.panel_x, self.panel_y)
end

function Dropdown:onTapClose(_arg, ges)
    if ges.pos and ges.pos:notIntersectWith(self.dimen) then
        self:close()
    end
    return true
end

function Dropdown:onClose()
    self:close()
    return true
end

function Dropdown:close()
    if self._closed then return end
    self._closed = true
    UIManager:close(self, "ui", self.dimen)
    if self.on_close then self.on_close() end
end

function M.show(opts)
    local dd = Dropdown:new(opts)
    UIManager:show(dd, "ui", dd.dimen)
    return dd
end

M.Dropdown = Dropdown
M.Row = Row
M.SliderRow = SliderRow

return M
