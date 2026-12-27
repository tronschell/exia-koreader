--[[--
Exia's screens on the e-reader: Home, a series, Search, picking chapters from the phone, Sending, Storage and pairing.

E-ink rules: a white page, black type, a few grays the panel shows cleanly, 2 px rules, no animation. Lists page
instead of scrolling (swipe or tap the arrows), and screens redraw only when something changed.
--]]

local Api = require("exia_api")
local Blitbuffer = require("ffi/blitbuffer")
local ButtonDialog = require("ui/widget/buttondialog")
local CenterContainer = require("ui/widget/container/centercontainer")
local ConfirmBox = require("ui/widget/confirmbox")
local DataStorage = require("datastorage")
local Device = require("device")
local Event = require("ui/event")
local Font = require("ui/font")
local FrameContainer = require("ui/widget/container/framecontainer")
local Geom = require("ui/geometry")
local Here = require("exia_device")
local GestureRange = require("ui/gesturerange")
local HorizontalGroup = require("ui/widget/horizontalgroup")
local HorizontalSpan = require("ui/widget/horizontalspan")
local ImageWidget = require("ui/widget/imagewidget")
local InfoMessage = require("ui/widget/infomessage")
local InputContainer = require("ui/widget/container/inputcontainer")
local InputDialog = require("ui/widget/inputdialog")
local KindleBooks = require("exia_kindlebooks")
local LeftContainer = require("ui/widget/container/leftcontainer")
local Library = require("exia_library")
local LineWidget = require("ui/widget/linewidget")
local NetworkMgr = require("ui/network/manager")
local OverlapGroup = require("ui/widget/overlapgroup")
local Sleep = require("exia_sleep")
local Sync = require("exia_sync")
local TrackStore = require("exia_tracking")
local TextBoxWidget = require("ui/widget/textboxwidget")
local TextWidget = require("ui/widget/textwidget")
local UIManager = require("ui/uimanager")
local VerticalGroup = require("ui/widget/verticalgroup")
local VerticalSpan = require("ui/widget/verticalspan")
local Widget = require("ui/widget/widget")
local lfs = require("libs/libkoreader-lfs")
local logger = require("logger")
local sha2 = require("ffi/sha2")
local socket_url = require("socket.url")
local util = require("util")
local Screen = Device.screen

local BLACK = Blitbuffer.COLOR_BLACK
local WHITE = Blitbuffer.COLOR_WHITE
local DATA = Blitbuffer.COLOR_GRAY_4 or Blitbuffer.COLOR_DARK_GRAY
local MID = Blitbuffer.COLOR_GRAY_6 or Blitbuffer.COLOR_DARK_GRAY
local LIGHT = Blitbuffer.COLOR_LIGHT_GRAY

local UI = { path = nil, controller = nil, stack = {}, navigations = 0 }

-- Metrics: the canvas draws the Kindle at half size (536 × 724 for 1072 × 1448), so S() turns canvas points into pixels.

local W, H, unit, font_scale = 0, 0, 1, 1
local faces = {}

local function metrics()
    local w, h = Screen:getWidth(), Screen:getHeight()
    if w ~= W or h ~= H then
        W, H = w, h
        unit = math.min(W / 536, H / 724)
        font_scale = Screen:scaleBySize(1000) / 1000
        faces = {}
    end
end

local function S(n) return math.floor(n * unit + 0.5) end

local FONT_FILES = {
    regular = "Geist-Regular", medium = "Geist-Medium", semibold = "Geist-SemiBold",
    bold = "Geist-Bold", heavy = "Geist-ExtraBold", mono = "GeistMono-SemiBold",
}
local FALLBACK = { regular = "cfont", medium = "cfont", semibold = "tfont", bold = "tfont", heavy = "tfont", mono = "infont" }

local function face(weight, size)
    local key = weight .. size
    if faces[key] then return faces[key] end
    local arg = math.max(6, math.floor(S(size) / font_scale + 0.5))
    local found = Font:getFace("exia/" .. FONT_FILES[weight] .. ".ttf", arg) or Font:getFace(FALLBACK[weight], arg)
    faces[key] = found
    return found
end

-- Formatting -----------------------------------------------------------------------------------------------------

local function size_text(bytes)
    bytes = tonumber(bytes) or 0
    if bytes >= 1e9 then return string.format("%.2f GB", bytes / 1e9) end
    if bytes >= 1e8 then return string.format("%d MB", math.floor(bytes / 1e6 + 0.5)) end
    if bytes >= 1e6 then return string.format("%.1f MB", bytes / 1e6) end
    if bytes >= 1e3 then return string.format("%d KB", math.floor(bytes / 1e3 + 0.5)) end
    return string.format("%d B", bytes)
end
UI.size_text = size_text

local function plural(n, one, many)
    return string.format("%d %s", n, n == 1 and one or many)
end

local function short_chapter(entry)
    local number = Library.number_text(entry.number)
    if number ~= "" and (tonumber(entry.number) or 0) > 0 then return "Ch. " .. number end
    return entry.label or "Chapter"
end

local function phone_name()
    return Api:phoneName()
end

local MONTHS = { "Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec" }

--- A day: "Today", "Yesterday", "Nov 3", or "Nov 3, 2025" from another year.
local function day_text(t)
    t = tonumber(t)
    if not t or t <= 0 then return nil end
    local now = os.date("*t")
    local today = os.time{ year = now.year, month = now.month, day = now.day, hour = 0 }
    if t >= today and t < today + 86400 then return "Today" end
    if t >= today - 86400 and t < today then return "Yesterday" end
    local d = os.date("*t", t)
    if d.year == now.year then return string.format("%s %d", MONTHS[d.month], d.day) end
    return string.format("%s %d, %d", MONTHS[d.month], d.day, d.year)
end
UI.day_text = day_text

--- "Released Nov 3 · Added Today": when the source put a chapter out, and when it landed on this e-reader.
local function chapter_dates(chapter, with_added)
    local parts = {}
    local released = day_text(chapter.released)
    if released then table.insert(parts, "Released " .. released) end
    local added = with_added and day_text(chapter.added)
    if added then table.insert(parts, "Added " .. added) end
    if #parts == 0 then return nil end
    return table.concat(parts, " · ")
end

--- Chapters oldest first (reading order) or newest first, the same on every series and in Get Chapters.
function UI.chapterOrder() return Api:get("chapter_order", "oldest") end

local function in_order(list, order)
    if order ~= "newest" then return list end
    local out = {}
    for i = #list, 1, -1 do out[#out + 1] = list[i] end
    return out
end

-- Building blocks ------------------------------------------------------------------------------------------------

local function text(str, weight, size, opts)
    opts = opts or {}
    return TextWidget:new{
        text = str or "",
        face = face(weight, size),
        fgcolor = opts.color or BLACK,
        max_width = opts.max_width,
    }
end

local function data(str, opts)
    opts = opts or {}
    return text(str, "semibold", opts.size or 12, { color = opts.color or DATA, max_width = opts.max_width })
end

local function label(str)
    return text(tostring(str):upper(), "heavy", 12)
end

local function rule(width, thickness)
    return LineWidget:new{ background = BLACK, dimen = Geom:new{ w = width or W, h = math.max(1, S(thickness or 2)) } }
end

local function vspace(n) return VerticalSpan:new{ width = S(n) } end
local function hspace(n) return HorizontalSpan:new{ width = S(n) } end
local function hpx(px) return HorizontalSpan:new{ width = math.max(0, px) } end

local function icon(name, size)
    return ImageWidget:new{
        file = UI.path .. "/icons/" .. name .. ".svg",
        width = size, height = size, scale_factor = 0, alpha = true,
        -- Icons turn white with the rest of the screen in Dark Mode; covers keep their own colours.
        is_icon = true,
    }
end

--- A filled shape the size of `dimen`: dots, swatches, placeholders.
local Blank = Widget:extend{}
function Blank:getSize() return self.dimen end
function Blank:paintTo() end

local function blank(w, h)
    return Blank:new{ dimen = Geom:new{ w = w, h = h } }
end

--- Taps and long-presses anywhere on its child.
local Tap = InputContainer:extend{ callback = nil, hold = nil }

function Tap:init()
    local size = self[1]:getSize()
    self.dimen = Geom:new{ x = 0, y = 0, w = size.w, h = size.h }
    local range = function() return self.dimen end
    self.ges_events.TapExia = { GestureRange:new{ ges = "tap", range = range } }
    if self.hold then
        self.ges_events.HoldExia = { GestureRange:new{ ges = "hold", range = range } }
    end
end

--- Runs a tap's work so that a mistake in Exia shows a message instead of closing KOReader.
local function guarded(work)
    local ok, err = xpcall(work, debug.traceback)
    if not ok then
        logger.err("Exia:", err)
        UIManager:show(InfoMessage:new{ text = "Something went wrong in Exia. Try again.", timeout = 3 })
    end
end
UI.guarded = guarded

function Tap:onTapExia()
    if self.callback then guarded(self.callback) end
    return true
end

function Tap:onHoldExia()
    if self.hold then guarded(self.hold) end
    return true
end

local function tap(widget, callback, hold)
    return Tap:new{ widget, callback = callback, hold = hold }
end

local function powerd()
    local ok, pd = pcall(function() return Device:getPowerDevice() end)
    return ok and pd or nil
end

--- Calls a frontlight or battery method that not every e-reader's KOReader has; nil when it can't.
local function device_call(target, method, ...)
    if not target or type(target[method]) ~= "function" then return nil end
    local ok, value = pcall(target[method], target, ...)
    if ok then return value end
    logger.warn("Exia:", method, value)
    return nil
end

--- The battery as the e-reader draws it: an outline with a nub, filled to the charge.
local Battery = Widget:extend{ level = 100, width = 26, height = 13 }
function Battery:getSize() return Geom:new{ w = self.width, h = self.height } end
function Battery:paintTo(bb, x, y)
    local w, h = self.width, self.height
    local nub_w = math.max(2, math.floor(w * 0.1))
    local body_w = w - nub_w
    local border = math.max(1, S(1.5))
    local radius = math.max(1, math.floor(h * 0.22))
    bb:paintRoundedRect(x, y, body_w, h, WHITE, radius)
    bb:paintBorder(x, y, body_w, h, border, BLACK, radius)
    local nub_h = math.floor(h * 0.42)
    bb:paintRect(x + body_w, y + math.floor((h - nub_h) / 2), nub_w, nub_h, BLACK)
    local inset = border + math.max(1, S(1.5))
    local fill = math.floor((body_w - 2 * inset) * math.max(0, math.min(100, self.level)) / 100 + 0.5)
    if fill > 0 then bb:paintRect(x + inset, y + inset, fill, h - 2 * inset, BLACK) end
end

--- The charge and whether it's charging; nil on an e-reader whose KOReader can't tell.
local function battery_state()
    local level = tonumber(device_call(powerd(), "getCapacity"))
    if not level then return nil end
    return math.floor(level + 0.5), device_call(powerd(), "isCharging") == true
end

--- Battery, a bolt while charging, and the percentage, for the top bar.
local function battery_widget(level, charging)
    local items = { align = "center", Battery:new{ level = level, width = S(25), height = S(12) } }
    if charging then
        table.insert(items, hspace(2))
        table.insert(items, icon("zap", S(13)))
    end
    table.insert(items, hspace(5))
    table.insert(items, text(string.format("%d%%", level), "bold", 13))
    return HorizontalGroup:new(items)
end

--- The whole top bar: a tap that none of its buttons took opens Quick Settings. Its own event name keeps it from
--- setting off the buttons inside it.
local BarTap = InputContainer:extend{ callback = nil }

function BarTap:init()
    local size = self[1]:getSize()
    self.dimen = Geom:new{ x = 0, y = 0, w = size.w, h = size.h }
    self.ges_events.TapExiaBar = { GestureRange:new{ ges = "tap", range = function() return self.dimen end } }
end

function BarTap:onTapExiaBar()
    if self.callback then guarded(self.callback) end
    return true
end

--- A capsule: the black primary button, the outlined secondary one, and the status pill.
local function capsule(content, opts)
    local h = opts.height
    local border = opts.border or 0
    local w = math.max(content:getSize().w + 2 * (opts.pad or S(18)), opts.min_width or 0)
    return FrameContainer:new{
        bordersize = border, color = BLACK, background = opts.fill or WHITE,
        radius = math.floor(h / 2), padding = 0, margin = 0,
        CenterContainer:new{ dimen = Geom:new{ w = w - 2 * border, h = h - 2 * border }, content },
    }
end

local function primary(str, callback, opts)
    opts = opts or {}
    local disabled = opts.disabled
    local button = capsule(text(str, "bold", opts.size or 14, { color = disabled and DATA or WHITE }), {
        height = opts.height or S(40), fill = disabled and LIGHT or BLACK, min_width = opts.width,
        pad = opts.pad,
    })
    if disabled or not callback then return button end
    return tap(button, callback)
end

local function secondary(str, callback, opts)
    opts = opts or {}
    local button = capsule(text(str, "bold", opts.size or 14), {
        height = opts.height or S(40), border = S(2), min_width = opts.width, pad = opts.pad,
    })
    if not callback then return button end
    return tap(button, callback)
end

local function dot(filled)
    local d = filled and S(9) or S(9)
    return FrameContainer:new{
        bordersize = filled and 0 or S(2), color = BLACK, background = filled and BLACK or WHITE,
        radius = math.floor(d / 2), padding = 0, margin = 0,
        blank(d - (filled and 0 or 2 * S(2)), d - (filled and 0 or 2 * S(2))),
    }
end

--- The read state of a chapter: filled when read, half while reading, a ring when new.
local Mark = Widget:extend{ size = 22, state = "new" }
function Mark:getSize() return Geom:new{ w = self.size, h = self.size } end
function Mark:paintTo(bb, x, y)
    local r = math.floor(self.size / 2)
    local cx, cy = x + r, y + r
    local line = math.max(2, S(2))
    if not bb.paintCircle then
        bb:paintBorder(x, y, self.size, self.size, line, BLACK, r)
        if self.state == "read" then bb:paintRoundedRect(x, y, self.size, self.size, BLACK, r) end
        return
    end
    if self.state == "read" then
        bb:paintCircle(cx, cy, r, BLACK, r)
        return
    end
    if self.state == "now" then
        bb:paintCircle(cx, cy, r, BLACK, r)
        bb:paintRect(cx, y, self.size - r, self.size, WHITE)
    end
    bb:paintCircle(cx, cy, r, BLACK, line)
end

