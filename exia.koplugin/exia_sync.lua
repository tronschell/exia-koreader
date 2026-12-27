--[[--
Keeps the Kindle and Exia on the phone in step: tells the phone what's here and what was read, and collects the
chapters the phone has ready.
--]]

local Api = require("exia_api")
local Device = require("device")
local Here = require("exia_device")
local Library = require("exia_library")
local NetworkMgr = require("ui/network/manager")
local UIManager = require("ui/uimanager")
local logger = require("logger")
local lfs = require("libs/libkoreader-lfs")
local ltn12 = require("ltn12")
local socket = require("socket")

local Sync = {
    connected = false,
    locked = false,
    ready = 0,
    waiting = 0,
    also_phone = "ask",
    listeners = {},
    receiving = nil, -- { id, label, series, bytes, total, started, offset }
    received = {},   -- ids collected this session
    unconfirmed = {}, -- ids collected whose "received" the phone hasn't heard yet
    tries = {},      -- failed tries per id this session
    failures = 0,
    rate = nil,
    ranges = false,  -- the phone resumes files that broke off (Exia 1.6.4 on)
    full = nil,      -- bytes a chapter needs when the e-reader ran out of room for it
}

--- Room kept free beside a chapter, for KOReader's own notes, covers and settings: a full Kindle can't even save those.
local SPARE = 20 * 1024 * 1024
--- A chapter that fails this many times in a row is left for this session (the phone may have a bad file).
local MAX_TRIES = 5

function Sync:listen(id, callback) self.listeners[id] = callback end
function Sync:unlisten(id) self.listeners[id] = nil end

function Sync:notify(what)
    for _, callback in pairs(self.listeners) do
        local ok, err = pcall(callback, what)
        if not ok then logger.warn("Exia: listener failed", err) end
    end
end

--- Tells the phone what's on the Kindle and what was read since. Returns true when the phone answered.
function Sync:status(quick)
    if not Api:isPaired() then
        self.connected = false
        return false
    end
    local pending = Library:pendingProgress()
    local usage = Library:usage()
    local was = self.connected
    -- The chapter list goes when it changed, after reconnecting, when the phone asks, or every two minutes; the
    -- check-ins in between stay small.
    local now = os.time()
    local send_chapters = not was or self.chapters_version ~= Library.version or now - (self.chapters_at or 0) > 120
    local version = Library.version
    local code, reply = Api:request("POST", "/status", {
        name = Api:deviceName(),
        model = Device.model or Here.noun(),
        family = Here.family(),
        free = usage.free,
        rightToLeft = Api:rightToLeft(),
        chapters = send_chapters and Api.array(Library:keys()) or nil,
        progress = Api.array(pending),
    }, { block = quick and 1 or 2, total = quick and 3 or 6 })
    if code == 200 and type(reply) == "table" then
        self.connected, self.locked, self.failures = true, false, 0
        self.relocate_every = nil
        if send_chapters then self.chapters_version, self.chapters_at = version, now end
        if reply.needsChapters then self.chapters_version = nil end
        self.ready = tonumber(reply.ready) or 0
        self.waiting = tonumber(reply.waiting) or 0
        self.ranges = reply.ranges == true
        self.also_phone = reply.alsoPhone or "ask"
        if reply.phone then Api:set("phone_name", reply.phone) end
        if #pending > 0 then Library:markSent(pending) end
        -- Chapters read on the phone count here too.
        if Library:applyPhoneProgress(reply.progress) then self:notify("progress") end
    elseif code == 401 then
        -- The phone forgot this e-reader (Api:forgotten said so and dropped the token): pair again. Still paired, it
        -- was another phone at the old address: look for the right one.
        self.connected = false
        if Api:isPaired() then self.failures = self.failures + 1 end
    elseif code == 402 then
        self.connected, self.locked = true, true
    else
        self.connected = false
        self.failures = self.failures + 1
    end
    Api.connected = self.connected
    if was ~= self.connected then self:notify("connection") end
    return self.connected
end

-- Polling --------------------------------------------------------------------------------------------------------

function Sync:schedule(seconds)
    UIManager:unschedule(self.tick_fn)
    UIManager:scheduleIn(seconds, self.tick_fn)
end

--- Checks in with the phone while Exia's home is open. Backs off while the phone is away so taps stay quick.
function Sync:start()
    self.running = true
    self.tick_fn = self.tick_fn or function() self:tick() end
    self:schedule(0.5)
end

function Sync:stop()
    self.running = false
    if self.tick_fn then UIManager:unschedule(self.tick_fn) end
end

