--[[--
Which e-reader Exia for KOReader runs on, and where things live on it.

KOReader runs on Kindles (with a jailbreak), Kobo, PocketBook, reMarkable and Android e-readers like Boox. Each keeps
its books somewhere else, and only a Kindle has its own crash dumps, thumbnails and updates for Exia to look after.
--]]

local DataStorage = require("datastorage")
local Device = require("device")
local lfs = require("libs/libkoreader-lfs")

local Here = {}

local NAMES = {
    kindle = "Kindle", kobo = "Kobo", pocketbook = "PocketBook", remarkable = "reMarkable", boox = "Boox",
    other = "E-Reader",
}

local function is(check)
    local fn = Device[check]
    if type(fn) ~= "function" then return false end
    local ok, yes = pcall(fn, Device)
    return ok and yes == true
end

local function android_prop(key)
    local ok, android = pcall(require, "android")
    if ok and type(android) == "table" and type(android.prop) == "table" then return android.prop[key] end
end

local function is_dir(path)
    return path and lfs.attributes(path, "mode") == "directory"
end

--- "kindle", "kobo", "pocketbook", "remarkable", "boox" or "other". The phone gets this with every check-in.
function Here.family()
    if Here.known then return Here.known end
    local family = "other"
    if is("isKindle") then family = "kindle"
    elseif is("isKobo") then family = "kobo"
    elseif is("isPocketBook") then family = "pocketbook"
    elseif is("isRemarkable") then family = "remarkable"
    elseif is("isAndroid") then
        local maker = ((android_prop("manufacturer") or "") .. " " .. (android_prop("brand") or "")):lower()
        if maker:find("onyx") or maker:find("boox") then family = "boox" end
    end
    Here.known = family
    return family
end

function Here.isKindle() return Here.family() == "kindle" end

--- What screens call this e-reader: "Kindle", "Kobo", "E-Reader".
function Here.noun() return NAMES[Here.family()] end

--- The same inside a sentence: "this Kobo", "this e-reader".
function Here.inSentence()
    local family = Here.family()
    return family == "other" and "e-reader" or NAMES[family]
end

--- The model's name, for pairing and the phone's list: "Kindle Paperwhite", "Kobo Libra", "Boox NoteAir3C".
function Here.name()
    local model = Device.model or ""
    local lower = model:lower()
    local family = Here.family()
    if family == "kindle" then
        if model:find("ColorSoft") then return "Kindle Colorsoft" end
        if model:find("Scribe") then return "Kindle Scribe" end
        if model:find("Oasis") then return "Kindle Oasis" end
        if model:find("PaperWhite") then return "Kindle Paperwhite" end
        return "Kindle"
    elseif family == "kobo" then
        -- KOReader names Kobos by their codenames (Kobo_io, Kobo_cadmus...).
        if lower:find("spacolour") then return "Kobo Clara Colour" end
        if lower:find("spabw") or lower:find("goldfinch") or lower:find("nova") then return "Kobo Clara" end
        if lower:find("monza") then return "Kobo Libra Colour" end
        if lower:find("storm") or lower:find("_io") then return "Kobo Libra" end
        if lower:find("cadmus") then return "Kobo Sage" end
        if lower:find("frost") then return "Kobo Forma" end
        if lower:find("europa") or lower:find("condor") then return "Kobo Elipsa" end
        if lower:find("luna") then return "Kobo Nia" end
        return "Kobo"
    elseif family == "pocketbook" then
        local rest = model:match("^PB(%a[%w ]*)$")
        if rest then return "PocketBook " .. rest:gsub("(%l)(%u)", "%1 %2") end
        return "PocketBook"
    elseif family == "remarkable" then
        if lower:find("remarkable") then return model end
        return "reMarkable"
    elseif family == "boox" then
        local name = android_prop("model") or model
        if name == "" then return "Boox" end
        return name:lower():find("boox") and name or ("Boox " .. name)
    end
    local name = android_prop("model")
    return (name and name ~= "") and name or "E-Reader"
end

--- The top of the e-reader's own storage: the drive it shows over USB, where there is one.
function Here.drive()
    local family = Here.family()
    if family == "kindle" then return "/mnt/us" end
    if family == "kobo" then return "/mnt/onboard" end
    if family == "pocketbook" then return "/mnt/ext1" end
    if family == "remarkable" then return "/home/root" end
    if is("isAndroid") then
        local ok, android = pcall(require, "android")
        local path = ok and type(android) == "table" and type(android.getExternalStoragePath) == "function"
            and android.getExternalStoragePath()
        return path or "/sdcard"
    end
    return DataStorage:getFullDataDir()
end

--- Where Exia keeps its chapters. On a Kindle, exia/ at the top of the drive; everywhere else beside KOReader's own
--- data (.adds/koreader on a Kobo, applications/koreader on a PocketBook), where the e-reader's own library doesn't
--- pick the chapters up. The phone writes to the same place over the cable.
function Here.storage()
    if Here.isKindle() then return "/mnt/us" end
    return DataStorage:getFullDataDir()
end

--- The folder of the e-reader's own books for the Books shelf: the Kindle's documents, a Kobo's or PocketBook's
--- whole drive, KOReader's home folder elsewhere. Nil when there's no such folder.
function Here.books()
    local family = Here.family()
    if family == "kindle" then return "/mnt/us/documents" end
    if family == "kobo" then return "/mnt/onboard" end
    if family == "pocketbook" then return "/mnt/ext1" end
    local home = G_reader_settings and G_reader_settings:readSetting("home_dir")
    if is_dir(home) then return home end
    if family == "boox" or is("isAndroid") then
        local books = Here.drive() .. "/Books"
        if is_dir(books) then return books end
    end
    return nil
end

--- The shelf's title: "Kindle Books", "Kobo Books", or "Books".
function Here.booksTitle()
    local family = Here.family()
    return family == "other" and "Books" or (NAMES[family] .. " Books")
end

return Here