--- A thin progress bar with a black fill.
local Track = Widget:extend{ width = 100, height = 6, fraction = 0 }
function Track:getSize() return Geom:new{ w = self.width, h = self.height } end
function Track:paintTo(bb, x, y)
    local r = math.floor(self.height / 2)
    local border = math.max(1, S(1.5))
    bb:paintRoundedRect(x, y, self.width, self.height, WHITE, r)
    local fill = math.floor(self.width * math.max(0, math.min(1, self.fraction or 0)) + 0.5)
    if fill > 0 then bb:paintRoundedRect(x, y, math.max(fill, self.height), self.height, BLACK, r) end
    bb:paintBorder(x, y, self.width, self.height, border, BLACK, r)
end

local function track(width, height, fraction)
    return Track:new{ width = width, height = height, fraction = fraction }
end

--- The storage bar: manga, the Kindle's own files, crash logs (hatched), free.
local StorageBar = Widget:extend{ width = 100, height = 22, parts = {} }
function StorageBar:getSize() return Geom:new{ w = self.width, h = self.height } end
function StorageBar:paintTo(bb, x, y)
    local border = math.max(2, S(2))
    local r = S(6)
    bb:paintRoundedRect(x, y, self.width, self.height, WHITE, r)
    local inner_x, inner_w = x + border, self.width - 2 * border
    local inner_y, inner_h = y + border, self.height - 2 * border
    local cursor = inner_x
    for _, part in ipairs(self.parts) do
        local w = math.floor(inner_w * part.fraction + 0.5)
        w = math.min(w, inner_x + inner_w - cursor)
        if w > 0 then
            if part.style == "hatch" then
                local period, stroke = math.max(4, S(3.5)), math.max(1, S(1.5))
                for row = 0, inner_h - 1 do
                    local start = cursor - ((row) % period)
                    for sx = start, cursor + w, period do
                        local x0 = math.max(sx, cursor)
                        local x1 = math.min(sx + stroke, cursor + w)
                        if x1 > x0 then bb:paintRect(x0, inner_y + row, x1 - x0, 1, BLACK) end
                    end
                end
            else
                bb:paintRect(cursor, inner_y, w, inner_h, part.color)
            end
            cursor = cursor + w
        end
    end
    bb:paintBorder(x, y, self.width, self.height, border, BLACK, r)
end

local function swatch(style)
    local s = S(10)
    -- Colors are Blitbuffer values whose == only accepts other colors, so check the type first.
    if type(style) == "string" and style == "hatch" then
        return StorageBar:new{ width = s + 2 * S(2), height = s + 2 * S(2), parts = { { fraction = 1, style = "hatch" } } }
    end
    return FrameContainer:new{
        bordersize = math.max(1, S(1.5)), color = BLACK, background = style, padding = 0, margin = 0,
        blank(s, s),
    }
end

--- Covers keep the canvas's 1.5 pt outline and small corner radius.
local function cover(path, w, h, title)
    local border = math.max(2, S(1.5))
    local inner
    if path and lfs.attributes(path, "mode") == "file" then
        inner = ImageWidget:new{
            file = path, width = w - 2 * border, height = h - 2 * border,
            scale_factor = nil, stretch_limit_percentage = 25, file_do_cache = true,
        }
    else
        local initial = (title and title:match("[%w]")) or "E"
        inner = CenterContainer:new{
            dimen = Geom:new{ w = w - 2 * border, h = h - 2 * border },
            text(initial:upper(), "heavy", math.max(14, math.floor(h / unit / 4)), { color = DATA }),
        }
    end
    return FrameContainer:new{
        bordersize = border, color = BLACK, background = path and WHITE or Blitbuffer.COLOR_GRAY_E or LIGHT,
        radius = S(4), padding = 0, margin = 0,
        CenterContainer:new{ dimen = Geom:new{ w = w - 2 * border, h = h - 2 * border }, inner },
    }
end

--- A count (or "New") in a black capsule on a cover's corner.
local function badge(n)
    local t = text(tostring(n), "heavy", 12, { color = WHITE })
    return capsule(t, { height = S(24), fill = BLACK, pad = S(n == "New" and 9 or 6), min_width = S(24) })
end

--- The New tag after a chapter's name: arrived this week and not opened yet.
local function new_tag()
    return capsule(text("New", "heavy", 11, { color = WHITE }), { height = S(20), fill = BLACK, pad = S(8) })
end

--- Oldest | Newest: an outlined capsule with the chosen half filled black.
local function segmented(options, chosen, on_pick)
    local h, border = S(34), S(2)
    local group = HorizontalGroup:new{ align = "center" }
    for _, option in ipairs(options) do
        local on = option.id == chosen
        local segment = capsule(text(option.title, "bold", 13, { color = on and WHITE or BLACK }),
            { height = h - 2 * border, fill = on and BLACK or WHITE, pad = S(14), min_width = S(78) })
        if not on then
            local id = option.id
            segment = tap(segment, function() on_pick(id) end)
        end
        table.insert(group, segment)
    end
    return FrameContainer:new{
        bordersize = border, color = BLACK, background = WHITE, radius = math.floor(h / 2), padding = 0, margin = 0,
        group,
    }
end

local ORDER_OPTIONS = { { id = "oldest", title = "Oldest" }, { id = "newest", title = "Newest" } }

--- A row the full width of the page: content on the left, something on the right, vertically centred.
local function row_layout(left, right, height, pad)
    pad = pad or S(18)
    local inner = W - 2 * pad
    local lw = left:getSize().w
    local rw = right and right:getSize().w or 0
    local group = { align = "center", hpx(pad), left, hpx(inner - lw - rw) }
    if right then table.insert(group, right) end
    table.insert(group, hpx(pad))
    local h = math.max(height or 0, left:getSize().h, right and right:getSize().h or 0)
    return LeftContainer:new{ dimen = Geom:new{ w = W, h = h }, HorizontalGroup:new(group) }
end

local function padded(widget, top, bottom, left, right)
    return FrameContainer:new{
        bordersize = 0, padding = 0, margin = 0,
        padding_top = top or 0, padding_bottom = bottom or 0,
        padding_left = left or S(18), padding_right = right or S(18),
        widget,
    }
end

local function show_message(str, timeout)
    UIManager:show(InfoMessage:new{ text = str, timeout = timeout or 3 })
end

--- Runs blocking work (a request to the phone) behind a message, so the Kindle shows why it's waiting.
local function busy(message, work)
    local msg = InfoMessage:new{ text = message, dismissable = false }
    UIManager:show(msg)
    UIManager:forceRePaint()
    local ok, a, b = pcall(work)
    UIManager:close(msg)
    if not ok then
        logger.warn("Exia:", a)
        return nil
    end
    return a, b
end

--- What a request that didn't go through says: the pass for a 402, nothing when the phone just said it forgot this
--- e-reader (that says so itself), and otherwise where to look.
local function phone_unreachable(code)
    if code == 402 then
        return show_message(string.format("Exia on %s needs the pass to send to e-readers.", phone_name()), 4)
    end
    if Api.forgotten_at and os.time() - Api.forgotten_at < 15 then return end
    show_message(string.format("Exia on %s didn’t answer. Open Exia on the phone, on the same Wi-Fi as this %s, then try again.",
        phone_name(), Here.inSentence()), 5)
end

local cache_dir = DataStorage:getDataDir() .. "/cache/exia"

--- Covers for search results and titles not in the library yet, kept in KOReader's cache.
local function remote_cover(path)
    util.makePath(cache_dir)
    local file = cache_dir .. "/" .. sha2.md5(path) .. ".jpg"
    if (lfs.attributes(file, "size") or 0) > 0 then return file, false end
    return file, true
end

local function fetch_cover(path)
    local file, missing = remote_cover(path)
    if not missing then return file end
    local out = io.open(file, "wb")
    if not out then return nil end
    local code = Api:request("GET", path, nil, { sink = require("ltn12").sink.file(out), block = 3, total = 8 })
    if code == 200 and (lfs.attributes(file, "size") or 0) > 0 then return file end
    os.remove(file)
    return nil
end

-- Page -----------------------------------------------------------------------------------------------------------

--- Every Exia screen: a top bar, content, and a footer that pages.
local Page = InputContainer:extend{
    name = "exia_page",
    covers_fullscreen = true,
    title = nil,
    back = true,
    icons = false,
    page = 1,
    pages = 1,
    footer = true,
}

function Page:init()
    metrics()
    self.dimen = Geom:new{ x = 0, y = 0, w = W, h = H }
    self.ges_events.Swipe = { GestureRange:new{ ges = "swipe", range = self.dimen } }
    if Device:hasKeys() then
        self.key_events.Close = { { Device.input.group.Back } }
        self.key_events.NextPage = { { Device.input.group.PgFwd } }
        self.key_events.PrevPage = { { Device.input.group.PgBack } }
    end
    self.listener_id = tostring(self)
    Sync:listen(self.listener_id, function(what) self:onSync(what) end)
    if self.load then self:load() end
    self:render()
    if self.icons then self:watchBattery() end
end

--- Keeps the top bar's battery current: checked every five minutes, and when the cable goes in or out.
function Page:watchBattery()
    self.battery_fn = function()
        self:batteryChanged()
        UIManager:scheduleIn(300, self.battery_fn)
    end
    UIManager:scheduleIn(300, self.battery_fn)
end

function Page:batteryChanged()
    if not self.icons or UI.top() ~= self then return end
    local level, charging = battery_state()
    local key = level and (level .. (charging and "+" or "")) or nil
    if key == self.battery_key then return end
    self:render()
    -- Only the bar redraws, so the e-ink doesn't flash the whole screen for one number.
    UIManager:setDirty(self, function() return "ui", Geom:new{ x = 0, y = 0, w = W, h = self:barHeight() } end)
end

function Page:onCharging() self:batteryChanged() end
function Page:onNotCharging() self:batteryChanged() end

function Page:barHeight() return S(56) + math.max(1, S(2)) end
function Page:footHeight() return self.footer and S(46) or 0 end

--- The connection pill: a filled dot while Exia on the phone answers, a hollow one when it doesn't.
function Page:pill()
    local name
    if not Api:isPaired() then
        name = "Not connected"
    elseif Sync.receiving or Sync.collecting then
        name = "Receiving"
    elseif Sync.connected then
        name = phone_name()
    else
        name = "Not connected"
    end
    local filled = Api:isPaired() and Sync.connected
    local content = HorizontalGroup:new{ align = "center", dot(filled), hspace(6),
        text(name, "bold", 12, { max_width = S(self.icons and 128 or 150) }) }
    local pill = capsule(content, { height = S(28), border = S(2), pad = S(11) })
    return tap(pill, function() self:onPill() end)
end

function Page:onPill()
    if not Api:isPaired() then
        UI.show(UI.Connect:new{ parent = self })
    elseif Sync.locked then
        show_message(string.format("Exia on %s needs the pass to send to e-readers.", phone_name()), 4)
    elseif Sync.connected then
        UI.show(UI.Queue:new{ parent = self })
    else
        NetworkMgr:runWhenConnected(function()
            local found = busy(string.format("Looking for %s", phone_name()), function() return Api:connect() end)
            if found then
                Sync:status()
                self:refresh()
            else
                phone_unreachable()
            end
        end)
    end
end

function Page:bar()
    local h = S(56)
    local pad = S(18)
    local right_items = { align = "center", self:pill() }
    if self.icons then
        table.insert(right_items, tap(CenterContainer:new{ dimen = Geom:new{ w = S(40), h = S(40) }, icon("search", S(22)) },
            function() UI.show(UI.Search:new{ parent = self }) end))
        table.insert(right_items, tap(CenterContainer:new{ dimen = Geom:new{ w = S(40), h = S(40) }, icon("storage", S(22)) },
            function() UI.show(UI.Storage:new{ parent = self }) end))
        table.insert(right_items, tap(CenterContainer:new{ dimen = Geom:new{ w = S(40), h = S(40) }, icon("settings", S(22)) },
            function() UI.show(UI.Settings:new{ parent = self }) end))
        -- The battery, as on the e-reader's own home. A tap on it opens Quick Settings with the rest of the bar.
        local level, charging = battery_state()
        self.battery_key = level and (level .. (charging and "+" or "")) or nil
        if level then
            table.insert(right_items, hspace(4))
            table.insert(right_items, battery_widget(level, charging))
        end
    end
    local right = HorizontalGroup:new(right_items)
    local left
    local room = W - 2 * pad - right:getSize().w - S(14)
    if self.back then
        local back = tap(CenterContainer:new{ dimen = Geom:new{ w = S(40), h = S(40) }, icon("back", S(22)) },
            function() self:close() end)
        left = HorizontalGroup:new{ align = "center", back, hspace(4),
            text(self.title or "", "heavy", 18, { max_width = room - S(44) }) }
    else
        left = HorizontalGroup:new{ align = "center", icon("logo", S(44)), hspace(10), text("Exia", "heavy", 20) }
    end
    local bar = BarTap:new{ row_layout(left, right, h, pad), callback = function() self:openQuick() end }
    return VerticalGroup:new{ align = "left", bar, rule() }
end

--- Light, warmth, Wi-Fi and Dark Mode: KOReader keeps them in menus that Exia's screens cover.
function Page:openQuick()
    UIManager:show(UI.QuickSettings:new{ page = self }, "ui")
end

function Page:footerWidget()
    local h = S(46)
    local arrows = function(name, step)
        return tap(CenterContainer:new{ dimen = Geom:new{ w = S(56), h = h - S(2) }, icon(name, S(22)) },
            function() self:turn(step) end)
    end
    local label_text = string.format("%d of %d", self.page, math.max(1, self.pages))
    local mid = CenterContainer:new{ dimen = Geom:new{ w = W - 2 * S(56) - 2 * S(4), h = h - S(2) }, text(label_text, "bold", 13) }
    local row = HorizontalGroup:new{ align = "center", hspace(4), arrows("back", -1), mid, arrows("next", 1), hspace(4) }
    local widget = VerticalGroup:new{ align = "left", rule(), row }
    widget.overlap_offset = { 0, H - h }
    return widget
end

function Page:render()
    metrics()
    self.overlays = {}
    local content_h = H - self:barHeight() - self:footHeight()
    local main = VerticalGroup:new{ align = "left" }
    table.insert(main, self:bar())
    -- A screen that fails to lay out shows a short note instead of closing KOReader.
    local ok, body = xpcall(function() return self:build(content_h) end, debug.traceback)
    if not ok then
        logger.err("Exia: couldn't show", self.name, body)
        self.pages = 1
        body = { CenterContainer:new{ dimen = Geom:new{ w = W, h = math.floor(content_h / 2) },
            text("Something went wrong in Exia", "heavy", 18) } }
    end
    for _, widget in ipairs(body or {}) do table.insert(main, widget) end
    local layers = { dimen = Geom:new{ w = W, h = H }, allow_mirroring = false, main }
    for _, widget in ipairs(self.overlays) do table.insert(layers, widget) end
    if self.footer then table.insert(layers, self:footerWidget()) end
    self[1] = FrameContainer:new{
        bordersize = 0, padding = 0, margin = 0, background = WHITE, width = W, height = H,
        OverlapGroup:new(layers),
    }