function Sync:tick()
    if not self.running then return end
    if not Api:isPaired() or not NetworkMgr:isConnected() then
        if self.connected then
            self.connected = false
            self:notify("connection")
        end
        return self:schedule(30)
    end
    self:status(true)
    -- Chapters that landed while the phone didn't hear about it: tell it now, so its Sending screen finishes.
    if self.connected and next(self.unconfirmed) then self:confirmWaiting() end
    -- Out of room: wait until some is freed (Storage, or chapters deleted) before collecting again.
    if self.full and (Library:usage().free or 0) >= self.full then self.full = nil end
    if self.connected and not self.locked and self.ready > 0 and not self.receiving and not self.full then
        self:collect()
    end
    -- The phone stopped answering at its address: it may have a new one. Look for it in the background, without
    -- holding up the screen.
    if not self.connected and self.failures >= 2 and os.time() - (self.relocated_at or 0) >= (self.relocate_every or 90) then
        self.relocated_at = os.time()
        -- Less often the longer the phone stays away (Exia closed there): 90 s, then 3, 6 and at most 10 minutes.
        self.relocate_every = math.min((self.relocate_every or 45) * 2, 600)
        Api:relocate(function(found) if found then self:poke() end end)
    end
    -- Tracking changes made on the e-reader while the phone was away go now; at most every 20 s, since the phone
    -- may still be looking a title up and ask for it again.
    if self.connected and not self.locked and not self.collecting then
        local Tracking = require("exia_tracking")
        if Tracking:hasWaiting() and os.time() - (self.tracking_at or 0) >= 20 then
            self.tracking_at = os.time()
            if Tracking:flush() then self:notify("tracking") end
        end
    end
    -- Exia for KOReader updates itself from the phone over the Wi-Fi: asked when KOReader starts, then every six hours.
    if self.connected and not self.collecting and not self.receiving then
        local SelfUpdate = require("exia_selfupdate")
        SelfUpdate:run()
        SelfUpdate:offer()
    end
    -- While the phone is converting chapters, check every 2 s so they're collected as soon as each is ready; otherwise
    -- every 8 s, so a send started on the phone begins quickly.
    -- Away, it backs off to once a minute: soon enough that opening Exia on the phone is all it takes.
    local wait = self.connected and (self.waiting > 0 and 2 or 8) or math.min(15 * 2 ^ math.max(0, math.min(self.failures - 1, 2)), 60)
    self:schedule(wait)
end

--- A user action (opening a screen, tapping the pill) checks right away.
function Sync:poke()
    if self.running then self:schedule(0.1) end
end

-- Receiving ------------------------------------------------------------------------------------------------------

function Sync:queue()
    local code, list = Api:request("GET", "/queue", nil, { block = 2, total = 5 })
    if code == 200 and type(list) == "table" then return list end
    return nil
end

local function read_marker(path)
    local handle = io.open(path, "rb")
    if not handle then return nil end
    local text = handle:read("*a")
    handle:close()
    return text
end

local function write_marker(path, id)
    local handle = io.open(path, "wb")
    if not handle then return end
    handle:write(id)
    handle:close()
end

--- The e-reader ran out of room for a chapter: say so once, and collect again when there's room (Storage frees some).
function Sync:outOfRoom(item, need)
    logger.warn("Exia: not enough room for", item.series, item.label, need)
    local first = not self.full
    self.full = need
    self:notify("full")
    if first then
        local InfoMessage = require("ui/widget/infomessage")
        UIManager:show(InfoMessage:new{
            text = string.format("This %s is out of room for %s · %s. Free some in Storage, and Exia carries on.",
                Here.inSentence(), item.series or "", item.label or ""),
            timeout = 6,
        })
    end
end

--- Tells the phone a chapter landed. Returns true once it heard (or no longer knows the chapter).
function Sync:confirm(id)
    local code = Api:request("POST", "/received", { id = id }, { block = 2, total = 5 })
    if code == 200 or code == 404 then
        self.unconfirmed[id] = nil
        return true
    end
    self.unconfirmed[id] = true
    return false
end

function Sync:confirmWaiting()
    for id in pairs(self.unconfirmed) do
        if not self:confirm(id) then return end
    end
end

