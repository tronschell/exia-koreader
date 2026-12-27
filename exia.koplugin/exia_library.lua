--[[--
Exia's library on the e-reader: the chapters in exia/library (/mnt/us/exia/library on a Kindle), what was read, and
the storage they take.

Each chapter is a file with two neighbours that share its name: a .json that says what it is (series, chapter, the
title's id on the phone) and a .jpg cover. Exia on the phone writes the same three files over the cable, so both
routes land in the same library.
--]]

local Device = require("device")
local lfs = require("libs/libkoreader-lfs")
local logger = require("logger")
local rapidjson = require("rapidjson")
local util = require("util")

local Library = {
    series = {},
    by_key = {},
    scanned_at = 0,
    progress = nil,
    -- Goes up whenever the set of chapters here changes, so the phone only gets the list when it's new.
    version = 0,
    -- Parsed sidecars by path, with the modification time and size they were read at: a rescan only reads the
    -- ones that changed, so it stays quick with hundreds of chapters.
    sidecars = {},
    usage_cache = nil,
    usage_at = 0,
    state_text = nil,
}

-- /mnt/us on a Kindle; beside KOReader's own data elsewhere (see exia_device).
Library.storage = require("exia_device").storage()
Library.root = Library.storage .. "/exia"
Library.folder = Library.root .. "/library"

local function read_json(path)
    local file = io.open(path, "rb")
    if not file then return nil end
    local text = file:read("*a")
    file:close()
    local ok, value = pcall(rapidjson.decode, text)
    if ok and type(value) == "table" then return value end
end

local function write_json(path, value)
    local ok, text = pcall(rapidjson.encode, value)
    if not ok then
        logger.warn("Exia: couldn't encode", path, text)
        return false
    end
    local temp = path .. ".tmp"
    local file = io.open(temp, "wb")
    if not file then return false end
    file:write(text)
    file:close()
    return os.rename(temp, path)
end

Library.read_json = read_json
Library.write_json = write_json

--- How long a chapter that arrived counts as new, until it's opened.
Library.NEW_FOR = 7 * 86400

function Library.key(item, unit)
    return tostring(item) .. "\31" .. tostring(unit)
end

--- The same folder name Exia on the phone uses over the cable.
function Library.folderName(series)
    local clean = tostring(series or ""):gsub("[%c/\\:%*%?\"<>|]", "-")
    if #clean > 80 then clean = clean:sub(1, 80) end
    clean = clean:gsub("^[%s%.]+", ""):gsub("[%s%.]+$", "")
    if clean == "" then return "Manga" end
    return clean
end

local function size_of(path)
    return lfs.attributes(path, "size") or 0
end

local function number_text(n)
    n = tonumber(n)
    if not n then return "" end
    if n == math.floor(n) then return string.format("%d", n) end
    return string.format("%g", n)
end
Library.number_text = number_text

-- Progress -------------------------------------------------------------------------------------------------------

function Library:loadProgress()
    if self.progress then return self.progress end
    self.progress = read_json(self.root .. "/progress.json") or {}
    return self.progress
end

function Library:saveProgress()
    if not self.progress then return end
    util.makePath(self.root)
    write_json(self.root .. "/progress.json", self.progress)
end

function Library:progressFor(key)
    return self:loadProgress()[key]
end

--- Records a page turn. Returns true when the chapter just finished.
function Library:record(entry, page, pages)
    local progress = self:loadProgress()
    local key = entry.key or Library.key(entry.item, entry.unit)
    local old = progress[key]
    local finished = pages > 0 and page >= pages
    if old and old.finished and not finished then
        -- Going back through a read chapter keeps it read, as on the phone.
        finished = true
    end
    progress[key] = {
        item = entry.item, unit = entry.unit, page = page, pages = pages, finished = finished,
        at = os.time(), sent = old and old.sent or 0,
    }
    self.last_key = key
    return finished and not (old and old.finished)
end

function Library:setFinished(entry, finished)
    local progress = self:loadProgress()
    local key = entry.key or Library.key(entry.item, entry.unit)
    local pages = entry.pages or 0
    progress[key] = {
        item = entry.item, unit = entry.unit, page = finished and pages or 0, pages = pages,
        finished = finished, at = os.time(), sent = 0,
    }
    self:saveProgress()
    self:writeState()
end

--- Progress the phone hasn't heard about yet.
function Library:pendingProgress()
    local list = {}
    for _, p in pairs(self:loadProgress()) do
        if (p.sent or 0) < (p.at or 0) and (p.pages or 0) > 0 then
            table.insert(list, {
                item = p.item, unit = p.unit, page = p.page, pages = p.pages,
                finished = p.finished and true or false, at = p.at,
            })
        end
    end
    return list
end

--- Progress from the phone (chapters read there): taken when it's newer than what this Kindle has, and marked as
--- already sent so it doesn't go back. The phone sends how far through (0-1), since a chapter split for the Kindle
--- can have more pages here. Returns true when anything changed.
function Library:applyPhoneProgress(list)
    if type(list) ~= "table" or #list == 0 then return false end
    local progress = self:loadProgress()
    local changed = false
    for _, p in ipairs(list) do
        local at = tonumber(p.at) or 0
        if type(p.item) == "string" and type(p.unit) == "string" and at > 0 then
            local key = Library.key(p.item, p.unit)
            local old = progress[key]
            local fraction = math.max(0, math.min(1, tonumber(p.fraction) or 0))
            local finished = p.finished == true
            if (not old or (old.at or 0) < at) and (finished or fraction > 0) and not (old and old.finished and not finished) then
                local entry = self.by_key[key]
                local pages = (entry and tonumber(entry.pages)) or (old and old.pages) or 0
                local page = finished and pages or math.max(1, math.floor(fraction * pages + 0.5))
                progress[key] = {
                    item = p.item, unit = p.unit, page = pages > 0 and page or 0, pages = pages,
                    finished = finished, at = at, sent = at, phone = true,
                }
                changed = true
            end
        end
    end
    if changed then
        self:saveProgress()
        self:writeState()
    end
    return changed
end

function Library:markSent(list)
    local progress = self:loadProgress()
    for _, sent in ipairs(list) do
        local p = progress[Library.key(sent.item, sent.unit)]
        if p and p.at == sent.at then p.sent = sent.at end
    end
    self:saveProgress()
end

-- Scanning -------------------------------------------------------------------------------------------------------

--- Reads every sidecar in the library. Cheap enough to run whenever Exia's home opens.
function Library:scan()
    local series, by_key, order, seen = {}, {}, {}, {}
    local progress = self:loadProgress()
    if lfs.attributes(self.folder, "mode") == "directory" then
        for name in lfs.dir(self.folder) do
            local dir = self.folder .. "/" .. name
            if name ~= "." and name ~= ".." and lfs.attributes(dir, "mode") == "directory" then
                for file in lfs.dir(dir) do
                    if file:sub(-5) == ".part" or file:sub(-8) == ".part.id" then
                        -- What's left of a transfer that never finished, kept two days for it to resume.
                        local stale = dir .. "/" .. file
                        if os.time() - (lfs.attributes(stale, "modification") or os.time()) > 2 * 86400 then os.remove(stale) end
                    elseif file:sub(-5) == ".json" and file:sub(1, 1) ~= "." then
                        local sidecar = dir .. "/" .. file
                        local attr = lfs.attributes(sidecar)
                        local cached = attr and self.sidecars[sidecar]
                        local entry
                        if cached and cached.modification == attr.modification and cached.size == attr.size then
                            entry = cached.entry
                        else
                            entry = read_json(sidecar)
                            if attr then
                                self.sidecars[sidecar] = { modification = attr.modification, size = attr.size, entry = entry }
                            end
                        end
                        seen[sidecar] = true
                        if entry and entry.item and entry.unit and entry.file then
                            local path = dir .. "/" .. entry.file
                            local bytes = size_of(path)
                            if bytes > 0 then
                                entry.key = entry.key or Library.key(entry.item, entry.unit)
                                entry.path = path
                                entry.sidecar = dir .. "/" .. file
                                entry.bytes = bytes
                                entry.number = tonumber(entry.number) or 0
                                -- When the source released it (from the phone), and when it landed here: chapters from
                                -- before Exia kept that go by the file's date.
                                entry.released = tonumber(entry.released)
                                entry.added = tonumber(entry.added) or lfs.attributes(path, "modification")
                                if entry.cover then
                                    local cover = dir .. "/" .. entry.cover
                                    entry.cover_path = lfs.attributes(cover, "mode") == "file" and cover or nil
                                end
                                local group = series[entry.item]
                                if not group then
                                    group = { item = entry.item, title = entry.series or name, author = entry.author,
                                              source = entry.source, chapters = {}, bytes = 0, folder = dir }
                                    series[entry.item] = group
                                    table.insert(order, group)
                                end
                                table.insert(group.chapters, entry)
                                group.bytes = group.bytes + bytes
                                by_key[entry.key] = entry
                            end
                        end
                    end
                end
            end
        end
    end
    for _, group in ipairs(order) do
        table.sort(group.chapters, function(a, b)
            if a.number ~= b.number then return a.number < b.number end
            return tostring(a.label) < tostring(b.label)
        end)
        local unread, read, last_at, current, fresh = 0, 0, 0, nil, 0
        local new_since = os.time() - Library.NEW_FOR
        for _, chapter in ipairs(group.chapters) do
            local p = progress[chapter.key]
            chapter.progress = p
            -- New: arrived in the last week and not opened yet (here or on the phone).
            chapter.new = not p and (chapter.added or 0) > new_since
            if chapter.new then fresh = fresh + 1 end
            if p and p.finished then
                read = read + 1
            else
                unread = unread + 1
            end
            if p and (p.at or 0) > last_at then
                last_at = p.at
                current = chapter
            end
        end
        group.unread, group.read, group.last_at, group.new = unread, read, last_at, fresh
        -- Where to pick up: the chapter being read, or the one after the last finished.
        if current and current.progress.finished then
            local next_chapter
            for i, chapter in ipairs(group.chapters) do
                if chapter == current then next_chapter = group.chapters[i + 1] break end
            end
            group.next = next_chapter
        else
            group.next = current
        end
        if not group.next then
            for _, chapter in ipairs(group.chapters) do
                if not (chapter.progress and chapter.progress.finished) then group.next = chapter break end
            end
        end
        -- The cover of the volume you're in, so long series change cover as you go.
        local shown = group.next or group.chapters[#group.chapters]
        group.cover_path = shown and shown.cover_path
        if not group.cover_path then
            for i = #group.chapters, 1, -1 do
                if group.chapters[i].cover_path then group.cover_path = group.chapters[i].cover_path break end
            end
        end
    end
    -- Most recently read first, then newest arrivals, then by title.
    table.sort(order, function(a, b)
        if a.last_at ~= b.last_at then return a.last_at > b.last_at end
        return tostring(a.title):lower() < tostring(b.title):lower()
    end)
    for path in pairs(self.sidecars) do
        if not seen[path] then self.sidecars[path] = nil end
    end
    local changed = false
    for key in pairs(by_key) do
        if not self.by_key[key] then changed = true break end
    end
    if not changed then
        for key in pairs(self.by_key) do
            if not by_key[key] then changed = true break end
        end
    end
    if changed then
        self.version = self.version + 1
        self.usage_at = 0
    end
    self.series, self.by_key, self.scanned_at = order, by_key, os.time()
    self:writeState()
    return order
end

function Library:scanIfStale(seconds)
    if os.time() - self.scanned_at > (seconds or 10) then self:scan() end
    return self.series
end

function Library:chapterCount()
    local count = 0
    for _ in pairs(self.by_key) do count = count + 1 end
    return count
end

function Library:keys()
    local keys = {}
    for key in pairs(self.by_key) do table.insert(keys, key) end
    return keys
end

function Library:entryForFile(path)
    if not path or not path:find(self.folder, 1, true) then return nil end
    for _, entry in pairs(self.by_key) do
        if entry.path == path then return entry end
    end
    -- Not scanned yet (opened from KOReader's file browser): read the sidecar beside it.
    local sidecar = path:gsub("%.[^./]+$", "") .. ".json"
    local entry = read_json(sidecar)
    if entry and entry.item and entry.unit then
        entry.key = entry.key or Library.key(entry.item, entry.unit)
        entry.path = path
        return entry
    end
end

--- The series a chapter belongs to and the chapter after it.
function Library:nextChapter(entry)
    for _, group in ipairs(self.series) do
        if group.item == entry.item then
            for i, chapter in ipairs(group.chapters) do
                if chapter.key == entry.key then return group.chapters[i + 1], group end
            end
            return nil, group
        end
    end
end

--- Where to pick up: the series read most recently that still has something to read.
function Library:continueEntry()
    for _, group in ipairs(self.series) do
        if group.last_at > 0 and group.next then return group.next, group end
    end
end

--- What the phone reads over the cable: the chapters here and the progress since.
function Library:writeState()
    if lfs.attributes(self.root, "mode") ~= "directory" then return end
    local progress = {}
    for _, p in pairs(self:loadProgress()) do
        if (p.pages or 0) > 0 then
            table.insert(progress, {
                item = p.item, unit = p.unit, page = p.page, pages = p.pages,
                finished = p.finished and true or false, at = p.at,
            })
        end
    end
    local keys = self:keys()
    table.sort(keys)
    table.sort(progress, function(a, b) return tostring(a.item) .. tostring(a.unit) < tostring(b.item) .. tostring(b.unit) end)
    -- Which e-reader this is, so the phone keeps each e-reader's list apart (the same id it pairs with).
    local state = { chapters = rapidjson.array(keys), progress = rapidjson.array(progress),
                    device = require("exia_api"):deviceId() }
    -- Flash wears with every write: only write when something changed.
    local ok, text = pcall(rapidjson.encode, state)
    if ok and text == self.state_text then return end
    if write_json(self.root .. "/state.json", state) and ok then self.state_text = text end
end

-- Receiving ------------------------------------------------------------------------------------------------------

--- Where a chapter from the phone goes, and its sidecar and cover beside it.
function Library:destination(entry)
    local dir = self.folder .. "/" .. Library.folderName(entry.series)
    util.makePath(dir)
    local file = entry.file
    if not file or file == "" or file:find("/", 1, true) then
        file = Library.folderName(tostring(entry.series) .. " - " .. tostring(entry.label)) .. ".cbz"
    end
    local stem = file:gsub("%.[^.]+$", "")
    return dir, file, stem
end

function Library:addEntry(entry, dir, file, stem, has_cover)
    entry.file = file
    entry.added = entry.added or os.time()
    entry.cover = has_cover and (stem .. ".jpg") or nil
    entry.key = entry.key or Library.key(entry.item, entry.unit)
    -- Strip what only lives in memory.
    local saved = {}
    for k, v in pairs(entry) do
        if k ~= "path" and k ~= "sidecar" and k ~= "bytes" and k ~= "progress" and k ~= "cover_path" then saved[k] = v end
    end
    write_json(dir .. "/" .. stem .. ".json", saved)
    self.scanned_at = 0
    self.usage_at = 0
end

--- Chapters that came before the phone sent release dates get them from Get Chapters' list. Returns true when any
--- changed.
function Library:fillReleased(item, chapters)
    local changed = false
    for _, chapter in ipairs(chapters or {}) do
        local released = tonumber(chapter.released)
        local entry = released and self.by_key[Library.key(item, chapter.unit)]
        if entry and not entry.released and entry.sidecar then
            local saved = read_json(entry.sidecar)
            if type(saved) == "table" then
                saved.released = released
                write_json(entry.sidecar, saved)
                entry.released = released
                changed = true
            end
        end
    end
    return changed
end

-- Deleting -------------------------------------------------------------------------------------------------------

local function remove(path)
    if path and lfs.attributes(path, "mode") then os.remove(path) end
end

function Library:deleteChapter(entry)
    if not entry.path then return end
    -- KOReader's own notes for the file (last page, highlights) go with it.
    local ok, DocSettings = pcall(require, "docsettings")
    if ok and DocSettings and DocSettings.open then
        pcall(function() DocSettings:open(entry.path):purge() end)
    end
    remove(entry.path)
    remove(entry.sidecar or (entry.path:gsub("%.[^./]+$", "") .. ".json"))
    remove(entry.cover_path)
    local progress = self:loadProgress()
    progress[entry.key] = nil
    self.by_key[entry.key] = nil
    -- Drop the series folder once it's empty.
    local dir = entry.path:match("^(.*)/[^/]+$")
    if dir then
        local empty = true
        for name in lfs.dir(dir) do
            if name ~= "." and name ~= ".." then empty = false break end
        end
        if empty then lfs.rmdir(dir) end
    end
    self.scanned_at = 0
    self.usage_at = 0
end

function Library:deleteChapters(list)
    for _, entry in ipairs(list) do self:deleteChapter(entry) end
    self:saveProgress()
    self:scan()
end

function Library:readChapters(group)
    local list = {}
    for _, chapter in ipairs(group.chapters) do
        if chapter.progress and chapter.progress.finished then table.insert(list, chapter) end
    end
    return list
end

-- Storage --------------------------------------------------------------------------------------------------------

--- The Kindle's own crash dumps, which can fill it up over time.
function Library:crashLogs()
    local files, bytes = {}, 0
    if not Device:isKindle() then return files, bytes end
    for name in lfs.dir(self.storage) do
        local path = self.storage .. "/" .. name
        if (name:match("%.core$") or name:match("^Indexer_Dump") or name:match("^KPPMainApp.*%.core"))
                and lfs.attributes(path, "mode") == "file" then
            table.insert(files, path)
            bytes = bytes + size_of(path)
        end
    end
    return files, bytes
end

function Library:clearCrashLogs()
    local files = self:crashLogs()
    for _, path in ipairs(files) do os.remove(path) end
    self.usage_at = 0
end

--- Storage for the Storage screen and the phone. Reading it runs df and lists the Kindle's drive, so it's kept
--- for half a minute unless chapters come or go.
function Library:usage(fresh)
    if not fresh and self.usage_cache and os.time() - self.usage_at < 30 then return self.usage_cache end
    local disk = util.diskUsage(self.storage) or {}
    local manga = 0
    for _, group in ipairs(self.series) do manga = manga + group.bytes end
    local _, crash = self:crashLogs()
    local total = disk.total or 0
    local free = disk.available or 0
    local other = math.max(0, (disk.used or (total - free)) - manga - crash)
    self.usage_cache = { total = total, free = free, manga = manga, crash = crash, other = other }
    self.usage_at = os.time()
    return self.usage_cache
end

return Library