end

function Page:refresh(mode)
    self:render()
    UIManager:setDirty(self, mode or "ui")
end

--- Pages count from the content each screen lays out; turning redraws without a flash.
function Page:turn(step)
    local target = math.max(1, math.min(self.pages, self.page + step))
    if target == self.page then return end
    self.page = target
    UI.navigations = UI.navigations + 1
    self:refresh(UI.navigations % 8 == 0 and "flashui" or "ui")
end

function Page:onSwipe(_, ges)
    if ges.direction == "west" then
        self:turn(1)
        return true
    elseif ges.direction == "east" then
        self:turn(-1)
        return true
    elseif ges.direction == "south" and ges.pos and ges.pos.y <= self:barHeight() + S(40) then
        -- Down from the top, as on the e-reader's own home.
        self:openQuick()
        return true
    end
end

function Page:onNextPage() self:turn(1) return true end
function Page:onPrevPage() self:turn(-1) return true end

function Page:onClose()
    self:close()
    return true
end

function Page:close()
    UI.close(self)
end

function Page:onCloseWidget()
    Sync:unlisten(self.listener_id)
    if self.battery_fn then UIManager:unschedule(self.battery_fn) end
    if self.stopTimers then self:stopTimers() end
end

function Page:onSync(what)
    if what == "connection" or what == "done" or what == "received" or what == "progress" or what == "tracking" then
        if what ~= "connection" and what ~= "tracking" then
            -- A chapter landed: read the library again, and let the screen pick up what it shows from it.
            Library:scanIfStale(0)
            if self.load then self:load() end
        end
        if UI.top() == self then self:refresh() else self.stale = true end
    end
end

--- Called when a screen above closes, so counts and covers are current.
function Page:reload()
    if self.load then self:load() end
    self:render()
    UIManager:setDirty(self, "ui")
end

-- Navigation -----------------------------------------------------------------------------------------------------