--- Downloads one chapter the phone has ready. Returns true when it landed in the library. A transfer that breaks off
--- (the Wi-Fi drops, the phone sleeps or goes to another app) keeps what came, and the next try picks up there.
function Sync:receive(item)
    local entry = item.entry
    if type(entry) ~= "table" then return false end
    local total = tonumber(item.bytes) or 0
    local dir, file, stem = Library:destination(entry)
    local path = dir .. "/" .. file
    local part = path .. ".part"
    local marker = part .. ".id"
    -- The same file from the same send, and a phone that can resume: carry on from what's here.
    local offset = 0
    if self.ranges and read_marker(marker) == item.id then
        offset = lfs.attributes(part, "size") or 0
        if total > 0 and offset >= total then offset = 0 end
    end
    -- Not enough room: stop instead of filling the e-reader.
    local free = Library:usage().free or 0
    local need = math.max(0, total - offset) + SPARE
    if free > 0 and free < need then
        self:outOfRoom(item, need)
        return false
    end
    local handle = io.open(part, offset > 0 and "ab" or "wb")
    if not handle then return false end
    if offset == 0 then write_marker(marker, item.id) end
    self.receiving = { id = item.id, label = item.label, series = item.series, bytes = offset, offset = offset,
                       total = total, started = socket.gettime() }
    self:notify("receiving")
    local last = socket.gettime()
    local write_failed = false
    local sink = function(chunk)
        if chunk then
            -- A write that fails (the storage filled up after all) stops the transfer instead of saving half a file.
            if not handle:write(chunk) then
                write_failed = true
                return nil, "write failed"
            end
            local r = self.receiving
            r.bytes = r.bytes + #chunk
            -- E-ink redraws are slow: update the bar at most every 1.5 s.
            local now = socket.gettime()
            if now - last >= 1.5 then
                last = now
                self:notify("bytes")
            end
        end
        return 1
    end
    local code = Api:request("GET", "/file?id=" .. item.id, nil, {
        sink = sink, block = 15, total = 900,
        headers = offset > 0 and { Range = "bytes=" .. tostring(offset) .. "-" } or nil,
    })
    pcall(function() handle:close() end)
    local got = self.receiving.bytes - offset
    local elapsed = math.max(socket.gettime() - self.receiving.started, 0.01)
    local size = lfs.attributes(part, "size") or 0
    -- 206 carries the rest; a 200 to a resumed try carries the whole file again after what was here, so start over.
    local whole = (code == 206 and offset > 0) or (code == 200 and offset == 0)
    local complete = whole and not write_failed and size > 0 and (total == 0 or size == total)
    if not complete then
        local resumable = self.ranges and not write_failed and code == nil and (total == 0 or size < total)
        if not resumable then
            os.remove(part)
            os.remove(marker)
        end
        if write_failed then self:outOfRoom(item, math.max(0, total - offset) + SPARE) end
        self.tries[item.id] = (self.tries[item.id] or 0) + 1
        self.receiving = nil
        self:notify("failed")
        return false
    end
    self.tries[item.id] = nil
    if got > 0 then self.rate = got / elapsed end
    os.remove(path)
    os.rename(part, path)
    os.remove(marker)
    -- The cover for Exia's library, from the chapter's volume.
    local has_cover = false
    if entry.cover then
        local cover = dir .. "/" .. stem .. ".jpg"
        local out = io.open(cover, "wb")
        if out then
            local cover_code = Api:request("GET", "/cover?id=" .. item.id, nil,
                { sink = ltn12.sink.file(out), block = 4, total = 15 })
            has_cover = cover_code == 200 and (lfs.attributes(cover, "size") or 0) > 0
            if not has_cover then os.remove(cover) end
        end
    end
    Library:addEntry(entry, dir, file, stem, has_cover)
    self.received[item.id] = true
    self:confirm(item.id)
    self.received_list = self.received_list or {}
    table.insert(self.received_list, { series = item.series, label = item.label })
    self.receiving = nil
    self:notify("received")
    return true
end

--- Collects everything the phone has ready, one chapter at a time so the screen updates in between. A chapter that
--- doesn't come through ends the round; the next check-in starts another once the phone answers, and resumes it.
function Sync:collect()
    if self.collecting then return end
    self.collecting = true
    local got = 0
    local function finish(changed)
        self.collecting = false
        if changed then
            Library:scan()
            self:notify("done")
            -- Tell the phone straight away so its Sending screen finishes.
            self:status(true)
        end
    end
    local function step()
        if not self.collecting then return end
        local list = self:queue()
        if not list then return finish(got > 0) end
        local next_item
        for _, item in ipairs(list) do
            local collectable = type(item.entry) == "table" and (item.state == "ready" or item.state == "sending")
            if collectable and self.received[item.id] then
                -- Here already, but the phone still waits for word of it.
                self:confirm(item.id)
            elseif collectable and (self.tries[item.id] or 0) < MAX_TRIES and not next_item then
                next_item = item
            end
        end
        if not next_item or self.full then return finish(got > 0) end
        if not self:receive(next_item) then
            finish(got > 0)
            -- The pill stops saying Receiving.
            if got == 0 then self:notify("connection") end
            return
        end
        got = got + 1
        UIManager:nextTick(step)
    end
    UIManager:nextTick(step)
end

function Sync:stopCollecting()
    self.collecting = false
end

return Sync
