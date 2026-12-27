--[[--
Exia for KOReader: a home for the manga Exia on the phone sends to this Kindle.

Opens over KOReader's file browser when KOReader starts (and again after a chapter closes), keeps reading progress
for Exia's chapters, and hands it back to the phone.
--]]

local Device = require("device")
local Dispatcher = require("dispatcher")
local Event = require("ui/event")
local UIManager = require("ui/uimanager")
local WidgetContainer = require("ui/widget/container/widgetcontainer")
local logger = require("logger")
local _ = require("gettext")

local Api = require("exia_api")
local Library = require("exia_library")
local UI = require("exia_ui")

-- Lives as long as KOReader does, across the file browser and the reader.
local State = { started = false, reopen = false }

local Exia = WidgetContainer:extend{
    name = "exia",
    is_doc_only = false,
}

function Exia:onDispatcherRegisterActions()
    Dispatcher:registerAction("exia_home", {
        category = "none", event = "ExiaHome", title = _("Exia home"), general = true,
    })
end

function Exia:init()
    UI.path = self.path
    require("exia_selfupdate").path = self.path
    UI.controller = self
    pcall(function() require("exia_sleep").install(UI, Api) end)
    self:onDispatcherRegisterActions()
    self.ui.menu:registerToMainMenu(self)
    if self.ui.document then return end
    -- The file browser: open Exia's home at start, and when coming back from one of its chapters.
    local first = not State.started
    State.started = true
    if first and Device:isKindle() then
        -- Exia in the Kindle's own library, so it opens with one tap even without KUAL. Copied once; if the person
        -- deletes it, it stays deleted.
        UIManager:nextTick(function() pcall(function() self:installLauncher() end) end)
    end
    if first and Device:isKindle() and Api:get("block_updates", true) then
        -- Kindle updates remove KOReader; keep them off unless the person allowed them in Exia's Settings.
        UIManager:nextTick(function() pcall(function() require("exia_updates").apply() end) end)
    end
    if (first and Api:get("open_on_start", true)) or State.reopen then
        State.reopen = false
        UIManager:nextTick(function() UI.home() end)
    end
end

function Exia:installLauncher()
    if Api:get("launcher_installed") then return end
    local lfs = require("libs/libkoreader-lfs")
    local target = "/mnt/us/documents/Exia.sh"
    if lfs.attributes(target, "mode") == nil then
        local source = io.open(self.path .. "/Exia.sh", "rb")
        if not source then return end
        local text = source:read("*a")
        source:close()
        local out = io.open(target, "wb")
        if not out then return end
        out:write(text)
        out:close()
    end
    Api:set("launcher_installed", true)
end

function Exia:addToMainMenu(menu_items)
    menu_items.exia = {
        text = _("Exia"),
        sorting_hint = "main",
        callback = function() self:onExiaHome() end,
    }
end

function Exia:onExiaHome()
    if self.ui.document then
        -- From a book: close it and land on Exia's home.
        State.reopen = true
        self.ui:handleEvent(Event:new("Home"))
    else
        UI.home()
    end
    return true
end

--- Opens one of Exia's chapters, turning pages the way Exia's Settings say (right to left unless switched).
function Exia:openChapter(entry)
    if not entry or not entry.path then return end
    UI.closeAll()
    State.reopen = true
    local ok, DocSettings = pcall(require, "docsettings")
    if ok and DocSettings then
        pcall(function()
            local settings = DocSettings:open(entry.path)
            local dirty = false
            local rtl = Api:rightToLeft()
            if settings:readSetting("inverse_reading_order") ~= rtl then
                settings:saveSetting("inverse_reading_order", rtl)
                dirty = true
            end
            -- Read further on the phone: open on that page.
            local p = Library:progressFor(entry.key or Library.key(entry.item, entry.unit))
            if p and p.phone and not p.finished and (p.page or 0) > 0 and settings:readSetting("last_page") ~= p.page then
                settings:saveSetting("last_page", p.page)
                dirty = true
            end
            if dirty then settings:flush() end
        end)
    end
    local ReaderUI = require("apps/reader/readerui")
    ReaderUI:showReader(entry.path)
end

--- Opens one of the Kindle's own books in KOReader; closing it comes back to Exia's home.
function Exia:openBook(path)
    if not path then return end
    UI.closeAll()
    State.reopen = true
    local ok, DocSettings = pcall(require, "docsettings")
    if ok and DocSettings then
        pcall(function()
            local settings = DocSettings:open(path)
            if Api:directionForBooks() then
                -- Page Direction covers Kindle Books too; remember Exia set it, so switching off puts it back.
                local rtl = Api:rightToLeft()
                if settings:readSetting("inverse_reading_order") ~= rtl or not settings:readSetting("exia_direction") then
                    settings:saveSetting("inverse_reading_order", rtl)
                    settings:saveSetting("exia_direction", true)
                    settings:flush()
                end
            elseif settings:readSetting("exia_direction") then
                settings:delSetting("exia_direction")
                settings:delSetting("inverse_reading_order")
                settings:flush()
            end
        end)
    end
    local ReaderUI = require("apps/reader/readerui")
    ReaderUI:showReader(path)
end

-- Reading progress -----------------------------------------------------------------------------------------------

function Exia:onReaderReady()
    if not self.ui.document then return end
    Library:scanIfStale(30)
    self.entry = Library:entryForFile(self.ui.document.file)
    self.turns = 0
    if self.entry then State.reopen = true end
end

function Exia:onPageUpdate(page)
    if not self.entry or not page then return end
    local pages = self.ui.document:getPageCount() or 0
    if pages <= 0 then return end
    local finished = Library:record(self.entry, page, pages)
    self.turns = (self.turns or 0) + 1
    if finished or self.turns % 5 == 0 then Library:saveProgress() end
end

function Exia:onCloseDocument()
    if not self.entry then return end
    Library:saveProgress()
    Library:writeState()
    Library.scanned_at = 0
    State.reopen = true
end

function Exia:onSuspend()
    if self.entry then Library:saveProgress() end
end

function Exia:onResume()
    -- Back from sleep or from the cable: chapters (or the Kindle's own books) may have arrived.
    Library.scanned_at = 0
    require("exia_kindlebooks"):invalidate()
    local top = UI.top and UI.top()
    if top and top.reload then
        local ok, err = pcall(function() top:reload() end)
        if not ok then logger.warn("Exia: reload failed", err) end
    end
end

return Exia