function UI.top() return UI.stack[#UI.stack] end

function UI.show(page)
    table.insert(UI.stack, page)
    UI.navigations = UI.navigations + 1
    UIManager:show(page, UI.navigations % 8 == 0 and "flashui" or "ui")
end

function UI.close(page)
    for i = #UI.stack, 1, -1 do
        if UI.stack[i] == page then table.remove(UI.stack, i) break end
    end
    UIManager:close(page, "ui")
    local top = UI.top()
    if top and page.parent == top then top:reload() end
    if #UI.stack == 0 then Sync:stop() end
end

function UI.closeAll()
    for i = #UI.stack, 1, -1 do
        local page = UI.stack[i]
        UI.stack[i] = nil
        UIManager:close(page)
    end
    Sync:stop()
end

function UI.isOpen() return #UI.stack > 0 end

--- Exia's home, or the screen already on top.
function UI.home()
    if UI.isOpen() then return end
    Library:scan()
    UI.show(UI.Home:new{})
    Sync:start()
end

function UI.openChapter(entry)
    if UI.controller then UI.controller:openChapter(entry) end
end

function UI.askAddress(page, after)
    local dialog
    local current = Api:get("host") and (Api:get("host") .. ":" .. tostring(Api:get("port", Api.port))) or ""
    dialog = InputDialog:new{
        title = "Phone Address",
        input = current,
        input_hint = "192.168.1.20:47731",
        input_type = "string",
        buttons = { {
            { text = "Cancel", id = "close", callback = function() UIManager:close(dialog) end },
            {
                text = "Connect",
                is_enter_default = true,
                callback = function()
                    local value = dialog:getInputText()
                    UIManager:close(dialog)
                    if not Api:useAddress(value) then return show_message("That address doesn’t look right.") end
                    NetworkMgr:runWhenConnected(function()
                        local found = busy("Connecting", function() return Api:connect() end)
                        if not found then return phone_unreachable() end
                        if after then after() else page:refresh() end
                    end)
                end,
            },
        } },
    }
    UIManager:show(dialog)
    dialog:onShowKeyboard()
end

-- Home -----------------------------------------------------------------------------------------------------------

local Home = Page:extend{ name = "exia_home", back = false, icons = true }
UI.Home = Home

function Home:load()
    self.series = Library:scanIfStale(5)
    self.books = KindleBooks:list(30)
end

function Home:build(content_h)
    local pad = S(18)
    local body = {}
    local used = 0
    local function add(widget)
        table.insert(body, widget)
        used = used + widget:getSize().h
    end
    local series = self.series or {}
    local books = self.books or {}
    local grid = UI.gridMetrics()
    if Sync.locked then
        -- The phone answered, but Exia there has no pass: say where to get one. Chapters already here stay readable.
        local inner = W - 2 * pad
        local note = VerticalGroup:new{
            align = "left",
            TextBoxWidget:new{ text = "Sending to e-readers comes with an Exia pass", face = face("heavy", 20), width = inner },
            vspace(8),
            TextBoxWidget:new{ text = string.format("Get one in Exia on %s: Settings › E-Readers.", phone_name()),
                               face = face("regular", 16), width = inner },
            vspace(14),
            secondary("Check Again", function()
                busy("Checking", function() return Sync:status(true) end)
                self:refresh()
            end),
        }
        add(padded(note, S(#series == 0 and #books == 0 and 120 or 18), S(18)))
        add(rule())
        if #series == 0 then
            if #books > 0 then
                add(vspace(14))
                add(UI.bookShelf(self, books, grid))
            end
            self.pages = 1
            return body
        end
    end
    if #series == 0 then
        add(vspace(#books > 0 and 60 or 120))
        add(CenterContainer:new{ dimen = Geom:new{ w = W, h = S(40) }, text("Your Exia library is empty", "heavy", 20) })
        add(vspace(18))
        local action = Api:isPaired()
            and primary("Search", function() UI.show(UI.Search:new{ parent = self }) end)
            or primary("Pair with iPhone", function() UI.show(UI.Connect:new{ parent = self }) end)
        add(CenterContainer:new{ dimen = Geom:new{ w = W, h = action:getSize().h }, action })
        if #books > 0 then
            add(vspace(60))
            add(rule())
            add(vspace(14))
            add(UI.bookShelf(self, books, grid))
        end
        self.pages = 1
        return body
    end

    local continue_entry, continue_group = Library:continueEntry()
    local continue_block
    if continue_entry then
        local p = continue_entry.progress
        local pages = (p and p.pages) or continue_entry.pages or 0
        local page = (p and not p.finished and p.page) or 0
        local line = continue_entry.label or short_chapter(continue_entry)
        if pages > 0 and page > 0 then line = string.format("%s · Page %d of %d", line, page, pages) end
        local read = primary("Read", function() UI.openChapter(continue_entry) end)
        local text_w = W - 2 * pad - S(60) - S(14) - S(14) - read:getSize().w
        local column = VerticalGroup:new{
            align = "left",
            text(continue_group.title, "heavy", 18, { max_width = text_w }),
            vspace(6),
            data(line, { max_width = text_w }),
            vspace(6),
            track(text_w, S(6), pages > 0 and page / pages or 0),
        }
        local row = HorizontalGroup:new{
            align = "center",
            cover(continue_entry.cover_path or continue_group.cover_path, S(60), S(88), continue_group.title),
            hspace(14), column, hspace(14), read,
        }
        continue_block = VerticalGroup:new{
            align = "left",
            padded(label("Continue"), 0, 0),
            vspace(10),
            tap(padded(row, 0, S(14)), function() UI.openChapter(continue_entry) end),
            rule(),
            vspace(10),
        }
    end

    add(vspace(14))
    local continue_h = continue_block and continue_block:getSize().h or 0
    local chapters = Library:chapterCount()
    local library_label = row_layout(label("Library"), data(string.format("%s · %s", plural(#series, "series", "series"),
        plural(chapters, "chapter", "chapters"))), S(18), pad)
    -- Heights of the parts above the grid, the same on every page (Continue is on page 1 only).
    used = used + library_label:getSize().h + S(10)

    -- The grid fills what's left: four covers across on a 6" Kindle, more rows on taller screens. Page 1 makes
    -- room for Continue; later pages fit more. The Kindle Books shelf follows the last row, on a page of its own
    -- when it doesn't fit under it.
    local cols, cell_w, cell_h_cover, gap_x, gap_y, cell_h = grid.cols, grid.cell_w, grid.cover_h, grid.gap_x, grid.gap_y, grid.cell_h
    local function rows_for(height) return math.max(1, math.floor((height - S(6) + gap_y) / (cell_h + gap_y))) end
    local later_page = cols * rows_for(content_h - used)
    local first_page = cols * rows_for(content_h - used - continue_h)
    local library_pages = #series <= first_page and 1 or 1 + math.ceil((#series - first_page) / later_page)
    local function range(page)
        local from = page == 1 and 1 or (first_page + (page - 2) * later_page + 1)
        local to = math.min(#series, page == 1 and first_page or (from + later_page - 1))
        return from, to
    end
    self.pages = library_pages
    local shelf, shelf_page
    if #books > 0 then
        shelf = UI.bookShelf(self, books, grid)
        local from, to = range(library_pages)
        local rows = math.ceil((to - from + 1) / cols)
        local taken = used + (library_pages == 1 and continue_h or 0) + rows * (cell_h + gap_y) + S(14) + math.max(1, S(2)) + S(14)
        if content_h - taken >= shelf:getSize().h then
            shelf_page = library_pages
        else
            shelf_page = library_pages + 1
            self.pages = shelf_page
        end
    end
    self.page = math.min(self.page, self.pages)

    if continue_block and self.page == 1 then add(continue_block) end
    if self.page <= library_pages then
        add(library_label)
        add(vspace(10))
        local from, to = range(self.page)
        add(padded(UI.coverGrid(series, from, to, grid, function(group)
            local art = cover(group.cover_path, cell_w, cell_h_cover, group.title)
            local art_widget = art
            if (group.new or 0) > 0 or ((group.unread or 0) > 0 and group.read > 0) then
                local mark = badge((group.new or 0) > 0 and "New" or group.unread)
                mark.overlap_offset = { cell_w - mark:getSize().w - S(6), S(6) }
                art_widget = OverlapGroup:new{ dimen = Geom:new{ w = cell_w, h = cell_h_cover }, allow_mirroring = false, art, mark }
            end
            local cell = VerticalGroup:new{
                align = "left",
                art_widget,
                vspace(6),
                text(group.title, "bold", 13, { max_width = cell_w }),
                vspace(2),
                data(string.format("%d ch", #group.chapters)),
            }
            return tap(cell,
                function() UI.show(UI.Series:new{ parent = self, item = group.item }) end,
                function() UI.seriesMenu(self, group) end)
        end), 0, 0))
    end
    if shelf and self.page == shelf_page then
        if self.page <= library_pages then
            add(vspace(14))
            add(rule())
        end
        add(vspace(14))
        add(shelf)
    end
    return body
end

-- Kindle Books ---------------------------------------------------------------------------------------------------

--- Cover grid sizes for this screen: four across on a 6" Kindle.
function UI.gridMetrics()
    local pad = S(18)
    local g = { cell_w = S(113), cover_h = S(160), gap_x = S(16), gap_y = S(10) }
    g.cols = math.max(1, math.floor((W - 2 * pad + g.gap_x) / (g.cell_w + g.gap_x)))
    local sample = VerticalGroup:new{ align = "left", blank(g.cell_w, g.cover_h), vspace(6), text("Ag", "bold", 13), vspace(2), data("38 ch") }
    g.cell_h = sample:getSize().h
    return g
end

--- Rows of cells from items[from..to], `g.cols` across.
function UI.coverGrid(items, from, to, g, make_cell)
    local grid = VerticalGroup:new{ align = "left" }
    local current_row
    local in_row = 0
    for i = from, to do
        if in_row == 0 then
            current_row = HorizontalGroup:new{ align = "top" }
        else
            table.insert(current_row, hpx(g.gap_x))
        end
        table.insert(current_row, make_cell(items[i]))
        in_row = in_row + 1
        if in_row == g.cols or i == to then
            table.insert(grid, current_row)
            if i ~= to then table.insert(grid, VerticalSpan:new{ width = g.gap_y }) end
            in_row = 0
        end
    end
    return grid
end

--- How far KOReader got in one of the Kindle's books: "42%", "Read", or nil before it's opened. The second value is
--- false when it has never been opened.
local function book_progress(path)
    local ok, DocSettings = pcall(require, "docsettings")
    if not ok or not DocSettings.hasSidecarFile then return nil, true end
    if not DocSettings:hasSidecarFile(path) then return nil, false end
    local settings = DocSettings:open(path)
    local summary = settings:readSetting("summary")
    if type(summary) == "table" and summary.status == "complete" then return "Read" end
    local percent = tonumber(settings:readSetting("percent_finished"))
    if percent and percent > 0 then return string.format("%d%%", math.max(1, math.floor(percent * 100 + 0.5))) end
    return nil
end

function UI.bookCell(book, g)
    local ok, progress, opened = pcall(book_progress, book.path)
    local line = (ok and progress) and (book.format .. " · " .. progress) or book.format
    local art = cover(book.cover_path, g.cell_w, g.cover_h, book.title)
    if ok and opened == false and (book.modification or 0) > os.time() - Library.NEW_FOR then
        -- New: put on the e-reader this week and never opened.
        local mark = badge("New")
        mark.overlap_offset = { g.cell_w - mark:getSize().w - S(6), S(6) }
        art = OverlapGroup:new{ dimen = Geom:new{ w = g.cell_w, h = g.cover_h }, allow_mirroring = false, art, mark }
    end
    local cell = VerticalGroup:new{
        align = "left",
        art,
        vspace(6),
        text(book.title, "bold", 13, { max_width = g.cell_w }),
        vspace(2),
        data(line, { max_width = g.cell_w }),
    }
    return tap(cell, function() UI.openBook(book.path) end)
end

--- Where these books come from: the e-reader's own library, not Exia.
function UI.kindleBooksInfo()
    local device, family = Here.inSentence(), Here.family()
    local store = ({ kindle = "most from the Kindle Store", kobo = "most from the Kobo Store",
                     pocketbook = "ones with Adobe DRM" })[family] or "ones with DRM"
    UIManager:show(InfoMessage:new{
        text = string.format("These books are from your %s's own library, not from Exia. They open in KOReader and "
            .. "remember your page on this %s. Books that open only in the %s's own reader, like %s, aren't shown.",
            device, device, device, store),
    })
end

--- "KINDLE BOOKS ⓘ" (or Kobo...) on the left, the count (and See All when there are more) on the right.
local function books_header(page, count, see_all, sort)
    local info = tap(CenterContainer:new{ dimen = Geom:new{ w = S(36), h = S(36) }, icon("info", S(20)) },
        function() UI.kindleBooksInfo() end)
    local left = HorizontalGroup:new{ align = "center", label(Here.booksTitle()), hspace(2), info }
    local right = HorizontalGroup:new{ align = "center", data(plural(count, "book", "books")) }
    if sort then
        table.insert(right, hspace(14))
        table.insert(right, sort)
    end
    if see_all then
        table.insert(right, hspace(14))
        table.insert(right, tap(text("See All", "bold", 14), function() UI.show(UI.KindleBooks:new{ parent = page }) end))
    end
    return row_layout(left, right, S(36), S(18))
end

--- One row of the Kindle's own books under Exia's library.
function UI.bookShelf(page, books, g)
    local shown = math.min(#books, g.cols)
    return VerticalGroup:new{
        align = "left",
        books_header(page, #books, #books > shown),
        vspace(8),
        padded(UI.coverGrid(books, 1, shown, g, function(book) return UI.bookCell(book, g) end), 0, 0),
    }
end

function UI.openBook(path)
    if UI.controller then UI.controller:openBook(path) end
end

local KindleBooksPage = Page:extend{ name = "exia_kindle_books", title = Here.booksTitle() }
UI.KindleBooks = KindleBooksPage

function KindleBooksPage:load()
    self.books = KindleBooks:list(30)
end

function KindleBooksPage:build(content_h)
    -- Newest first (the date each book was put on the e-reader) unless Oldest is picked.
    local order = Api:get("books_order", "newest")
    local books = self.books or {}
    if order == "oldest" then books = in_order(books, "newest") end -- the list comes newest first; this turns it round
    local g = UI.gridMetrics()
    local sort = segmented(ORDER_OPTIONS, order, function(id)
        Api:set("books_order", id)
        self.page = 1
        self:refresh("ui")
    end)
    local body = { vspace(8), books_header(self, #books, false, sort), vspace(10) }
    local used = 0
    for _, widget in ipairs(body) do used = used + widget:getSize().h end
    local rows = math.max(1, math.floor((content_h - used - S(6) + g.gap_y) / (g.cell_h + g.gap_y)))
    local per_page = rows * g.cols
    self.pages = math.max(1, math.ceil(#books / per_page))
    self.page = math.min(self.page, self.pages)
    local from = (self.page - 1) * per_page + 1
    local to = math.min(#books, from + per_page - 1)
    if to >= from then
        table.insert(body, padded(UI.coverGrid(books, from, to, g, function(book) return UI.bookCell(book, g) end), 0, 0))
    end
    return body
end

function UI.seriesMenu(page, group)
    local dialog
    local read = Library:readChapters(group)
    local buttons = {}
    if Api:isPaired() then
        table.insert(buttons, { {
            text = "Get Chapters",
            callback = function()
                UIManager:close(dialog)
                UI.getChapters(page, group.item, group.title, group.cover_path)
            end,
        } })
    end
    if #read > 0 then
        table.insert(buttons, { {
            text = string.format("Delete Read (%d)", #read),
            callback = function()
                UIManager:close(dialog)
                Library:deleteChapters(read)
                page:reload()
            end,
        } })
    end
    table.insert(buttons, { {
        text = "Delete from " .. Here.noun(),
        callback = function()
            UIManager:close(dialog)
            UIManager:show(ConfirmBox:new{
                text = string.format("Delete %s from this %s? %s · %s", group.title, Here.inSentence(),
                    plural(#group.chapters, "chapter", "chapters"), size_text(group.bytes)),
                ok_text = "Delete",
                ok_callback = function()
                    Library:deleteChapters(group.chapters)
                    if page.item == group.item then page:close() else page:reload() end
                end,
            })
        end,
    } })
    dialog = ButtonDialog:new{ title = group.title, buttons = buttons }
    UIManager:show(dialog)
end

-- Series ---------------------------------------------------------------------------------------------------------

-- Tracking -------------------------------------------------------------------------------------------------------

--- A title's AniList, MyAnimeList and Kitsu lists: status, chapter and score. They're kept on the e-reader
--- (exia_tracking.lua), so the page opens at once and changes work with the phone away; Exia on the phone gets the
--- changes when it answers, and says where the title stands on each list.
local Tracking = Page:extend{ name = "exia_tracking", title = "Tracking", footer = false }
UI.Tracking = Tracking

function UI.openTracking(parent, group)
    UI.show(Tracking:new{ parent = parent, item = group.item, group = group })
end

function Tracking:init()
    self.read = TrackStore.lastRead(self.group)
    self.adding = {}
    Page.init(self)
    -- Fresh from the phone when it's there: changes waiting here go first, then where the title stands now.
    if Api:isPaired() and Sync.connected and not Sync.locked then
        self.tries = 0
        self.fetch_fn = function() self:fetch() end
        UIManager:scheduleIn(0.3, self.fetch_fn)
    end
end

function Tracking:fetch()
    if TrackStore:hasWaiting() then TrackStore:flush() end
    local phase = TrackStore:fetch(self.item, self.read)
    self.tries = self.tries + 1
    -- The phone answers "loading" while it looks the title up on each service; ask again shortly.
    if phase == "loading" and self.tries < 5 then UIManager:scheduleIn(2, self.fetch_fn) end
    if phase and UI.top() == self then self:refresh() end
end

--- Saves a change here and shows it right away; it goes to the phone a moment after the last tap (tapping plus five
--- times sends once), or whenever the phone answers again.
function Tracking:edit(change)
    TrackStore:edit(self.item, change, self.read)
    self:refresh()
    UIManager:unschedule(self.send_fn)
    self.send_fn = self.send_fn or function() self:send() end
    UIManager:scheduleIn(0.9, self.send_fn)
end

function Tracking:send()
    if not (Api:isPaired() and Sync.connected and not Sync.locked) then return end
    if TrackStore:flush() and UI.top() == self then self:refresh() end
end

function Tracking:stopTimers()
    if self.fetch_fn then UIManager:unschedule(self.fetch_fn) end
    if self.send_fn then
        UIManager:unschedule(self.send_fn)
        -- Leaving the page sends what's waiting, when the phone is there; otherwise it goes with the next check-in.
        if TrackStore:hasWaiting() then pcall(function() self:send() end) end
    end
end

function Tracking:build(content_h)
    local pad = S(18)
    local info = TrackStore:view(self.item, self.read)
    local body = {}
    local function add(widget) table.insert(body, widget) end
    local function message(str)
        add(vspace(40))
        add(padded(TextBoxWidget:new{ text = str, face = face("heavy", 18), width = W - 2 * pad, alignment = "center" }, 0, 0))
    end
    self.pages = 1

    if info.signedIn == false then
        message(string.format("Sign in to AniList or MyAnimeList in Exia on %s, under Settings › Tracking.", phone_name()))
        return body
    end
    -- Changes still to go to the phone, at the foot of the page.
    local function waiting()
        if not info.waiting then return end
        add(vspace(18))
        add(padded(TextBoxWidget:new{ text = string.format("Saved here. Goes to your lists when %s answers.", phone_name()),
            face = face("semibold", 14), fgcolor = DATA, width = W - 2 * pad }, 0, 0))
    end

    local states = {
        listed = "On your list", notListed = "Not on your list", expired = "Sign in again on " .. phone_name(),
        noMatch = "Not found", unreachable = "Didn't answer", loading = "Checking",
    }

    if not info.tracking then
        if #(info.services or {}) > 0 then add(padded(label("Add to"), S(16), S(6))) else add(vspace(16)) end
        for _, service in ipairs(info.services or {}) do
            local addable = service.state == "notListed"
            if addable and self.adding[service.id] == nil then self.adding[service.id] = true end
            local right
            if addable then
                local on = self.adding[service.id]
                right = FrameContainer:new{
                    bordersize = math.max(2, S(2)), color = BLACK, background = on and BLACK or WHITE, radius = S(12),
                    padding = 0, margin = 0,
                    CenterContainer:new{ dimen = Geom:new{ w = S(20), h = S(20) }, on and icon("check", S(14)) or blank(1, 1) },
                }
            else
                right = data(states[service.state] or service.state, { size = 14 })
            end
            local row = row_layout(text(service.name, "semibold", 17), right, S(52), pad)
            add(addable and tap(row, function()
                self.adding[service.id] = not self.adding[service.id]
                self:refresh()
            end) or row)
            add(padded(rule(W - 2 * pad, 1), 0, 0))
        end
        local chosen, offered = {}, 0
        for _, service in ipairs(info.services or {}) do
            if service.state == "notListed" then
                offered = offered + 1
                if self.adding[service.id] then table.insert(chosen, service.id) end
            end
        end
        -- With no list of services yet (the phone never answered), it goes to every list signed in on the phone.
        local can_start = offered == 0 or #chosen > 0
        add(vspace(24))
        add(CenterContainer:new{ dimen = Geom:new{ w = W, h = S(48) }, primary("Start Tracking", can_start and function()
            self:edit({ start = true, services = offered > 0 and chosen or nil, progress = self.read > 0 and self.read or nil })
        end or nil, { width = W - 2 * pad, height = S(48), disabled = not can_start }) })
        if offered == 0 and #(info.services or {}) == 0 then
            add(vspace(14))
            add(padded(TextBoxWidget:new{ text = string.format("Adds it to every list signed in on %s.", phone_name()),
                face = face("semibold", 14), fgcolor = DATA, width = W - 2 * pad, alignment = "center" }, 0, 0))
        end
        waiting()
        return body
    end

    -- Status: six capsules, two rows of three.
    add(padded(label("Status"), S(16), S(8)))
    local gap = S(10)
    local cell_w = math.floor((W - 2 * pad - 2 * gap) / 3)
    local grid = VerticalGroup:new{ align = "left" }
    local row
    for i, status in ipairs(info.statuses or {}) do
        if (i - 1) % 3 == 0 then
            if row then table.insert(grid, row) table.insert(grid, vspace(10)) end
            row = HorizontalGroup:new{ align = "center" }
        else
            table.insert(row, hpx(gap))
        end
        local chosen = status.id == info.status
        local make = chosen and primary or secondary
        table.insert(row, make(status.title, function() self:edit({ status = status.id }) end,
            { width = cell_w, height = S(40), size = 13, pad = S(6) }))
    end
    if row then table.insert(grid, row) end
    add(padded(grid, 0, 0))

    -- Chapter: minus, the chapter and total, plus.
    add(padded(label("Chapter"), S(20), S(8)))
    local progress = tonumber(info.progress) or 0
    local total = tonumber(info.total) or 0
    local function step(name, delta)
        local button = capsule(icon(name, S(22)), { height = S(48), border = S(2), min_width = S(64) })
        return tap(button, function() self:edit({ progress = math.max(0, progress + delta) }) end)
    end
    local count = total > 0 and string.format("%d of %d", progress, total) or tostring(progress)
    local middle_w = W - 2 * pad - 2 * S(64)
    add(padded(HorizontalGroup:new{ align = "center", step("minus", -1),
        CenterContainer:new{ dimen = Geom:new{ w = middle_w, h = S(48) }, text(count, "heavy", 22) },
        step("plus", 1) }, 0, 0))

    -- Score: ten squares; the chosen one is filled, and tapping it again clears the score.
    add(padded(label("Score"), S(20), S(8)))
    local score = math.floor((tonumber(info.score) or 0) + 0.5)
    local sgap = S(6)
    local square = math.floor((W - 2 * pad - 9 * sgap) / 10)
    local scores = HorizontalGroup:new{ align = "center" }
    for n = 1, 10 do
        if n > 1 then table.insert(scores, hpx(sgap)) end
        local on = n == score
        local box = FrameContainer:new{
            bordersize = math.max(2, S(2)), color = BLACK, background = on and BLACK or WHITE, radius = S(8),
            padding = 0, margin = 0,
            CenterContainer:new{ dimen = Geom:new{ w = square - 2 * math.max(2, S(2)), h = square - 2 * math.max(2, S(2)) },
                text(tostring(n), "bold", 15, { color = on and WHITE or BLACK }) },
        }
        table.insert(scores, tap(box, function() self:edit({ score = on and 0 or n }) end))
    end
    add(padded(scores, 0, 0))

    -- Lists: where the changes go, as the phone last said.
    if info.known and #(info.services or {}) > 0 then
        add(padded(label("Lists"), S(20), S(2)))
        for _, service in ipairs(info.services) do
            add(row_layout(text(service.name, "semibold", 17), data(states[service.state] or service.state, { size = 14 }), S(46), pad))
            add(padded(rule(W - 2 * pad, 1), 0, 0))
        end
    end
    waiting()
    return body
end

local Series = Page:extend{ name = "exia_series" }
UI.Series = Series

function Series:load()
    Library:scanIfStale(5)
    self.group = nil
    for _, group in ipairs(Library.series) do
        if group.item == self.item then self.group = group break end
    end
    self.title = self.group and self.group.title or ""
end

function Series:build(content_h)
    local pad = S(18)
    local group = self.group
    if not group then
        self.pages = 1
        return { vspace(40), CenterContainer:new{ dimen = Geom:new{ w = W, h = S(30) }, text("Deleted from this " .. Here.inSentence(), "heavy", 18) } }
    end
    local body, used = {}, 0
    local function add(widget)
        table.insert(body, widget)
        used = used + widget:getSize().h
    end

    local cover_w, cover_h = S(128), S(190)
    local text_w = W - 2 * pad - cover_w - S(18)
    local title = TextBoxWidget:new{ text = group.title, face = face("heavy", 22), width = text_w, line_height = 0.1 }
    if title:getSize().h > S(84) then
        title:free()
        title = TextBoxWidget:new{ text = group.title, face = face("heavy", 22), width = text_w, line_height = 0.1,
                                   height = S(84), height_overflow_show_ellipsis = true }
    end
    local next_entry = group.next
    local buttons = { align = "center" }
    if next_entry then
        table.insert(buttons, primary("Read " .. short_chapter(next_entry), function() UI.openChapter(next_entry) end))
    end
    if Api:isPaired() then
        if #buttons >= 1 then table.insert(buttons, hspace(10)) end
        table.insert(buttons, secondary("Get Chapters", function()
            UI.getChapters(self, group.item, group.title, group.cover_path)
        end))
    end
    local info = VerticalGroup:new{ align = "left", title, vspace(8) }
    if group.author and group.author ~= "" then
        table.insert(info, data(group.author, { max_width = text_w }))
        table.insert(info, vspace(4))
    end
    table.insert(info, data(string.format("%s · %s · %d unread", plural(#group.chapters, "chapter", "chapters"),
        size_text(group.bytes), group.unread), { max_width = text_w }))
    local info_h = info:getSize().h
    local button_row = HorizontalGroup:new(buttons)
    local column = VerticalGroup:new{
        align = "left", info,
        VerticalSpan:new{ width = math.max(S(10), cover_h - info_h - button_row:getSize().h) },
        button_row,
    }
    add(padded(HorizontalGroup:new{ align = "top", cover(group.cover_path, cover_w, cover_h, group.title), hspace(18), column },
        S(16), S(16)))
    add(rule())
    if Api:isPaired() then
        -- Tracking: where the title stands on AniList and MyAnimeList, from the last visit to its Tracking page.
        local summary = TrackStore:summary(group.item, TrackStore.lastRead(group))
        local right = HorizontalGroup:new{ align = "center" }
        if summary then
            table.insert(right, data(summary, { size = 14, max_width = W - 2 * pad - S(140) }))
            table.insert(right, hspace(8))
        end
        table.insert(right, icon("next", S(18)))
        add(tap(row_layout(text("Tracking", "semibold", 17), right, S(50), pad), function() UI.openTracking(self, group) end))
        add(rule(W, 1.5))
    end

    -- CHAPTERS, with Oldest | Newest on the right.
    local order = UI.chapterOrder()
    local chapters = in_order(group.chapters, order)
    add(row_layout(label("Chapters"), segmented(ORDER_OPTIONS, order, function(id)
        Api:set("chapter_order", id)
        self.page = 1
        self:refresh("ui")
    end), S(46), pad))
    add(rule(W, 1.5))

    local row_h = S(56)
    local rule_h = math.max(1, S(1.5))
    local per_page = math.max(1, math.floor((content_h - used) / (row_h + rule_h)))
    self.pages = math.max(1, math.ceil(#chapters / per_page))
    if not self.page_set and next_entry then
        -- Open on the page with the chapter you're up to.
        for i, chapter in ipairs(chapters) do
            if chapter == next_entry then self.page = math.ceil(i / per_page) break end
        end
        self.page_set = true
    end
    self.page = math.min(self.page, self.pages)
    for i = (self.page - 1) * per_page + 1, math.min(#chapters, self.page * per_page) do
        local chapter = chapters[i]
        local p = chapter.progress
        local state = (p and p.finished) and "read" or ((p and (p.page or 0) > 0) and "now" or "new")
        local right
        if state == "now" then
            right = data(string.format("p. %d / %d", p.page, p.pages))
        else
            right = data(size_text(chapter.bytes))
        end
        local name = chapter.label or short_chapter(chapter)
        if chapter.title and chapter.title ~= "" and not tostring(name):find(chapter.title, 1, true) then
            name = name .. " · " .. chapter.title
        end
        local left_w = W - 2 * pad - S(22) - S(12) - right:getSize().w - S(12)
        local tag = chapter.new and new_tag() or nil
        local name_w = left_w - (tag and (tag:getSize().w + S(8)) or 0)
        local mark = Mark:new{ size = S(22), state = state }
        if state == "read" then
            -- A white check on the filled disc, as on the canvas.
            local check = icon("check", S(14))
            check.overlap_offset = { math.floor((S(22) - S(14)) / 2), math.floor((S(22) - S(14)) / 2) }
            mark = OverlapGroup:new{ dimen = Geom:new{ w = S(22), h = S(22) }, allow_mirroring = false, mark, check }
        end
        local name_line = HorizontalGroup:new{ align = "center", text(name, "semibold", 15, { max_width = name_w }) }
        if tag then
            table.insert(name_line, hspace(8))
            table.insert(name_line, tag)
        end
        local lines = VerticalGroup:new{ align = "left", name_line }
        local dates = chapter_dates(chapter, true)
        if dates then
            table.insert(lines, vspace(4))
            table.insert(lines, data(dates, { max_width = left_w }))
        end
        local left = HorizontalGroup:new{ align = "center", mark, hspace(12), lines }
        table.insert(body, tap(row_layout(left, right, row_h, pad),
            function() UI.openChapter(chapter) end,
            function() UI.chapterMenu(self, chapter) end))
        table.insert(body, rule(W, 1.5))
    end
    return body
end

function UI.chapterMenu(page, chapter)
    local dialog
    local read = chapter.progress and chapter.progress.finished
    dialog = ButtonDialog:new{
        title = chapter.label,
        buttons = {
            { {
                text = read and "Mark Unread" or "Mark Read",
                callback = function()
                    UIManager:close(dialog)
                    Library:setFinished(chapter, not read)
                    Library:scan()
                    page:reload()
                end,
            } },
            { {
                text = "Delete from " .. Here.noun(),
                callback = function()
                    UIManager:close(dialog)
                    Library:deleteChapters({ chapter })
                    page:reload()
                end,
            } },
        },
    }
    UIManager:show(dialog)
end

-- Search ---------------------------------------------------------------------------------------------------------

local Search = Page:extend{ name = "exia_search", title = "Search" }
UI.Search = Search

function Search:init()
    self.results = self.results or {}
    Page.init(self)
    if not self.query then
        UIManager:nextTick(function() self:ask() end)
    end
end

function Search:ask()
    local dialog
    dialog = InputDialog:new{
        title = "Search",
        input = self.query or "",
        input_hint = "Title",
        buttons = { {
            { text = "Cancel", id = "close", callback = function()
                UIManager:close(dialog)
                if not self.query then self:close() end
            end },
            {
                text = "Search",
                is_enter_default = true,
                callback = function()
                    local query = util.trim(dialog:getInputText() or "")
                    UIManager:close(dialog)
                    if query ~= "" then self:run(query) elseif not self.query then self:close() end
                end,
            },
        } },
    }
    UIManager:show(dialog)
    dialog:onShowKeyboard()
end

function Search:run(query)
    self.query = query
    NetworkMgr:runWhenConnected(function()
        local code, list = busy(string.format("Searching on %s", phone_name()), function()
            return Api:request("GET", "/search?q=" .. socket_url.escape(query), nil, { block = 20, total = 45 })
        end)
        if code ~= 200 or type(list) ~= "table" then return phone_unreachable(code) end
        self.results = list
        self.page = 1
        self:refresh()
        self:loadCovers()
    end)
end

--- Covers for the page on screen, after it's drawn, so results show at once.
function Search:loadCovers()
    local missing = {}
    for i = self.first or 1, self.last or 0 do
        local result = self.results[i]
        if result and not result.cover_file then
            local file, need = remote_cover("/cover?item=" .. socket_url.escape(result.item))
            if need then table.insert(missing, result) else result.cover_file = file end
        end
    end
    if #missing == 0 then return self:refresh("ui") end
    UIManager:nextTick(function()
        for _, result in ipairs(missing) do
            result.cover_file = fetch_cover("/cover?item=" .. socket_url.escape(result.item))
        end
        if UI.top() == self then self:refresh("ui") end
    end)
end

function Search:turn(step)
    Page.turn(self, step)
    self:loadCovers()
end

function Search:build(content_h)
    local pad = S(18)
    local body, used = {}, 0
    local function add(widget)
        table.insert(body, widget)
        used = used + widget:getSize().h
    end
    local field_text = self.query and text(self.query, "semibold", 17, { max_width = W - 2 * pad - S(80) })
        or text("Search", "semibold", 17, { color = DATA })
    local field = FrameContainer:new{
        bordersize = S(2), color = BLACK, radius = S(23), padding = 0, margin = 0,
        LeftContainer:new{
            dimen = Geom:new{ w = W - 2 * pad - 2 * S(2), h = S(46) - 2 * S(2) },
            HorizontalGroup:new{ align = "center", hspace(16), icon("search", S(22)), hspace(10), field_text },
        },
    }
    add(padded(tap(field, function() self:ask() end), S(14), S(14)))
    add(rule())
    if #self.results == 0 then
        self.pages = 1
        if self.query then
            add(vspace(40))
            add(CenterContainer:new{ dimen = Geom:new{ w = W, h = S(30) }, text("No results", "heavy", 18) })
        end
        return body
    end
    add(padded(label(string.format("From %s", phone_name())), S(10), S(6)))
    local row_h = S(96)
    local rule_h = math.max(1, S(1.5))
    local per_page = math.max(1, math.floor((content_h - used) / (row_h + rule_h)))
    self.pages = math.max(1, math.ceil(#self.results / per_page))
    self.page = math.min(self.page, self.pages)
    self.first = (self.page - 1) * per_page + 1
    self.last = math.min(#self.results, self.page * per_page)
    for i = self.first, self.last do
        local result = self.results[i]
        local tag = result.onPhone and capsule(text("On iPhone", "bold", 12), { height = S(28), border = S(2), pad = S(11) }) or nil
        local text_w = W - 2 * pad - S(54) - S(14) - (tag and (tag:getSize().w + S(12)) or 0)
        local line = result.source or ""
        if result.author and result.author ~= "" then line = line ~= "" and (line .. " · " .. result.author) or result.author end
        local left = HorizontalGroup:new{
            align = "center",
            cover(result.cover_file, S(54), S(80), result.title), hspace(14),
            VerticalGroup:new{ align = "left", text(result.title, "bold", 16, { max_width = text_w }), vspace(5),
                data(line, { max_width = text_w }) },
        }
        table.insert(body, tap(row_layout(left, tag, row_h, pad), function()
            UI.getChapters(self, result.item, result.title, result.cover_file)
        end))
        table.insert(body, rule(W, 1.5))
    end
    return body
end

-- Picking chapters on the phone ----------------------------------------------------------------------------------

local Title = Page:extend{ name = "exia_title" }
UI.Title = Title

--- Asks the phone for a title's chapters, then shows the picker.
function UI.getChapters(parent, item, title, cover_file)
    NetworkMgr:runWhenConnected(function()
        local code, reply = busy(string.format("Getting chapters from %s", phone_name()), function()
            return Api:request("GET", "/chapters?item=" .. socket_url.escape(item), nil, { block = 20, total = 45 })
        end)
        if code ~= 200 or type(reply) ~= "table" or type(reply.chapters) ~= "table" then return phone_unreachable(code) end
        if not cover_file then cover_file = fetch_cover("/cover?item=" .. socket_url.escape(item)) end
        UI.show(Title:new{ parent = parent, item = item, title = reply.title or title, source = reply.source,
                            chapters = reply.chapters, cover_file = cover_file })
    end)
end

function Title:load()
    Library:scanIfStale(5)
    Library:fillReleased(self.item, self.chapters)
    self.selected = self.selected or {}
    for _, chapter in ipairs(self.chapters) do
        chapter.on_kindle = chapter.onKindle or Library.by_key[Library.key(self.item, chapter.unit)] ~= nil
    end
end

function Title:unsent()
    local list = {}
    for _, chapter in ipairs(self.chapters) do
        if not chapter.on_kindle then table.insert(list, chapter) end
    end
    return list
end

function Title:selectedList()
    local list = {}
    for _, chapter in ipairs(self.chapters) do
        if self.selected[chapter.unit] and not chapter.on_kindle then table.insert(list, chapter) end
    end
    return list
end

function Title:build(content_h)
    local pad = S(18)
    local body, used = {}, 0
    local function add(widget)
        table.insert(body, widget)
        used = used + widget:getSize().h
    end
    local unsent = self:unsent()
    local picked = self:selectedList()
    local all_picked = #unsent > 0 and #picked == #unsent
    local toggle = secondary(all_picked and "Select None" or "Select All", function()
        if all_picked then
            self.selected = {}
        else
            for _, chapter in ipairs(unsent) do self.selected[chapter.unit] = true end
        end
        self:refresh("ui")
    end, { height = S(34), size = 13, pad = S(14) })
    local text_w = W - 2 * pad - S(60) - S(14) - toggle:getSize().w - S(12)
    local line = string.format("%s%s", self.source and (self.source .. " · ") or "",
        plural(#self.chapters, "chapter", "chapters"))
    local head = HorizontalGroup:new{
        align = "center",
        cover(self.cover_file, S(60), S(88), self.title), hspace(14),
        VerticalGroup:new{ align = "left", text(self.title, "heavy", 18, { max_width = text_w }), vspace(5),
            data(line, { max_width = text_w }) },
    }
    add(LeftContainer:new{ dimen = Geom:new{ w = W, h = S(88) + 2 * S(12) },
        HorizontalGroup:new{ align = "center", hpx(pad), head, hpx(W - 2 * pad - head:getSize().w - toggle:getSize().w), toggle } })
    add(rule())

    -- The send bar sits above the footer.
    local send_label = #picked == 1 and ("Send 1 to " .. Here.noun()) or string.format("Send %d to %s", #picked, Here.noun())
    local all_button = #unsent > 0 and secondary(string.format("Send All %d", #unsent), function() self:send(unsent, true) end) or nil
    local send_w = W - 2 * pad - (all_button and (all_button:getSize().w + S(10)) or 0)
    local send_button = primary(send_label, #picked > 0 and function() self:send(picked, false) end or nil,
        { disabled = #picked == 0, width = send_w })
    local bar_items = { align = "center", hpx(pad), send_button }
    if all_button then
        table.insert(bar_items, hspace(10))
        table.insert(bar_items, all_button)
    end
    local send_bar = FrameContainer:new{
        bordersize = 0, padding = 0, margin = 0, background = WHITE,
        VerticalGroup:new{ align = "left", rule(), vspace(10), HorizontalGroup:new(bar_items), vspace(10) },
    }
    local bar_h = send_bar:getSize().h
    send_bar.overlap_offset = { 0, H - self:footHeight() - bar_h }
    table.insert(self.overlays, send_bar)

    -- Same order as the series page; two lines when the source gives release dates.
    local chapters = in_order(self.chapters, UI.chapterOrder())
    local dated = false
    for _, chapter in ipairs(chapters) do
        if tonumber(chapter.released) then dated = true break end
    end
    local row_h = dated and S(56) or S(50)
    local rule_h = math.max(1, S(1.5))
    local per_page = math.max(1, math.floor((content_h - used - bar_h) / (row_h + rule_h)))
    self.pages = math.max(1, math.ceil(#chapters / per_page))
    if not self.page_set then
        -- Start where the Kindle's copy ends.
        for i, chapter in ipairs(chapters) do
            if not chapter.on_kindle then self.page = math.ceil(i / per_page) break end
        end
        self.page_set = true
    end
    self.page = math.min(self.page, self.pages)
    for i = (self.page - 1) * per_page + 1, math.min(#chapters, self.page * per_page) do
        local chapter = chapters[i]
        local mark
        local right_text = ""
        if chapter.on_kindle then
            mark = CenterContainer:new{ dimen = Geom:new{ w = S(22), h = S(22) }, icon("kindle", S(22)) }
            right_text = "On " .. Here.noun()
        else
            local on = self.selected[chapter.unit]
            mark = FrameContainer:new{
                bordersize = S(2), color = BLACK, background = on and BLACK or WHITE, radius = S(5), padding = 0, margin = 0,
                CenterContainer:new{ dimen = Geom:new{ w = S(22) - 2 * S(2), h = S(22) - 2 * S(2) },
                    on and icon("check", S(16)) or blank(1, 1) },
            }
            if chapter.onPhone then right_text = "On iPhone" end
        end
        local right = data(right_text)
        local name = chapter.label or ("Chapter " .. Library.number_text(chapter.number))
        if chapter.title and chapter.title ~= "" and not tostring(name):find(chapter.title, 1, true) then
            name = name .. " · " .. chapter.title
        end
        local left_w = W - 2 * pad - S(22) - S(12) - right:getSize().w - S(12)
        local lines = VerticalGroup:new{ align = "left", text(name, "semibold", 15, { max_width = left_w }) }
        local dates = chapter_dates(chapter, false)
        if dates then
            table.insert(lines, vspace(4))
            table.insert(lines, data(dates, { max_width = left_w }))
        end
        local left = HorizontalGroup:new{ align = "center", mark, hspace(12), lines }
        local row = row_layout(left, right, row_h, pad)
        if chapter.on_kindle then
            table.insert(body, row)
        else
            table.insert(body, tap(row, function()
                self.selected[chapter.unit] = not self.selected[chapter.unit] or nil
                self:refresh("ui")
            end))
        end
        table.insert(body, rule(W, 1.5))
    end
    return body
end

--- Sends the picked chapters, asking first whether the phone should keep them too.
function Title:send(list, all)
    local missing_on_phone = 0
    for _, chapter in ipairs(list) do
        if not chapter.onPhone then missing_on_phone = missing_on_phone + 1 end
    end
    local function go(also_phone, dont_ask)
        local units = {}
        if not all then
            for _, chapter in ipairs(list) do table.insert(units, chapter.unit) end
        end
        NetworkMgr:runWhenConnected(function()
            local code, reply = busy(string.format("Sending to %s", phone_name()), function()
                return Api:request("POST", "/send", {
                    item = self.item, units = Api.array(units), all = all and true or nil,
                    alsoPhone = also_phone, dontAskAgain = dont_ask or nil,
                }, { block = 10, total = 30 })
            end)
            if code ~= 200 then return phone_unreachable(code) end
            if dont_ask and also_phone ~= nil then Sync.also_phone = also_phone and "always" or "never" end
            self.selected = {}
            Sync.waiting = (Sync.waiting or 0) + ((type(reply) == "table" and tonumber(reply.queued)) or #list)
            Sync:poke()
            UI.show(UI.Queue:new{ parent = self })
        end)
    end
    if missing_on_phone > 0 and Sync.also_phone == "ask" then
        UI.askAlsoPhone(list, go)
    else
        go(nil, false)
    end
end

-- Also download to iPhone? ---------------------------------------------------------------------------------------

local AlsoPhone = InputContainer:extend{ name = "exia_also_phone", covers_fullscreen = false, dont_ask = false }

function AlsoPhone:init()
    metrics()
    self.dimen = Geom:new{ x = 0, y = 0, w = W, h = H }
    -- Taps outside the box do nothing: it needs an answer.
    self.ges_events.TapOutside = { GestureRange:new{ ges = "tap", range = self.dimen } }
    if Device:hasKeys() then self.key_events.Close = { { Device.input.group.Back } } end
    self:render()
end

function AlsoPhone:render()
    local box_w = W - 2 * S(44)
    local inner_w = box_w - 2 * S(22) - 2 * S(3)
    local check = FrameContainer:new{
        bordersize = S(2), color = BLACK, background = self.dont_ask and BLACK or WHITE, radius = S(5), padding = 0, margin = 0,
        CenterContainer:new{ dimen = Geom:new{ w = S(22) - 2 * S(2), h = S(22) - 2 * S(2) },
            self.dont_ask and icon("check", S(16)) or blank(1, 1) },
    }
    local dont_ask = tap(HorizontalGroup:new{ align = "center", check, hspace(10), text("Don’t ask again", "semibold", 14) },
        function()
            self.dont_ask = not self.dont_ask
            self:render()
            UIManager:setDirty(self, "ui", self.box.dimen)
        end)
    local only = secondary(Here.noun() .. " Only", function() self:answer(false) end, { width = math.floor((inner_w - S(10)) * 0.43) })
    local both = primary(Here.noun() .. " and " .. phone_name(), function() self:answer(true) end,
        { width = inner_w - S(10) - only:getSize().w, pad = S(10) })
    local total = 0
    for _, chapter in ipairs(self.list) do total = total + (tonumber(chapter.bytes) or 0) end
    local count = plural(#self.list, "chapter", "chapters")
    local box = FrameContainer:new{
        bordersize = S(3), color = BLACK, background = WHITE, radius = S(14), margin = 0,
        padding = S(22),
        VerticalGroup:new{
            align = "left",
            TextBoxWidget:new{ text = "Also download to iPhone?", face = face("heavy", 21), width = inner_w },
            vspace(14),
            data(total > 0 and (count .. " · " .. size_text(total)) or count, { size = 14 }),
            vspace(14),
            dont_ask,
            vspace(14),
            HorizontalGroup:new{ align = "center", only, hspace(10), both },
        },
    }
    box.overlap_offset = { S(44), S(200) }
    self.box = box
    self[1] = OverlapGroup:new{ dimen = Geom:new{ w = W, h = H }, allow_mirroring = false, box }
end

function AlsoPhone:paintTo(bb, x, y)
    -- Dims the screen behind, as the canvas shows.
    if bb.lightenRect then bb:lightenRect(0, 0, W, H, 0.45) end
    InputContainer.paintTo(self, bb, x, y)
end

function AlsoPhone:onTapOutside() return true end
function AlsoPhone:onClose()
    UIManager:close(self, "ui")
    return true
end

function AlsoPhone:answer(also_phone)
    UIManager:close(self, "ui")
    self.callback(also_phone, self.dont_ask)
end

function UI.askAlsoPhone(list, callback)
    UIManager:show(AlsoPhone:new{ list = list, callback = callback }, "ui")
end

-- Sending --------------------------------------------------------------------------------------------------------

local Queue = Page:extend{ name = "exia_queue", title = "Sending", footer = false }
UI.Queue = Queue

function Queue:load()
    self.list = self.list or {}
end

function Queue:init()
    Page.init(self)
    self.poll_fn = function() self:poll() end
    UIManager:scheduleIn(0.2, self.poll_fn)
end

function Queue:stopTimers()
    if self.poll_fn then UIManager:unschedule(self.poll_fn) end
end

function Queue:poll()
    if UI.top() ~= self and not Sync.collecting then
        -- Underneath another screen: check less often.
        return UIManager:scheduleIn(6, self.poll_fn)
    end
    local list = Sync:queue()
    if list then
        self.list = list
        self.failed = false
        local ready = false
        for _, item in ipairs(list) do
            if type(item.entry) == "table" and not Sync.received[item.id] then ready = true end
        end
        if ready and not Sync.collecting then Sync:collect() end
    else
        self.failed = true
    end
    self:refresh("ui")
    local active = #self.list > 0 or Sync.collecting
    UIManager:scheduleIn(active and 2 or 6, self.poll_fn)
end

function Queue:onSync(what)
    if what == "receiving" or what == "bytes" or what == "received" or what == "failed" or what == "done" then
        if UI.top() == self then
            self:render()
            UIManager:setDirty(self, "ui")
            if what == "bytes" then UIManager:forceRePaint() end
        end
        return
    end
    Page.onSync(self, what)
end

function Queue:build(content_h)
    local pad = S(18)
    local body, used = {}, 0
    local function add(widget)
        table.insert(body, widget)
        used = used + widget:getSize().h
    end
    -- Received this session, then what the phone still has.
    local rows = {}
    local seen = {}
    for id in pairs(Sync.received) do seen[id] = true end
    for _, item in ipairs(Sync.received_list or {}) do
        table.insert(rows, { label = string.format("%s · %s", item.series or "", item.label or ""), done = true })
    end
    local total_fraction, total_count, finished = 0, 0, #rows
    for _, item in ipairs(self.list) do
        if not seen[item.id] then
            local r = Sync.receiving
            local fraction, state
            if r and r.id == item.id then
                fraction = r.total > 0 and (r.bytes / r.total) or 0
                state = string.format("Downloading %d%%", math.floor(fraction * 100))
            elseif item.state == "preparing" then
                fraction = nil
                state = string.format("Preparing on iPhone %d%%", math.floor((tonumber(item.fraction) or 0) * 100))
            elseif item.state == "failed" then
                state = "Failed"
            elseif item.state == "ready" or item.state == "sending" then
                state = "Ready"
            else
                state = "Waiting"
            end
            table.insert(rows, { label = string.format("%s · %s", item.series or "", item.label or ""), state = state,
                                 fraction = fraction })
            total_fraction = total_fraction + (fraction or 0)
        end
    end
    total_count = #rows
    local overall = total_count > 0 and ((finished + total_fraction) / total_count) or 0
    local summary = VerticalGroup:new{ align = "left" }
    table.insert(summary, text(string.format("%d of %d", finished, total_count), "heavy", 30))
    table.insert(summary, vspace(8))
    table.insert(summary, track(W - 2 * pad, S(10), overall))
    table.insert(summary, vspace(8))
    local line = string.format("%d%%", math.floor(overall * 100))
    if Sync.receiving and Sync.rate then line = line .. string.format(" · %.2f MB/s", Sync.rate / 1e6) end
    if self.failed then line = line .. " · Not connected" else line = line .. " · " .. phone_name() end
    table.insert(summary, data(line))
    add(padded(summary, S(16), S(16)))
    add(rule())

    local stop_h = S(40)
    local row_h = S(62)
    local rule_h = math.max(1, S(1.5))
    local per_page = math.max(1, math.floor((content_h - used - S(64) - stop_h - S(10)) / (row_h + rule_h)))
    self.pages = math.max(1, math.ceil(#rows / per_page))
    self.page = math.min(self.page, self.pages)
    for i = (self.page - 1) * per_page + 1, math.min(#rows, self.page * per_page) do
        local row = rows[i]
        local right
        if row.done then
            right = FrameContainer:new{ bordersize = 0, background = BLACK, radius = S(12), padding = 0, margin = 0,
                CenterContainer:new{ dimen = Geom:new{ w = S(24), h = S(24) }, icon("check", S(16)) } }
        else
            right = data(row.state)
        end
        local text_w = W - 2 * pad - right:getSize().w - S(12)
        local column = VerticalGroup:new{ align = "left", text(row.label, "semibold", 15, { max_width = text_w }) }
        if row.fraction then
            table.insert(column, vspace(7))
            table.insert(column, track(text_w, S(6), row.fraction))
        end
        table.insert(body, row_layout(column, right, row_h, pad))
        table.insert(body, rule(W, 1.5))
    end
    if #rows == 0 then
        add(vspace(30))
        add(CenterContainer:new{ dimen = Geom:new{ w = W, h = S(30) }, text("Nothing waiting", "heavy", 18) })
    end

    local stop = secondary(#self.list > 0 and "Stop" or "Done", function()
        if #self.list > 0 then
            Sync:stopCollecting()
            NetworkMgr:runWhenConnected(function() Api:request("POST", "/stop", nil, { block = 2, total = 5 }) end)
        end
        self:close()
    end, { width = W - 2 * pad })
    stop.overlap_offset = { pad, H - S(64) - stop_h }
    table.insert(self.overlays, stop)
    return body
end

-- Storage --------------------------------------------------------------------------------------------------------

local Storage = Page:extend{ name = "exia_storage", title = "Storage" }
UI.Storage = Storage

function Storage:load()
    Library:scanIfStale(5)
    self.usage = Library:usage(true)
end

function Storage:build(content_h)
    local pad = S(18)
    local body, used = {}, 0
    local function add(widget)
        table.insert(body, widget)
        used = used + widget:getSize().h
    end
    local u = self.usage
    local total = math.max(1, u.total)
    local summary = VerticalGroup:new{ align = "left" }
    table.insert(summary, text(size_text(u.free) .. " free", "heavy", 30))
    table.insert(summary, vspace(10))
    table.insert(summary, StorageBar:new{
        width = W - 2 * pad, height = S(22),
        parts = {
            { fraction = u.manga / total, color = BLACK },
            { fraction = u.other / total, color = MID },
            { fraction = u.crash / total, style = "hatch" },
        },
    })
    table.insert(summary, vspace(10))
    local function legend(style, str)
        return HorizontalGroup:new{ align = "center", swatch(style), hspace(6), data(str) }
    end
    local items = { legend(BLACK, "Manga " .. size_text(u.manga)), legend(MID, Here.noun() .. " " .. size_text(u.other)) }
    if u.crash > 0 then table.insert(items, legend("hatch", "Crash logs " .. size_text(u.crash))) end
    table.insert(items, legend(WHITE, "Free " .. size_text(u.free)))
    -- Wrap the legend onto a second line when it doesn't fit.
    local line = { align = "center" }
    local line_w = 0
    local lines = VerticalGroup:new{ align = "left" }
    for _, item in ipairs(items) do
        local w = item:getSize().w
        if line_w > 0 and line_w + S(14) + w > W - 2 * pad then
            table.insert(lines, HorizontalGroup:new(line))
            table.insert(lines, vspace(6))
            line, line_w = { align = "center" }, 0
        end
        if line_w > 0 then
            table.insert(line, hspace(14))
            line_w = line_w + S(14)
        end
        table.insert(line, item)
        line_w = line_w + w
    end
    table.insert(lines, HorizontalGroup:new(line))
    table.insert(summary, lines)
    if u.crash > 0 then
        table.insert(summary, vspace(10))
        table.insert(summary, primary("Clear Crash Logs · " .. size_text(u.crash), function()
            UIManager:show(ConfirmBox:new{
                text = string.format("Delete the Kindle’s crash logs? %s", size_text(u.crash)),
                ok_text = "Delete",
                ok_callback = function()
                    Library:clearCrashLogs()
                    self:reload()
                end,
            })
        end))
    end
    add(padded(summary, S(16), S(16)))
    add(rule())
    if #Library.series == 0 then
        self.pages = 1
        return body
    end
    add(padded(label("Manga"), S(12), S(6)))

    -- Biggest first.
    local series = {}
    for _, group in ipairs(Library.series) do table.insert(series, group) end
    table.sort(series, function(a, b) return a.bytes > b.bytes end)
    local row_h = S(50)
    local rule_h = math.max(1, S(1.5))
    local per_page = math.max(1, math.floor((content_h - used) / (row_h + rule_h)))
    self.pages = math.max(1, math.ceil(#series / per_page))
    self.page = math.min(self.page, self.pages)
    for i = (self.page - 1) * per_page + 1, math.min(#series, self.page * per_page) do
        local group = series[i]
        local read = Library:readChapters(group)
        local right_items = { align = "center", data(size_text(group.bytes)) }
        if #read > 0 then
            table.insert(right_items, hspace(12))
            table.insert(right_items, secondary(string.format("Delete Read (%d)", #read), function()
                Library:deleteChapters(read)
                self:reload()
            end, { height = S(32), size = 12, pad = S(12) }))
        end
        local right = HorizontalGroup:new(right_items)
        local left = text(group.title, "semibold", 15, { max_width = W - 2 * pad - right:getSize().w - S(12) })
        table.insert(body, tap(row_layout(left, right, row_h, pad), function()
            UI.show(UI.Series:new{ parent = self, item = group.item })
        end, function() UI.seriesMenu(self, group) end))
        table.insert(body, rule(W, 1.5))
    end
    return body
end

-- Quick Settings ---------------------------------------------------------------------------------------------------

--- A level the person taps or drags along: the frontlight's brightness or warmth.
local Slider = InputContainer:extend{ width = 100, height = 44, min = 0, max = 10, value = 0, on_change = nil }

function Slider:init()
    self.dimen = Geom:new{ x = 0, y = 0, w = self.width, h = self.height }
    local range = function() return self.dimen end
    self.ges_events.TapSlider = { GestureRange:new{ ges = "tap", range = range } }
    self.ges_events.PanSlider = { GestureRange:new{ ges = "pan", range = range } }
    self.ges_events.HoldPanSlider = { GestureRange:new{ ges = "hold_pan", range = range } }
    self.ges_events.ReleaseSlider = { GestureRange:new{ ges = "pan_release", range = range } }
end

function Slider:getSize() return Geom:new{ w = self.width, h = self.height } end

function Slider:move(ges, final)
    if not (ges and ges.pos) then return true end
    local f = (ges.pos.x - self.dimen.x - self.height / 2) / math.max(1, self.width - self.height)
    local value = math.floor(self.min + math.max(0, math.min(1, f)) * (self.max - self.min) + 0.5)
    if value ~= self.value or final then
        self.value = value
        if self.on_change then guarded(function() self.on_change(value, final) end) end
    end
    return true
end

function Slider:onTapSlider(_, ges) return self:move(ges, true) end
function Slider:onPanSlider(_, ges) return self:move(ges, false) end
function Slider:onHoldPanSlider(_, ges) return self:move(ges, false) end
function Slider:onReleaseSlider(_, ges) return self:move(ges, true) end

function Slider:paintTo(bb, x, y)
    self.dimen.x, self.dimen.y = x, y
    local w, h = self.width, self.height
    local track_h = math.max(6, S(8))
    local radius = math.floor(track_h / 2)
    local ty = y + math.floor((h - track_h) / 2)
    local f = (self.value - self.min) / math.max(1, self.max - self.min)
    local cx = x + math.floor(h / 2 + f * (w - h))
    local cy = y + math.floor(h / 2)
    bb:paintRoundedRect(x, ty, w, track_h, WHITE, radius)
    if cx > x then bb:paintRoundedRect(x, ty, cx - x, track_h, BLACK, radius) end
    bb:paintBorder(x, ty, w, track_h, math.max(1, S(1.5)), BLACK, radius)
    -- The knob: a white disc with a black ring.
    local r = math.floor(h * 0.31)
    local ring = math.max(2, S(2.5))
    if bb.paintCircle then
        bb:paintCircle(cx, cy, r, WHITE, r)
        bb:paintCircle(cx, cy, r, BLACK, ring)
    else
        bb:paintRoundedRect(cx - r, cy - r, 2 * r, 2 * r, WHITE, r)
        bb:paintBorder(cx - r, cy - r, 2 * r, 2 * r, ring, BLACK, r)
    end
end

--- Drops down from Exia's top bar (a tap on it, or a swipe down from it): the time and battery, Wi-Fi, Sync, Dark
--- Mode and Settings, and the frontlight's brightness and warmth. A tap below it or a swipe up closes it.
local QuickSettings = InputContainer:extend{ name = "exia_quick", covers_fullscreen = false, modal = true, page = nil }
UI.QuickSettings = QuickSettings

function QuickSettings:init()
    metrics()
    self.dimen = Geom:new{ x = 0, y = 0, w = W, h = H }
    self.ges_events.TapQuick = { GestureRange:new{ ges = "tap", range = self.dimen } }
    self.ges_events.SwipeQuick = { GestureRange:new{ ges = "swipe", range = self.dimen } }
    if Device:hasKeys() then self.key_events.Close = { { Device.input.group.Back } } end
    self:render()
end

function QuickSettings:render()
    local pad = S(18)
    local panel = VerticalGroup:new{ align = "center" }
    local function add(widget) table.insert(panel, widget) end

    local twelve = G_reader_settings and G_reader_settings:isTrue("twelve_hour_clock")
    local clock = (os.date(twelve and "%I:%M %p" or "%H:%M"):gsub("^0", ""))
    local battery = device_call(powerd(), "getCapacity")
    add(row_layout(text(clock, "heavy", 17), battery and data(string.format("%d%%", battery), { size = 15, color = BLACK }) or nil,
        S(54), pad))

    local tiles = {}
    if Device:hasWifiToggle() then
        table.insert(tiles, { name = "Wi-Fi", icon = "wifi", off_icon = "wifi-off", on = NetworkMgr:isWifiOn() == true,
                              action = function() self:toggleWifi() end })
    end
    table.insert(tiles, { name = "Sync", icon = "sync", action = function() self:sync() end })
    table.insert(tiles, { name = "Dark Mode", icon = "moon", on = G_reader_settings:isTrue("night_mode"),
                          action = function() self:toggleNight() end })
    table.insert(tiles, { name = "Settings", icon = "settings", action = function() self:openSettings() end })
    local gap = S(10)
    local tile_w = math.floor((W - 2 * pad - gap * (#tiles - 1)) / #tiles)
    local tile_h = S(80)
    local border = math.max(2, S(2))
    local row = HorizontalGroup:new{ align = "center" }
    for i, tile in ipairs(tiles) do
        if i > 1 then table.insert(row, hpx(gap)) end
        local on = tile.on == true
        local glyph = on and (tile.icon .. "-white") or (tile.on == false and tile.off_icon) or tile.icon
        local content = VerticalGroup:new{
            align = "center", icon(glyph, S(26)), vspace(8),
            text(tile.name, "bold", 13, { color = on and WHITE or BLACK, max_width = tile_w - S(10) }),
        }
        local box = FrameContainer:new{
            bordersize = border, color = BLACK, background = on and BLACK or WHITE, radius = S(16), padding = 0, margin = 0,
            CenterContainer:new{ dimen = Geom:new{ w = tile_w - 2 * border, h = tile_h - 2 * border }, content },
        }
        table.insert(row, tap(box, tile.action))
    end
    add(row)

    if Device:hasFrontlight() then
        local pd = powerd()
        local level = device_call(pd, "frontlightIntensity") or 0
        add(vspace(18))
        add(row_layout(label("Light"), data(tostring(level), { size = 15, color = BLACK }), S(26), pad))
        add(self:levelRow("sun-dim", "sun", pd.fl_min or 0, pd.fl_max or 24, level, 1,
            function(value, final) self:setLight(value, final) end))
    end
    if Device:hasNaturalLight() then
        local pd = powerd()
        local warmth = device_call(pd, "frontlightWarmth") or 0
        local step = math.max(1, math.floor(100 / math.max(1, pd.fl_warmth_max or 100) + 0.5))
        add(vspace(12))
        add(row_layout(label("Warmth"), data(tostring(warmth), { size = 15, color = BLACK }), S(26), pad))
        add(self:levelRow("minus", "plus", 0, 100, warmth, step, function(value, final) self:setWarmth(value, final) end))
    end

    add(vspace(14))
    -- The handle: drag or tap below to close.
    add(capsule(blank(1, 1), { height = S(5), fill = BLACK, pad = S(22) }))
    add(vspace(12))
    add(rule(W, 2))

    self.panel = panel
    self.panel_h = panel:getSize().h
    self[1] = FrameContainer:new{ bordersize = 0, padding = 0, margin = 0, background = WHITE, width = W, panel }
end

--- A level with a step button at each end: the dim and bright suns for Light, minus and plus for Warmth.
function QuickSettings:levelRow(less, more, min, max, value, step, on_change)
    local pad = S(18)
    local button = S(48)
    local slider = Slider:new{ width = W - 2 * pad - 2 * button - 2 * S(8), height = button, min = min, max = max,
                               value = value, on_change = on_change }
    local function nudge(delta)
        return function() on_change(math.max(min, math.min(max, slider.value + delta)), true) end
    end
    local function step_button(name, delta)
        return tap(CenterContainer:new{ dimen = Geom:new{ w = button, h = button }, icon(name, S(24)) }, nudge(delta))
    end
    return HorizontalGroup:new{ align = "center", hpx(pad), step_button(less, -step), hpx(S(8)), slider, hpx(S(8)),
                                step_button(more, step), hpx(pad) }
end

--- Redraws the panel: quickly while a level is dragged, cleanly when it's let go.
function QuickSettings:update(final)
    if self.closed then return end
    self:render()
    UIManager:setDirty(self, function()
        return final and "ui" or "fast", Geom:new{ x = 0, y = 0, w = W, h = self.panel_h }
    end)
end

function QuickSettings:setLight(value, final)
    local pd = powerd()
    if value > (pd.fl_min or 0) and device_call(pd, "isFrontlightOn") == false then device_call(pd, "turnOnFrontlight") end
    device_call(pd, "setIntensity", value)
    self:update(final)
end

function QuickSettings:setWarmth(value, final)
    device_call(powerd(), "setWarmth", value)
    self:update(final)
end

function QuickSettings:toggleWifi()
    local was_on = NetworkMgr:isWifiOn()
    UIManager:broadcastEvent(Event:new("ToggleWifi"))
    -- Wi-Fi takes a few seconds either way: show where it ended up, and check in with the phone once it's back.
    for _, delay in ipairs({ 2, 6, 12 }) do
        UIManager:scheduleIn(delay, function() self:update(true) end)
    end
    if not was_on then UIManager:scheduleIn(8, function() Sync:poke() end) end
end

function QuickSettings:toggleNight()
    UIManager:broadcastEvent(Event:new("ToggleNightMode"))
    self:update(true)
end

function QuickSettings:sync()
    local page = self.page
    self:close()
    if page and page.onPill then page:onPill() end
end

function QuickSettings:openSettings()
    local page = self.page
    self:close()
    if page and page.name ~= "exia_settings" then UI.show(UI.Settings:new{ parent = page }) end
end

function QuickSettings:close()
    if self.closed then return end
    self.closed = true
    UIManager:close(self, "ui")
end

function QuickSettings:onClose()
    self:close()
    return true
end

function QuickSettings:onTapQuick(_, ges)
    if ges and ges.pos and ges.pos.y > (self.panel_h or 0) then self:close() end
    return true
end

function QuickSettings:onSwipeQuick(_, ges)
    if ges and ges.direction == "north" then self:close() end
    return true
end

-- Sleep screens --------------------------------------------------------------------------------------------------

UI.SLEEP_MODES = { "reading", "library", "exia", "koreader" }
UI.SLEEP_NAMES = { reading = "Now Reading", library = "Library", exia = "Exia", koreader = "KOReader" }

local SLEEP_DATA = Blitbuffer.Color8 and Blitbuffer.Color8(0xBD) or LIGHT
local SLEEP_TRACK = Blitbuffer.Color8 and Blitbuffer.Color8(0x4A) or MID

local function white_logo(w)
    return ImageWidget:new{
        file = UI.path .. "/icons/logo-white.svg", width = w, height = math.floor(w / 2), scale_factor = 0, alpha = true,
        original_in_nightmode = false,
    }
end

local function sleep_art(path, image, w, h)
    if image then
        return ImageWidget:new{ image = image, image_disposable = true, width = w, height = h, scale_factor = 0,
                                original_in_nightmode = false }
    end
    if path and lfs.attributes(path, "mode") == "file" then
        return ImageWidget:new{ file = path, width = w, height = h, scale_factor = nil, stretch_limit_percentage = 25,
                                file_do_cache = false, original_in_nightmode = false }
    end
    return nil
end

local function centered(widget, w)
    return CenterContainer:new{ dimen = Geom:new{ w = w, h = widget:getSize().h }, widget }
end

--- What Now Reading shows: the book KOReader opened last when it's one of the e-reader's own, otherwise what Continue
--- opens.
local function now_reading()
    local lastfile = G_reader_settings and G_reader_settings:readSetting("lastfile")
    if lastfile and KindleBooks.root and lastfile:find("^" .. KindleBooks.root:gsub("%p", "%%%0") .. "/") then
        for _, book in ipairs(KindleBooks:list(300)) do
            if book.path == lastfile then
                local line, fraction = book.format, 0
                pcall(function()
                    local DocSettings = require("docsettings")
                    if DocSettings:hasSidecarFile(lastfile) then
                        local settings = DocSettings:open(lastfile)
                        fraction = tonumber(settings:readSetting("percent_finished")) or 0
                        local summary = settings:readSetting("summary")
                        if type(summary) == "table" and summary.status == "complete" then fraction = 1 end
                    end
                end)
                if fraction > 0 then line = string.format("%s · %d%%", book.format, math.floor(fraction * 100 + 0.5)) end
                local image
                if not book.cover_path then
                    pcall(function() image = require("apps/filemanager/filemanagerbookinfo"):getCoverImage(nil, lastfile) end)
                end
                return { title = book.title, line = line, fraction = fraction, cover_path = book.cover_path, image = image }
            end
        end
    end
    Library:scanIfStale(60)
    local entry, group = Library:continueEntry()
    if not entry then return nil end
    local p = entry.progress
    local pages = (p and p.pages) or entry.pages or 0
    local page = (p and not p.finished and p.page) or 0
    local line = entry.label or short_chapter(entry)
    if pages > 0 and page > 0 then line = string.format("%s · Page %d of %d", short_chapter(entry), page, pages) end
    return { title = group.title, line = line, fraction = pages > 0 and page / pages or 0,
             cover_path = entry.cover_path or group.cover_path }
end

local function sleep_reading(sw, sh)
    local r = now_reading()
    if not r then return nil end
    local art = sleep_art(r.cover_path, r.image, S(340), S(484))
    local group = VerticalGroup:new{ align = "center", vspace(58) }
    table.insert(group, centered(art or blank(S(340), S(484)), sw))
    table.insert(group, vspace(26))
    table.insert(group, centered(text(r.title, "heavy", 24, { color = WHITE, max_width = sw - S(72) }), sw))
    table.insert(group, vspace(8))
    table.insert(group, centered(text(r.line, "semibold", 14, { color = SLEEP_DATA, max_width = sw - S(72) }), sw))
    table.insert(group, vspace(12))
    local track_w = S(220)
    local fill = math.floor(track_w * math.max(0, math.min(1, r.fraction or 0)))
    local bar = OverlapGroup:new{
        dimen = Geom:new{ w = track_w, h = S(6) },
        LineWidget:new{ background = SLEEP_TRACK, dimen = Geom:new{ w = track_w, h = S(6) } },
        LineWidget:new{ background = WHITE, dimen = Geom:new{ w = math.max(fill, 0), h = S(6) } },
    }
    table.insert(group, centered(bar, sw))
    local mark = HorizontalGroup:new{ align = "center", white_logo(S(40)), hspace(8), text("Exia", "heavy", 16, { color = WHITE }) }
    mark.overlap_offset = { math.floor((sw - mark:getSize().w) / 2), sh - S(24) - mark:getSize().h }
    return OverlapGroup:new{ dimen = Geom:new{ w = sw, h = sh }, allow_mirroring = false, group, mark }
end

local function sleep_library(sw, sh)
    local series = Library:scanIfStale(60) or {}
    local covers = {}
    for _, g in ipairs(series) do
        if g.cover_path and lfs.attributes(g.cover_path, "mode") == "file" then table.insert(covers, g.cover_path) end
    end
    for _, book in ipairs(KindleBooks:list(300)) do
        if #covers >= 25 then break end
        if book.cover_path then table.insert(covers, book.cover_path) end
    end
    if #covers == 0 then return nil end
    local band_h = S(116)
    local gap = S(4)
    local cols = 5
    local tile_w = math.floor((sw - gap * (cols + 1)) / cols)
    local tile_h = math.floor(tile_w * 148 / 104)
    local rows = math.max(1, math.floor((sh - band_h - gap) / (tile_h + gap)))
    local wall = VerticalGroup:new{ align = "left", VerticalSpan:new{ width = gap } }
    local n = 0
    for _ = 1, rows do
        local row = HorizontalGroup:new{ align = "top", hpx(gap) }
        for _ = 1, cols do
            n = n + 1
            local path = covers[((n - 1) % #covers) + 1]
            table.insert(row, sleep_art(path, nil, tile_w, tile_h) or blank(tile_w, tile_h))
            table.insert(row, hpx(gap))
        end
        table.insert(wall, row)
        table.insert(wall, VerticalSpan:new{ width = gap })
    end
    local chapters = Library:chapterCount()
    local band = VerticalGroup:new{
        align = "center",
        HorizontalGroup:new{ align = "center", white_logo(S(48)), hspace(10), text("Exia", "heavy", 22, { color = WHITE }) },
        vspace(8),
        text(#series > 0 and string.format("%s · %s", plural(#series, "series", "series"), plural(chapters, "chapter", "chapters"))
            or plural(#covers, "book", "books"), "semibold", 13, { color = SLEEP_DATA }),
    }
    local band_box = CenterContainer:new{ dimen = Geom:new{ w = sw, h = band_h }, band }
    band_box.overlap_offset = { 0, sh - band_h }
    return OverlapGroup:new{ dimen = Geom:new{ w = sw, h = sh }, allow_mirroring = false, wall, band_box }
end

local function sleep_exia(sw, sh)
    local group = VerticalGroup:new{ align = "center", white_logo(S(220)), vspace(22), text("Exia", "heavy", 34, { color = WHITE }) }
    return CenterContainer:new{ dimen = Geom:new{ w = sw, h = sh }, group }
end

--- Exia's sleep screen as a picture the size of the screen, upright: Now Reading falls back to Library, then Exia.
--- A screen that fails to draw falls back to the next one, so the e-reader always sleeps on Exia's.
function UI.sleepImage(mode)
    metrics()
    local sw, sh = math.min(W, H), math.max(W, H)
    local builders = { reading = sleep_reading, library = sleep_library, exia = sleep_exia }
    local order = mode == "reading" and { "reading", "library", "exia" } or mode == "library" and { "library", "exia" }
        or { "exia" }
    local bb = Blitbuffer.new(sw, sh, Screen.bb:getType())
    for _, name in ipairs(order) do
        local built, widget = pcall(builders[name], sw, sh)
        if built and widget then
            bb:fill(BLACK)
            local painted, err = pcall(widget.paintTo, widget, bb, 0, 0)
            pcall(function() widget:free() end)
            if painted then return bb end
            logger.warn("Exia: sleep screen", name, err)
        elseif not built then
            logger.warn("Exia: sleep screen", name, widget)
        end
    end
    bb:fill(BLACK)
    return bb
end

-- Settings -------------------------------------------------------------------------------------------------------

--- The gear on Home opens this: page direction, sleep screen, Kindle updates, start-up, the phone, storage and leaving for KOReader.
local Settings = Page:extend{ name = "exia_settings", title = "Settings", footer = false }
UI.Settings = Settings

function Settings:build(content_h)
    local pad = S(18)
    local body = {}
    local function row(title, value, callback)
        local right = value and data(value, { size = 15, color = BLACK }) or icon("next", S(18))
        local left = text(title, "semibold", 17, { max_width = W - 2 * pad - right:getSize().w - S(14) })
        table.insert(body, tap(row_layout(left, right, S(48), pad), callback))
        table.insert(body, padded(rule(W - 2 * pad, 1), 0, 0))
    end
    local function section(name)
        table.insert(body, padded(label(name), S(14), S(2)))
    end

    section("Reading")
    local rtl = Api:rightToLeft()
    row("Page Direction", rtl and "Right to Left" or "Left to Right", function()
        Api:set("right_to_left", not rtl)
        Sync:poke()
        self:refresh()
    end)
    -- Off: the e-reader's own books turn pages the way KOReader has them; on, they follow Page Direction too.
    local books_too = Api:directionForBooks()
    row("Also " .. Here.booksTitle(), books_too and "On" or "Off", function()
        Api:set("direction_books", not books_too)
        self:refresh()
    end)
    -- On a Kindle with ads on the lock screen, Exia takes Amazon's screen off while KOReader is open; the last
    -- choice gives it back.
    local mode = Api:get("sleep_screen", "reading")
    local own = Sleep.adSupported() and "Kindle's Own" or UI.SLEEP_NAMES.koreader
    row("Sleep Screen", mode == "koreader" and own or (UI.SLEEP_NAMES[mode] or UI.SLEEP_NAMES.reading), function()
        local index = 1
        for i, m in ipairs(UI.SLEEP_MODES) do if m == mode then index = i end end
        Api:set("sleep_screen", UI.SLEEP_MODES[index % #UI.SLEEP_MODES + 1])
        Sleep.apply(Api)
        self:refresh()
    end)

    section(Here.noun())
    if Device:isKindle() then
        local Updates = require("exia_updates")
        local block = Updates.wanted()
        row("Block Kindle Updates", block and "On" or "Off", function()
            if block then
                UIManager:show(ConfirmBox:new{
                    text = "Allow Kindle updates? An update can remove KOReader and Exia from this Kindle.",
                    ok_text = "Allow",
                    ok_callback = function()
                        Updates.set(false)
                        self:refresh()
                    end,
                })
            else
                if not Updates.set(true) then show_message("This Kindle didn’t let Exia block updates.") end
                self:refresh()
            end
        end)
    end
    local open_on_start = Api:get("open_on_start", true)
    row("Open Exia at Start", open_on_start and "On" or "Off", function()
        Api:set("open_on_start", not open_on_start)
        self:refresh()
    end)
    row("Storage", nil, function() UI.show(UI.Storage:new{ parent = self }) end)
    row("KOReader Files", nil, function() UI.closeAll() end)

    section("Phone")
    if Api:isPaired() then
        row(phone_name(), Sync.connected and "Connected" or "Not connected", function()
            UIManager:show(ConfirmBox:new{
                text = string.format("Forget %s? You’ll pair again to get manga from it.", phone_name()),
                ok_text = "Forget",
                ok_callback = function()
                    Api:forget()
                    Api:set("host", nil)
                    Sync.connected = false
                    self:refresh()
                end,
            })
        end)
    else
        row("Pair with iPhone", nil, function() UI.show(UI.Connect:new{ parent = self }) end)
    end
    local host = Api:get("host")
    row("Phone Address", host and (host .. ":" .. tostring(Api:get("port", Api.port))) or nil,
        function() UI.askAddress(self) end)

    local ok, meta = pcall(dofile, (UI.path or ".") .. "/_meta.lua")
    local version = ok and type(meta) == "table" and meta.version or nil
    if version then
        table.insert(body, vspace(14))
        table.insert(body, row_layout(data("Exia for KOReader"), data(version), S(24), pad))
    end
    self.pages = 1
    return body
end

-- Pairing --------------------------------------------------------------------------------------------------------

local Connect = Page:extend{ name = "exia_connect", back = true, title = "Pair", footer = false, state = "finding" }
UI.Connect = Connect

function Connect:init()
    Page.init(self)
    UIManager:nextTick(function() self:start() end)
end

function Connect:stopTimers()
    if self.poll_fn then UIManager:unschedule(self.poll_fn) end
    if self.retry_fn then UIManager:unschedule(self.retry_fn) end
    self.closed = true
end

function Connect:setState(state)
    self.state = state
    if UI.top() == self then self:refresh("ui") end
end

--- Looks for Exia on the Wi-Fi and keeps looking every few seconds while this page is open, so opening Exia on the
-- phone is all it takes. `quiet` searches again without redrawing.
function Connect:start(quiet)
    if self.retry_fn then UIManager:unschedule(self.retry_fn) end
    self.closed = false
    if not quiet then self:setState("finding") end
    NetworkMgr:runWhenConnected(function()
        UIManager:forceRePaint()
        -- The phone it paired with before: one quick hello.
        if Api:get("host") then
            local hello = Api:hello({ host = Api:get("host"), port = Api:get("port", Api.port) })
            if hello then
                Api:use(hello)
                return self:pairWith(hello)
            end
        end
        Api:findPhonesAsync(function(phones)
            if self.closed then return end
            local pick
            for _, hello in ipairs(phones) do
                if hello.paired then pick = hello end
            end
            if not pick and #phones == 1 then pick = phones[1] end
            if pick then
                Api:use(pick)
                return self:pairWith(pick)
            end
            if #phones > 1 then
                self.phones = phones
                return self:setState("choose")
            end
            self:keepLooking()
        end)
    end)
end

--- Nothing answered yet: say so and search again in a few seconds.
function Connect:keepLooking()
    if self.state ~= "missing" then self:setState("missing") end
    self.retry_fn = self.retry_fn or function() self:start(true) end
    UIManager:scheduleIn(4, self.retry_fn)
end

--- Found the phone: paired already, or ask it to pair with a code the person confirms there.
function Connect:pairWith(hello)
    if hello.paired then
        Sync:status()
        return self:paired()
    end
    if not hello.signed then
        self.phone = hello.name or phone_name()
        return self:setState("outdated")
    end
    self.code = Api:newCode()
    self.request = Api:startPairing(self.code)
    if not self.request then return self:keepLooking() end
    self.phone = hello.name or phone_name()
    self:setState("code")
    self.poll_fn = self.poll_fn or function() self:poll() end
    self.started = os.time()
    UIManager:scheduleIn(2, self.poll_fn)
end

function Connect:poll()
    if self.state ~= "code" then return end
    local state = Api:pairingState(self.request)
    if state == "paired" then return self:paired() end
    if state == "declined" then return self:setState("declined") end
    if state == "expired" or os.time() - self.started > 125 then return self:setState("missing") end
    UIManager:scheduleIn(2, self.poll_fn)
end

function Connect:paired()
    Sync:status()
    show_message(string.format("Paired with %s", phone_name()), 2)
    self:close()
end

function Connect:build()
    local pad = S(18)
    local box_w = W - 2 * pad
    local inner_w = box_w - 2 * S(3) - 2 * S(22)
    local items = { align = "center" }
    local function centered(widget)
        table.insert(items, CenterContainer:new{ dimen = Geom:new{ w = inner_w, h = widget:getSize().h }, widget })
    end
    if self.state == "code" then
        centered(text(string.format("Pair with %s", self.phone or phone_name()), "heavy", 22, { max_width = inner_w }))
        table.insert(items, vspace(12))
        centered(text(self.code:sub(1, 3) .. " " .. self.code:sub(4, 6), "mono", 44))
        table.insert(items, vspace(12))
        centered(data(string.format("%s · Waiting", self.phone or phone_name()), { size = 14 }))
        table.insert(items, vspace(12))
        centered(secondary("Cancel", function() self:close() end))
    elseif self.state == "finding" then
        centered(text("Looking for Exia", "heavy", 22))
        table.insert(items, vspace(12))
        centered(data("Wi-Fi · Looking", { size = 14 }))
    elseif self.state == "choose" then
        centered(text("Choose your iPhone", "heavy", 22, { max_width = inner_w }))
        for _, hello in ipairs(self.phones or {}) do
            table.insert(items, vspace(12))
            centered(secondary(hello.name or "iPhone", function()
                Api:use(hello)
                self:pairWith(hello)
            end, { width = S(260) }))
        end
    else
        local title = self.state == "declined" and "Not paired"
            or self.state == "outdated" and string.format("Update Exia on %s", self.phone)
            or "Open Exia on your iPhone"
        centered(text(title, "heavy", 22, { max_width = inner_w }))
        if self.state == "missing" then
            table.insert(items, vspace(12))
            centered(data("Wi-Fi · Looking", { size = 14 }))
        end
        table.insert(items, vspace(18))
        centered(HorizontalGroup:new{ align = "center",
            primary("Try Again", function() self:start() end), hspace(10),
            secondary("Enter Address", function() UI.askAddress(self, function() self:start() end) end) })
    end
    local box = FrameContainer:new{
        bordersize = S(3), color = BLACK, radius = S(14), margin = 0, padding = 0,
        padding_top = S(26), padding_bottom = S(26), padding_left = S(22), padding_right = S(22),
        VerticalGroup:new(items),
    }
    local body = { padded(box, S(22), S(22)) }
    -- The library underneath, as on the canvas.
    if #Library.series > 0 then
        table.insert(body, padded(label("Library"), 0, S(10)))
        local covers = { align = "top" }
        for i = 1, math.min(4, #Library.series) do
            if i > 1 then table.insert(covers, hspace(16)) end
            local group = Library.series[i]
            table.insert(covers, cover(group.cover_path, S(113), S(160), group.title))
        end
        table.insert(body, padded(HorizontalGroup:new(covers), 0, 0))
    end
    return body
end

return UI
