--[[--
Tracking kept on the e-reader. Each title's status, chapter and score are saved here (exia/tracking.json), so the
Tracking page opens at once and changes work while the phone is away. A change waits here and goes to Exia on the
phone the next time it answers; Exia on the phone sends it on to AniList, MyAnimeList and Kitsu. What the phone says
back then becomes what's saved, unless the title was changed again here in the meantime.
--]]

local Api = require("exia_api")
local Library = require("exia_library")
local logger = require("logger")
local socket_url = require("socket.url")
local util = require("util")

local Tracking = { data = nil }

-- The phone's names for manga statuses, until it says otherwise.
local STATUSES = {
    { id = "current", title = "Reading" }, { id = "planning", title = "Plan to Read" },
    { id = "completed", title = "Completed" }, { id = "paused", title = "Paused" },
    { id = "dropped", title = "Dropped" }, { id = "repeating", title = "Rereading" },
}

local function file() return Library.root .. "/tracking.json" end

function Tracking:load()
    if not self.data then
        local data = Library.read_json(file()) or {}
        data.items = type(data.items) == "table" and data.items or {}
        self.data = data
    end
    return self.data
end

function Tracking:save()
    if not self.data then return end
    util.makePath(Library.root)
    Library.write_json(file(), self.data)
end

--- The last chapter finished here, which a list starts from and moves on with.
function Tracking.lastRead(group)
    local best = 0
    for _, chapter in ipairs(group and group.chapters or {}) do
        local number = tonumber(chapter.number) or 0
        if chapter.progress and chapter.progress.finished and number > best then best = math.floor(number) end
    end
    return best
end

local function group_for(item)
    for _, group in ipairs(Library.series or {}) do
        if group.item == item then return group end
    end
end

--- What the Tracking page shows: the phone's last answer with the changes made here on top. A title the phone never
--- answered about starts from the chapters read here. `known` says whether the phone ever answered about it,
--- `waiting` whether changes are still to go.
function Tracking:view(item, read)
    local data = self:load()
    local entry = data.items[item] or {}
    local info = {}
    for key, value in pairs(type(entry.info) == "table" and entry.info or {}) do info[key] = value end
    local known = entry.info ~= nil
    if type(info.statuses) ~= "table" or #info.statuses == 0 then info.statuses = data.statuses or STATUSES end
    if info.signedIn == nil then info.signedIn = data.signedIn end
    if not known then
        info.tracking = false
        info.status = "current"
        info.progress = read or 0
        info.score = 0
        -- The services signed in on the phone, so a new title can still be added to them.
        local services = {}
        for _, service in ipairs(data.services or {}) do
            table.insert(services, { id = service.id, name = service.name, state = "notListed" })
        end
        info.services = services
    end
    info.services = type(info.services) == "table" and info.services or {}
    local pending = entry.pending
    if pending then
        if pending.start then info.tracking = true end
        if pending.status then info.status = pending.status end
        if pending.progress then info.progress = pending.progress end
        if pending.score then info.score = pending.score end
    end
    -- Chapters finished here count before the phone hears about them.
    if info.tracking and (read or 0) > (tonumber(info.progress) or 0) and not (pending and pending.progress) then
        info.progress = read
    end
    info.known = known
    info.waiting = pending ~= nil
    return info
end

--- "Reading · Ch. 12" for the series page; nil when it isn't tracked.
function Tracking:summary(item, read)
    local info = self:view(item, read)
    if not info.tracking then return nil end
    local status
    for _, s in ipairs(info.statuses) do if s.id == info.status then status = s.title end end
    local progress = tonumber(info.progress) or 0
    if progress > 0 then return string.format("%s · Ch. %d", status or "", progress) end
    return status
end

