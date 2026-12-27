--[[--
The books in the e-reader's own library, for Exia's Books shelf ("Kindle Books", "Kobo Books"): the Kindle's
documents/, a Kobo's or PocketBook's drive, KOReader's home folder elsewhere (see exia_device).

Lists what KOReader can open: EPUB, PDF, CBZ/CBR, FB2, DjVu, and MOBI/AZW/AZW3 without DRM. Books that open only in
the e-reader's own reader (KFX, AZW with DRM, which is most of the Kindle Store, and EPUBs with Adobe DRM) are left out.
Titles come from the book itself where that's cheap (MOBI headers), otherwise from the file name; covers from the
Kindle's own thumbnails.
--]]

local Here = require("exia_device")
local lfs = require("libs/libkoreader-lfs")

local KindleBooks = {
    root = Here.books(),
    thumbnails = Here.isKindle() and "/mnt/us/system/thumbnails" or nil,
    -- Folders on the drive that hold the e-reader's and KOReader's own files, not books.
    skip = { koreader = true, applications = true, system = true, Android = true, ["LOST.DIR"] = true },
    books = nil,
    scanned_at = 0,
    headers = {}, -- path -> { modification, size, locked, title, asin, cdetype }
}

local OPENS = {
    epub = "EPUB", pdf = "PDF", cbz = "CBZ", cbr = "CBR", fb2 = "FB2", djvu = "DJVU",
    mobi = "MOBI", azw = "AZW", azw3 = "AZW3", prc = "PRC",
}
local MOBI = { mobi = true, azw = true, azw3 = true, prc = true }

local function u16(s, i) return s:byte(i) * 256 + s:byte(i + 1) end
local function u32(s, i) return ((s:byte(i) * 256 + s:byte(i + 1)) * 256 + s:byte(i + 2)) * 256 + s:byte(i + 3) end

--- Reads record 0 of a MOBI-family file: whether it's encrypted, its full title, ASIN and content type.
local function read_mobi(path)
    local f = io.open(path, "rb")
    if not f then return nil end
    local head = f:read(86)
    if not head or #head < 86 then f:close() return nil end
    local start = u32(head, 79)
    f:seek("set", start)
    local rec = f:read(16384)
    f:close()
    if not rec or #rec < 16 then return nil end
    local info = { locked = u16(rec, 13) ~= 0 }
    if #rec >= 0x84 and rec:sub(17, 20) == "MOBI" then
        local header_len = u32(rec, 21)
        local name_at, name_len = u32(rec, 85), u32(rec, 89)
        if name_len > 0 and name_len < 512 and name_at + name_len <= #rec then
            info.title = rec:sub(name_at + 1, name_at + name_len)
        end
        local flags = u32(rec, 0x81)
        local exth = 17 + header_len
        if flags % 128 >= 64 and rec:sub(exth, exth + 3) == "EXTH" then
            local count = u32(rec, exth + 8)
            local at = exth + 12
            for _ = 1, math.min(count, 200) do
                if at + 8 > #rec then break end
                local kind, len = u32(rec, at), u32(rec, at + 4)
                if len < 8 or at + len - 1 > #rec then break end
                local value = rec:sub(at + 8, at + len - 1)
                if kind == 503 then info.title = value
                elseif kind == 113 or (kind == 504 and not info.asin) then info.asin = value
                elseif kind == 501 then info.cdetype = value end
                at = at + len
            end
        end
    end
    return info
end

--- An EPUB with Adobe DRM carries META-INF/rights.xml; its name sits in the zip's directory at the end of the file.
local function epub_locked(path, size)
    local f = io.open(path, "rb")
    if not f then return false end
    local tail = math.min(size or 0, 65536)
    if tail <= 0 then f:close() return false end
    f:seek("end", -tail)
    local data = f:read(tail)
    f:close()
    return data ~= nil and data:find("META-INF/rights.xml", 1, true) ~= nil
end

--- "Some_Book_B0ABCDEF12" or "Some Book-asin_EBOK" → "Some Book".
local function title_from_name(name)
    local stem = name:gsub("%.[^.]+$", "")
    stem = stem:gsub("[_-]asin_[%w]+$", ""):gsub("_B0[%w]+$", ""):gsub("_EBOK$", ""):gsub("_PDOC$", "")
    stem = stem:gsub("_", " "):gsub("%s+", " ")
    return (stem:gsub("^%s+", ""):gsub("%s+$", ""))
end

function KindleBooks:thumbnail(info)
    if not self.thumbnails or not info or not info.asin or info.asin == "" then return nil end
    for _, kind in ipairs({ info.cdetype or "EBOK", "PDOC", "EBOK" }) do
        local path = string.format("%s/thumbnail_%s_%s_portrait.jpg", self.thumbnails, info.asin, kind)
        if lfs.attributes(path, "mode") == "file" then return path end
    end
    return nil
end

function KindleBooks:walk(dir, depth, out, seen)
    local ok, iter, state = pcall(lfs.dir, dir)
    if not ok then return end
    for name in iter, state do
        if name:sub(1, 1) ~= "." then
            local path = dir .. "/" .. name
            local attr = lfs.attributes(path)
            if attr and attr.mode == "directory" then
                if depth < 3 and not name:match("%.sdr$") and not self.skip[name] and path ~= self.exia then
                    self:walk(path, depth + 1, out, seen)
                end
            elseif attr and attr.mode == "file" then
                local ext = (name:match("%.([^.]+)$") or ""):lower()
                -- The Kindle's own crash reports sit in documents as .txt and .tgz; neither is listed.
                if OPENS[ext] and not name:match("^KPPMainApp") then
                    seen[path] = true
                    local cached = self.headers[path]
                    if not cached or cached.modification ~= attr.modification or cached.size ~= attr.size then
                        cached = { modification = attr.modification, size = attr.size }
                        if MOBI[ext] then
                            local info = read_mobi(path) or {}
                            cached.locked, cached.title, cached.asin, cached.cdetype = info.locked, info.title, info.asin, info.cdetype
                        elseif ext == "epub" then
                            cached.locked = epub_locked(path, attr.size)
                        end
                        cached.cover = self:thumbnail(cached)
                        self.headers[path] = cached
                    end
                    if not cached.locked then
                        local title = cached.title
                        if not title or title == "" then title = title_from_name(name) end
                        table.insert(out, {
                            path = path, title = title, format = OPENS[ext], bytes = attr.size,
                            modification = attr.modification, cover_path = cached.cover,
                        })
                    end
                end
            end
        end
    end
end

--- The e-reader's books KOReader can open, newest first. Rescans at most every `max_age` seconds. Empty where the
--- e-reader has no books folder Exia knows.
function KindleBooks:list(max_age)
    local now = os.time()
    if self.books and now - self.scanned_at < (max_age or 30) then return self.books end
    local out, seen = {}, {}
    if self.root then
        -- Exia's own chapters never count as the e-reader's books.
        self.exia = Here.storage() .. "/exia"
        self:walk(self.root, 1, out, seen)
    end
    for path in pairs(self.headers) do
        if not seen[path] then self.headers[path] = nil end
    end
    table.sort(out, function(a, b)
        if a.modification ~= b.modification then return a.modification > b.modification end
        return a.title < b.title
    end)
    self.books = out
    self.scanned_at = now
    return out
end

function KindleBooks:invalidate() self.scanned_at = 0 end

return KindleBooks
