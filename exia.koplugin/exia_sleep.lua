--[[--
Exia's sleep screens: Now Reading, Library or Exia, drawn when the e-reader goes to sleep, in place of KOReader's own.

KOReader picks what to show in Screensaver:setup; Exia lets it run, then hands it a picture of its own (a cover image
in KOReader's terms), so KOReader still does the flashing, rotation and wake-up. Power off and restart keep KOReader's.

Kindles with ads on the lock screen leave sleep to Amazon, so KOReader never draws anything there. While KOReader is
open, Exia takes Amazon's lock screen off (com.lab126.blanket unloads its ad screen) and tells KOReader the Kindle can
show its own; leaving KOReader, or picking Kindle's Own, loads Amazon's back. A restart brings it back too.
--]]

local Device = require("device")
local logger = require("logger")

local Sleep = { unloaded = nil, ad_supported = nil }

--- The lock screen modules Amazon's blanket has loaded, as one string ("screensaver ad_screensaver ...").
local function blanket_modules()
    local pipe = io.popen("lipc-get-prop -s com.lab126.blanket load 2>/dev/null")
    if not pipe then return "" end
    local out = pipe:read("*a") or ""
    pipe:close()
    return out
end

local function blanket(action, name)
    -- Module names come from the blanket's own list and are letters, digits and underscores only.
    if not name:match("^[%w_]+$") then return end
    os.execute(string.format("lipc-set-prop com.lab126.blanket %s %s >/dev/null 2>&1", action, name))
end

--- True on a Kindle that came with ads on its lock screen, whether or not Exia has taken them off for now.
function Sleep.adSupported()
    if Sleep.ad_supported == nil then
        Sleep.ad_supported = Device:isKindle() and Device.isSpecialOffers == true
    end
    return Sleep.ad_supported
end

--- Puts Amazon's lock screen back, for leaving KOReader or picking Kindle's Own.
function Sleep.restore()
    if not Sleep.unloaded then return end
    for _, name in ipairs(Sleep.unloaded) do blanket("load", name) end
    Sleep.unloaded = nil
    Device.isSpecialOffers = true
end

--- Takes Amazon's lock screen off while an Exia sleep screen is chosen, and puts it back otherwise.
function Sleep.apply(Api)
    if not Sleep.adSupported() then return end
    local wanted = Api:get("sleep_screen", "reading") ~= "koreader"
    if wanted and not Sleep.unloaded then
        local unloaded = {}
        for name in blanket_modules():gmatch("[%w_]+") do
            if name:find("ad_screensaver", 1, true) then
                blanket("unload", name)
                table.insert(unloaded, name)
            end
        end
        if #unloaded > 0 then
            Sleep.unloaded = unloaded
            -- KOReader asks this on every sleep: with it off, it draws a sleep screen (ours) instead of waking
            -- Amazon's.
            Device.isSpecialOffers = false
            logger.info("Exia: took Amazon's lock screen off while KOReader is open:", table.concat(unloaded, " "))
        end
    elseif not wanted then
        Sleep.restore()
    end
end

function Sleep.install(UI, Api)
    if Device:isKindle() and not Sleep.exit_wrapped then
        Sleep.exit_wrapped = true
        Sleep.adSupported()
        -- Amazon's lock screen comes back before KOReader hands the Kindle back, so its own exit sees it as before.
        local exit = Device.exit
        Device.exit = function(device, ...)
            pcall(Sleep.restore)
            return exit(device, ...)
        end
    end
    pcall(Sleep.apply, Api)

    local ok, Screensaver = pcall(require, "ui/screensaver")
    if not ok or not Screensaver or Screensaver.exia_setup then return end
    Screensaver.exia_setup = Screensaver.setup
    Screensaver.setup = function(ss, event, event_message)
        Screensaver.exia_setup(ss, event, event_message)
        if event then return end
        local mode = Api:get("sleep_screen", "reading")
        if mode == "koreader" then return end
        local drawn, bb = pcall(UI.sleepImage, mode)
        if not drawn or not bb then
            logger.warn("Exia: sleep screen failed", bb)
            return
        end
        if ss.image and ss.image.free then pcall(function() ss.image:free() end) end
        ss.image = bb
        ss.image_file = nil
        ss.screensaver_type = "cover"
        ss.screensaver_background = "black"
        ss.show_message = false
        ss.overlay_message = nil
    end
end

return Sleep
