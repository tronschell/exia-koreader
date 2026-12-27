--[[--
Keeps Kindle updates off. An update from Amazon replaces the Kindle's software and removes KOReader (and Exia with
it), so Exia blocks them unless the person allows them in Settings: the two programs that download and install
updates are renamed so the Kindle can't run them. Allowing updates puts them back.
--]]

local Api = require("exia_api")
local lfs = require("libs/libkoreader-lfs")
local logger = require("logger")

local Updates = {}

local programs = { "/usr/bin/otaupd", "/usr/bin/otav3" }

local function exists(path) return lfs.attributes(path, "mode") ~= nil end

--- Whether the person wants updates blocked (the default).
function Updates.wanted()
    return Api:get("block_updates", true) ~= false
end

--- Whether every updater on this Kindle is already renamed.
function Updates.blocked()
    for _, path in ipairs(programs) do
        if exists(path) then return false end
    end
    return true
end

--- Renames the updaters (block) or puts them back (allow). Returns true when the Kindle is as asked.
local function rename(block)
    local moves = {}
    for _, path in ipairs(programs) do
        local from, to = path, path .. ".bck"
        if not block then from, to = to, from end
        if exists(from) and not exists(to) then
            table.insert(moves, string.format("mv '%s' '%s'", from, to))
        end
    end
    if #moves == 0 then return true end
    -- The system partition is read-only; open it for the rename and close it again.
    local script = "mntroot rw >/dev/null 2>&1; " .. table.concat(moves, "; ") .. "; mntroot ro >/dev/null 2>&1"
    local ok = os.execute(script)
    if ok ~= 0 and ok ~= true then logger.warn("Exia: updater rename exited", ok) end
    for _, path in ipairs(programs) do
        local present = exists(path)
        if block and present then return false end
    end
    return true
end

function Updates.set(block)
    Api:set("block_updates", block)
    return rename(block)
end

--- At start: block again if the setting is on and something put an updater back.
function Updates.apply()
    if Updates.wanted() and not Updates.blocked() then rename(true) end
end

return Updates