--- Saves a change here, with the same rules as the phone's Tracking sheet: reaching the total completes the title,
--- a chapter on a planned or paused title starts it, and Completed fills in the total.
function Tracking:edit(item, change, read)
    local data = self:load()
    local view = self:view(item, read)
    local entry = data.items[item] or {}
    data.items[item] = entry
    if not entry.pending and type(entry.info) == "table" then
        -- What the phone last said, so a change made on the phone meanwhile isn't undone by this one (Exia on the
        -- phone keeps whichever side changed a field last it knows of).
        entry.base = { status = entry.info.status, progress = tonumber(entry.info.progress), score = tonumber(entry.info.score) }
    end
    entry.pending = entry.pending or {}
    local pending = entry.pending
    for key, value in pairs(change) do pending[key] = value end
    local total = tonumber(view.total) or 0
    if change.progress then
        local status = pending.status or view.status
        if total > 0 and change.progress >= total and status ~= "completed" then
            pending.status = "completed"
        elseif change.progress > 0 and (status == "planning" or status == "paused") then
            pending.status = "current"
        end
    end
    if change.status == "completed" and total > 0 then
        pending.progress = math.max(tonumber(pending.progress or view.progress) or 0, total)
    end
    entry.changed = os.time()
    self:save()
end

--- Keeps what the phone said about a title. A "loading" or "offline" answer (the phone is still looking the title up,
--- or AniList and the rest didn't answer it) leaves the saved copy as it was.
function Tracking:store(item, reply)
    local data = self:load()
    if type(reply.statuses) == "table" and #reply.statuses > 0 then data.statuses = reply.statuses end
    if reply.signedIn ~= nil then data.signedIn = reply.signedIn == true end
    if type(reply.services) == "table" then
        local services = {}
        for _, service in ipairs(reply.services) do table.insert(services, { id = service.id, name = service.name }) end
        data.services = services
    end
    if reply.phase ~= nil and reply.phase ~= "ready" then return end
    local entry = data.items[item] or {}
    data.items[item] = entry
    entry.info = {
        tracking = reply.tracking == true, status = reply.status, progress = tonumber(reply.progress) or 0,
        score = tonumber(reply.score) or 0, total = tonumber(reply.total), services = reply.services,
        statuses = reply.statuses, signedIn = reply.signedIn,
    }
    entry.at = os.time()
end

--- Asks the phone about a title. Returns the answer's phase ("ready", "loading", "offline"), "locked" without the
--- pass, or nil when the phone didn't answer. Quick: the phone answers within a few seconds either way.
function Tracking:fetch(item, read)
    local path = string.format("/tracking?item=%s&read=%d", socket_url.escape(item), read or 0)
    local code, reply = Api:request("GET", path, nil, { block = 4, total = 7 })
    if code == 402 then return "locked" end
    if code ~= 200 or type(reply) ~= "table" then return nil end
    self:store(item, reply)
    self:save()
    return reply.phase or "ready"
end

function Tracking:hasWaiting()
    for _, entry in pairs(self:load().items) do
        if entry.pending then return true end
    end
    return false
end

--- Sends the changes waiting here. A title the phone is still looking up stays waiting and goes next time; one the
--- phone doesn't know any more is dropped. Returns true when a change went through.
function Tracking:flush()
    local data = self:load()
    local sent, changed = false, false
    for item, entry in pairs(data.items) do
        if entry.pending then
            local body = { item = item, read = Tracking.lastRead(group_for(item)), base = entry.base }
            for key, value in pairs(entry.pending) do body[key] = value end
            if type(body.services) == "table" then body.services = Api.array(body.services) end
            local code, reply = Api:request("POST", "/tracking", body, { block = 4, total = 8 })
            if code == 200 and type(reply) == "table" and reply.accepted ~= false then
                entry.pending = nil
                entry.base = nil
                self:store(item, reply)
                sent, changed = true, true
            elseif code == 404 then
                logger.warn("Exia: the phone doesn't know", item, "any more; dropping its tracking change")
                entry.pending = nil
                entry.base = nil
                changed = true
            elseif code == nil then
                -- The phone went away: the rest waits too.
                break
            end
        end
    end
    if changed then self:save() end
    return sent
end

return Tracking
