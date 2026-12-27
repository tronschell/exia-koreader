--[[--
Exia for KOReader keeps itself up to date over the Wi-Fi. Exia on the phone carries the newest Exia for KOReader; when
it's newer than this one, its files come across into a folder beside this one, each checked against its hash, and the
two folders swap names. KOReader picks it up when it restarts, which Exia offers once nobody is reading.

KOReader only loads folders ending in .koplugin, so exia.koplugin.new and exia.koplugin.old are never loaded.
--]]

local Api = require("exia_api")
local Device = require("device")
local lfs = require("libs/libkoreader-lfs")
local logger = require("logger")
local ltn12 = require("ltn12")
local socket_url = require("socket.url")
local util = require("util")

local SelfUpdate = {
    path = nil,       -- this plugin's folder, set by main.lua
    checked_at = nil, -- the last time the phone was asked
    ready = nil,      -- the version waiting for a restart
    offered = false,
}

local CHECK_EVERY = 6 * 3600
--- After an update that didn't come through (the Wi-Fi dropped, the phone went away), the next try is this soon.
local RETRY_AFTER = 15 * 60

--- True when version `a` ("1.10") is newer than `b` ("1.9").
function SelfUpdate.newer(a, b)
    local pa, pb = {}, {}
    for n in tostring(a or ""):gmatch("%d+") do pa[#pa + 1] = tonumber(n) end
    for n in tostring(b or ""):gmatch("%d+") do pb[#pb + 1] = tonumber(n) end
    for i = 1, math.max(#pa, #pb) do
        local x, y = pa[i] or 0, pb[i] or 0
        if x ~= y then return x > y end
    end
    return false
end

local function read_version(dir)
    local handle = io.open(dir .. "/_meta.lua", "rb")
    if not handle then return nil end
    local text = handle:read("*a")
    handle:close()
    return text and text:match('version%s*=%s*"([^"]+)"')
end

--- The version running now (or already swapped in, waiting for a restart).
function SelfUpdate:current()
    return self.ready or (self.path and read_version(self.path))
end

local function purge(dir)
    if lfs.attributes(dir, "mode") ~= "directory" then return end
    local ok, err = pcall(function() require("ffi/util").purgeDir(dir) end)
    if not ok then logger.warn("Exia: couldn't remove", dir, err) end
end

local function safe(rel)
    return type(rel) == "string" and rel ~= "" and rel:sub(1, 1) ~= "/" and not rel:find("%.%.")
end

--- Asks the phone which Exia for KOReader it carries: when KOReader starts and every six hours after. Returns the
--- phone's list of files when its version is newer than this one.
function SelfUpdate:check()
    if not self.path or self.ready then return nil end
    if self.checked_at and os.time() - self.checked_at < CHECK_EVERY then return nil end
    self.checked_at = os.time()
    local code, reply = Api:request("GET", "/plugin", nil, { block = 3, total = 6 })
    if code ~= 200 or type(reply) ~= "table" or type(reply.files) ~= "table" or #reply.files == 0 then return nil end
    local mine = self:current()
    if not (mine and SelfUpdate.newer(reply.version, mine)) then return nil end
    return reply
end

--- Downloads the phone's version beside this one and swaps it in. Returns true when it's in place.
function SelfUpdate:install(manifest)
    local root = self.path:gsub("/+$", "")
    local staging, old = root .. ".new", root .. ".old"
    purge(staging)
    purge(old)
    -- Room for the new copy beside this one (and some to spare).
    local need = 2 * 1024 * 1024
    for _, file in ipairs(manifest.files) do need = need + (tonumber(file.size) or 0) end
    local disk = util.diskUsage(root) or {}
    if disk.available and disk.available < need then
        logger.warn("Exia: not enough room to update", disk.available, need)
        return false
    end
    for _, file in ipairs(manifest.files) do
        local rel = file.path
        if not safe(rel) then
            logger.warn("Exia: skipping an update with a strange path", rel)
            purge(staging)
            return false
        end
        local target = staging .. "/" .. rel
        local dir = target:match("^(.*)/[^/]+$")
        if dir then util.makePath(dir) end
        local out = io.open(target, "wb")
        if not out then purge(staging) return false end
        local code = Api:request("GET", "/plugin/file?path=" .. socket_url.escape(rel), nil,
            { sink = ltn12.sink.file(out), block = 4, total = 30 })
        pcall(function() out:close() end)
        if code ~= 200 or type(file.sha256) ~= "string" or Api.fileHash(target) ~= file.sha256 then
            logger.warn("Exia: update file didn't arrive whole", rel, code)
            purge(staging)
            return false
        end
    end
    if read_version(staging) ~= manifest.version then purge(staging) return false end
    -- Everything of this version gets loaded before the swap: a part loaded later would come from the new folder and
    -- mix two versions until KOReader restarts.
    for name in lfs.dir(root) do
        local module = name:match("^(exia_[%w_]+)%.lua$")
        if module and not package.loaded[module] then pcall(require, module) end
    end
    -- The swap: this folder steps aside, the new one takes its name, and the old one goes.
    if not os.rename(root, old) then purge(staging) return false end
    if not os.rename(staging, root) then
        os.rename(old, root)
        purge(staging)
        return false
    end
    purge(old)
    self.ready = manifest.version
    logger.info("Exia: updated Exia for KOReader to", manifest.version)
    return true
end

--- Checks and updates from Sync's tick. Quiet when there's nothing new or the phone doesn't answer.
function SelfUpdate:run()
    local ok, err = pcall(function()
        local manifest = self:check()
        if manifest and not self:install(manifest) then
            -- Try again in a quarter of an hour rather than in six.
            self.checked_at = os.time() - CHECK_EVERY + RETRY_AFTER
        end
    end)
    if not ok then
        logger.warn("Exia: update check failed", err)
        self.checked_at = os.time() - CHECK_EVERY + RETRY_AFTER
    end
    return self.ready ~= nil
end

--- Once the new version is in place and nobody is reading, offers to restart KOReader into it.
function SelfUpdate:offer()
    if not self.ready or self.offered then return end
    local ReaderUI = package.loaded["apps/reader/readerui"]
    if ReaderUI and ReaderUI.instance then return end
    self.offered = true
    local UIManager = require("ui/uimanager")
    if Device:canRestart() then
        local ConfirmBox = require("ui/widget/confirmbox")
        UIManager:show(ConfirmBox:new{
            text = string.format("Exia %s is here. Restart KOReader to use it?", self.ready),
            ok_text = "Restart",
            cancel_text = "Later",
            ok_callback = function() UIManager:restartKOReader() end,
        })
    else
        local InfoMessage = require("ui/widget/infomessage")
        UIManager:show(InfoMessage:new{
            text = string.format("Exia %s is here. It opens the next time KOReader starts.", self.ready),
            timeout = 5,
        })
    end
end

return SelfUpdate
