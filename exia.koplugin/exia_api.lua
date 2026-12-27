--[[--
The e-reader's side of the link to Exia on the phone: settings, finding the phone on the Wi-Fi, pairing and requests.

The phone runs a small HTTP server while Exia is open (port 47731, Bonjour type _exia-kindle._tcp). The Kindle finds
it with one mDNS question, pairs once with a six-digit code the person confirms on the phone, and both keep the key
that pairing made. The key never goes over the Wi-Fi again: requests and answers carry a signature made with it.
--]]

local bit = require("bit")
local DataStorage = require("datastorage")
local Device = require("device")
local Here = require("exia_device")
local LuaSettings = require("luasettings")
local logger = require("logger")
local ltn12 = require("ltn12")
local http = require("socket.http")
local rapidjson = require("rapidjson")
local sha2 = require("ffi/sha2")
local socket = require("socket")
local socket_url = require("socket.url")
local socketutil = require("socketutil")

local Api = {
    port = 47731,
    service = "_exia-kindle._tcp.local",
    connected = false,
    phone = nil,
}

Api.settings = LuaSettings:open(DataStorage:getSettingsDir() .. "/exia.lua")

function Api:get(key, default)
    local value = self.settings:readSetting(key)
    if value == nil then return default end
    return value
end

function Api:set(key, value)
    -- Flash wears with every write, and the phone's address is set again on every reconnect: write only changes.
    if self.settings:readSetting(key) == value then return end
    self.settings:saveSetting(key, value)
    self.settings:flush()
end

--- A random id for this e-reader, made once.
function Api:deviceId()
    local id = self:get("device_id")
    if not id then
        math.randomseed(os.time())
        local parts = {}
        for i = 1, 16 do parts[i] = string.format("%02x", math.random(0, 255)) end
        id = table.concat(parts)
        self:set("device_id", id)
    end
    return id
end

function Api:deviceName()
    return Here.name()
end

function Api:isPaired()
    return self:get("token") ~= nil and self:get("host") ~= nil
end

--- Pages turn right to left (manga as printed in Japan) unless the person switched it in Exia's Settings.
function Api:rightToLeft()
    return self:get("right_to_left", true) ~= false
end

--- Page Direction also applies to the e-reader's own books (off unless switched on in Settings).
function Api:directionForBooks()
    return self:get("direction_books", false) == true
end

function Api:phoneName()
    return self:get("phone_name", "iPhone")
end

function Api:forget()
    self:set("token", nil)
    self.connected = false
end

--- The phone answered "not paired" (Forget on the phone, or Exia on a new phone): drop the token and say so once, so
--- the e-reader pairs again instead of just showing Not connected. Another phone with Exia that took the paired
--- phone's address doesn't count: only a phone of the same name forgetting this e-reader does.
function Api:forgotten()
    if not self:get("token") or self.checking_forgotten then return end
    self.checking_forgotten = true
    local code, hello = self:request("GET", "/hello", nil, { block = 2, total = 4, unproven = true })
    self.checking_forgotten = false
    if code ~= 200 or type(hello) ~= "table" or hello.paired ~= false or not hello.signed then return end
    if hello.name and hello.name ~= "" and hello.name ~= self:phoneName() then
        self.connected = false
        return
    end
    self:forget()
    self.forgotten_at = os.time()
    local UIManager = require("ui/uimanager")
    local InfoMessage = require("ui/widget/infomessage")
    UIManager:show(InfoMessage:new{
        text = string.format("Exia on %s doesn’t know this %s any more. Tap Not connected to pair again.",
            self:phoneName(), Here.inSentence()),
        timeout = 8,
    })
end

local function sign(key, message)
    local padded = key .. string.rep("\0", 64 - #key)
    local inner = padded:gsub(".", function(c) return string.char(bit.bxor(c:byte(), 0x36)) end)
    local outer = padded:gsub(".", function(c) return string.char(bit.bxor(c:byte(), 0x5c)) end)
    local digest = sha2.sha256(inner .. message):gsub("%x%x", function(hex) return string.char(tonumber(hex, 16)) end)
    return sha2.sha256(outer .. digest)
end

local nonces = 0

local function nonce()
    local handle = io.open("/dev/urandom", "rb")
    local bytes = handle and handle:read(16)
    if handle then handle:close() end
    nonces = nonces + 1
    bytes = bytes or (tostring(socket.gettime()) .. tostring(os.clock()) .. nonces)
    return (bytes:gsub(".", function(c) return string.format("%02x", c:byte()) end))
end

function Api.fileHash(path)
    local handle = io.open(path, "rb")
    if not handle then return nil end
    local update = sha2.sha256()
    while true do
        local chunk = handle:read(65536)
        if not chunk then break end
        update(chunk)
    end
    handle:close()
    return update()
end

local function base(host, port)
    return "http://" .. host .. ":" .. tostring(port)
end

--- Arrays that stay arrays when empty (the phone expects JSON arrays).
function Api.array(t)
    return rapidjson.array(t or {})
end

--- One request to the phone. Returns the status code and the decoded JSON body (or nil).
-- `opts.sink` streams the body into a file instead; `opts.host`/`opts.port` try another address.
function Api:request(method, path, body, opts)
    opts = opts or {}
    local host = opts.host or self:get("host")
    local port = opts.port or self:get("port", self.port)
    if not host then return nil end
    local headers = { ["Accept-Encoding"] = "identity", ["Connection"] = "close" }
    for name, value in pairs(opts.headers or {}) do headers[name] = value end
    local token = self:get("token")
    local signed = token and not opts.anonymous
    local source
    local data = body and rapidjson.encode(body) or ""
    local once
    if signed then
        once = nonce()
        headers["Authorization"] = string.format("Exia %s %s %s", self:deviceId(), once,
            sign(token, table.concat({ method, path, once, sha2.sha256(data) }, "\n")))
    end
    if body then
        headers["Content-Type"] = "application/json"
        headers["Content-Length"] = tostring(#data)
        source = ltn12.source.string(data)
    end
    local chunks = {}
    socketutil:set_timeout(opts.block or 4, opts.total or 20)
    local ok, code, answer = pcall(function()
        return socket.skip(1, http.request{
            url = base(host, port) .. path,
            method = method,
            headers = headers,
            source = source,
            sink = opts.sink or ltn12.sink.table(chunks),
        })
    end)
    socketutil:reset_timeout()
    if not ok or type(code) ~= "number" then
        logger.dbg("Exia: request failed", path, code)
        return nil
    end
    if code == 401 and signed and not opts.host then self:forgotten() end
    local text = not opts.sink and table.concat(chunks) or nil
    local proven = false
    if signed then
        local hash = answer and answer["x-exia-hash"]
        proven = hash ~= nil and answer["x-exia-proof"] == sign(token, table.concat({ once, tostring(code), hash }, "\n"))
            and (opts.sink ~= nil or hash == sha2.sha256(text))
        if not proven and code ~= 401 and not opts.unproven then
            logger.warn("Exia: an answer without this e-reader's signature", path, code)
            return nil
        end
    end
    if opts.sink then return code end
    local decoded_ok, decoded = pcall(rapidjson.decode, text)
    return code, decoded_ok and decoded or nil, proven
end

-- mDNS ------------------------------------------------------------------------------------------------------------

local function u16(s, i)
    local a, b = s:byte(i, i + 1)
    if not a or not b then return nil end
    return a * 256 + b
end

local function skip_name(s, i)
    while true do
        local len = s:byte(i)
        if not len then return nil end
        if len == 0 then return i + 1 end
        if len >= 192 then return i + 2 end
        i = i + 1 + len
    end
end

--- The service's port from an answer's SRV record.
local function srv_port(s)
    if #s < 12 then return nil end
    local counts = (u16(s, 5) or 0)
    local records = (u16(s, 7) or 0) + (u16(s, 9) or 0) + (u16(s, 11) or 0)
    local i = 13
    for _ = 1, counts do
        i = skip_name(s, i)
        if not i then return nil end
        i = i + 4
    end
    for _ = 1, records do
        i = skip_name(s, i)
        if not i or i + 10 > #s then return nil end
        local rtype, length = u16(s, i), u16(s, i + 8)
        if rtype == 33 and length >= 6 then return u16(s, i + 14) end
        i = i + 10 + length
    end
end

local function query()
    local parts = { "\0\0\0\0\0\1\0\0\0\0\0\0" }
    for label in Api.service:gmatch("[^.]+") do
        table.insert(parts, string.char(#label) .. label)
    end
    -- PTR, class IN with the "unicast answer" bit, so the phone answers straight back to this socket.
    table.insert(parts, "\0\0\12\128\1")
    return table.concat(parts)
end

--- The Kindle's firewall drops packets it didn't ask for. An mDNS answer comes back from the phone's own address,
-- not the multicast one the question went to, so it never counts as a reply: let answers to Exia's port in on Wi-Fi.
function Api:allowDiscovery()
    if self.discovery_allowed or not Device:isKindle() then return end
    self.discovery_allowed = true
    local rule = "INPUT -i wlan0 -p udp --sport 5353 --dport " .. tostring(self.port + 1) .. " -j ACCEPT"
    os.execute("iptables -C " .. rule .. " 2>/dev/null || iptables -I " .. rule .. " 2>/dev/null")
end

--- Asks the Wi-Fi who runs Exia. Returns a list of { host = ..., port = ... }.
function Api:discover(seconds)
    self:allowDiscovery()
    local udp = socket.udp()
    if not udp then return {} end
    udp:settimeout(0.25)
    -- A fixed port, so the firewall rule above can be this narrow.
    if not udp:setsockname("0.0.0.0", self.port + 1) then udp:setsockname("0.0.0.0", 0) end
    local message = query()
    local found, seen = {}, {}
    local deadline = socket.gettime() + (seconds or 2.5)
    local resend = socket.gettime() + 0.8
    udp:sendto(message, "224.0.0.251", 5353)
    while socket.gettime() < deadline do
        if socket.gettime() > resend then
            udp:sendto(message, "224.0.0.251", 5353)
            resend = deadline + 1
        end
        local data, ip = udp:receivefrom()
        if data and ip and not seen[ip] and data:find("_exia%-kindle", 1, false) then
            seen[ip] = true
            table.insert(found, { host = ip, port = srv_port(data) or self.port })
        end
    end
    udp:close()
    return found
end

--- This Kindle's address on the Wi-Fi (nothing is sent: a UDP socket only picks its route).
local function local_address()
    local udp = socket.udp()
    if not udp then return nil end
    udp:setpeername("224.0.0.251", 5353)
    local ip = udp:getsockname()
    udp:close()
    if ip and ip ~= "0.0.0.0" then return ip end
end

--- Knocks on Exia's port at every address on the Wi-Fi at once. Phones often don't answer mDNS questions from other
-- devices, and some routers block them, but a plain connection always gets through.
function Api:scan(seconds)
    local ip = local_address()
    local prefix = ip and ip:match("^(%d+%.%d+%.%d+)%.%d+$")
    if not prefix then return {} end
    local found, pending = {}, {}
    for last = 1, 254 do
        local host = prefix .. "." .. last
        if host ~= ip then
            local tcp = socket.tcp()
            if tcp then
                tcp:settimeout(0)
                local ok, err = tcp:connect(host, self.port)
                if ok then
                    table.insert(found, { host = host, port = self.port })
                    tcp:close()
                elseif err == "timeout" then
                    pending[tcp] = host
                else
                    tcp:close()
                end
            end
        end
    end
    local deadline = socket.gettime() + (seconds or 3)
    while next(pending) and socket.gettime() < deadline do
        local waiting = {}
        for tcp in pairs(pending) do table.insert(waiting, tcp) end
        local _, writable = socket.select(nil, waiting, 0.3)
        for _, tcp in ipairs(writable or {}) do
            if tcp:getpeername() then table.insert(found, { host = pending[tcp], port = self.port }) end
            tcp:close()
            pending[tcp] = nil
        end
    end
    for tcp in pairs(pending) do tcp:close() end
    return found
end

--- Says hello to one address. Returns the phone's hello when Exia answers.
function Api:hello(candidate)
    local path = string.format("/hello?kindle=%s&name=%s", self:deviceId(), socket_url.escape(self:deviceName() or ""))
    local code, hello, proven = self:request("GET", path, nil,
        { host = candidate.host, port = candidate.port, block = 2, total = 4, unproven = true })
    if code == 200 and type(hello) == "table" and hello.app == "Exia" then
        hello.paired = hello.paired == true and proven == true
        hello.host, hello.port = candidate.host, candidate.port
        return hello
    end
end

--- Every phone on the Wi-Fi with Exia open: mDNS first, then the scan. Returns a list of hellos.
function Api:findPhones()
    local phones, seen = {}, {}
    local function add(list)
        for _, candidate in ipairs(list) do
            if not seen[candidate.host] then
                seen[candidate.host] = true
                local hello = self:hello(candidate)
                if hello then table.insert(phones, hello) end
            end
        end
    end
    add(self:discover(1.5))
    if #phones == 0 then add(self:scan(3)) end
    return phones
end

--- The same search without holding up the screen: the sockets are checked between taps, four times a second, for
-- up to three seconds (a second once a phone has answered). Calls back with the hellos.
function Api:findPhonesAsync(done)
    local UIManager = require("ui/uimanager")
    self:allowDiscovery()
    self.finding = true
    local found, seen = {}, {}
    local function add(host, port)
        if not seen[host] then
            seen[host] = true
            table.insert(found, { host = host, port = port })
        end
    end
    local udp = socket.udp()
    if udp then
        udp:settimeout(0)
        if not udp:setsockname("0.0.0.0", self.port + 1) then udp:setsockname("0.0.0.0", 0) end
        udp:sendto(query(), "224.0.0.251", 5353)
    end
    local pending = {}
    local ip = local_address()
    local prefix = ip and ip:match("^(%d+%.%d+%.%d+)%.%d+$")
    if prefix then
        for last = 1, 254 do
            local host = prefix .. "." .. last
            if host ~= ip then
                local tcp = socket.tcp()
                if tcp then
                    tcp:settimeout(0)
                    local ok, err = tcp:connect(host, self.port)
                    if ok then
                        add(host, self.port)
                        tcp:close()
                    elseif err == "timeout" then
                        pending[tcp] = host
                    else
                        tcp:close()
                    end
                end
            end
        end
    end
    local started = socket.gettime()
    local function finish()
        if udp then udp:close() end
        for tcp in pairs(pending) do tcp:close() end
        local phones = {}
        for _, candidate in ipairs(found) do
            local hello = self:hello(candidate)
            if hello then table.insert(phones, hello) end
        end
        self.finding = false
        done(phones)
    end
    local function poll()
        if udp then
            while true do
                local data, from = udp:receivefrom()
                if not data then break end
                if from and data:find("_exia%-kindle", 1, false) then add(from, srv_port(data) or self.port) end
            end
        end
        local waiting = {}
        for tcp in pairs(pending) do table.insert(waiting, tcp) end
        if #waiting > 0 then
            local _, writable = socket.select(nil, waiting, 0)
            for _, tcp in ipairs(writable or {}) do
                if tcp:getpeername() then add(pending[tcp], self.port) end
                tcp:close()
                pending[tcp] = nil
            end
        end
        local elapsed = socket.gettime() - started
        if elapsed >= 3 or (#found > 0 and elapsed >= 1) or (not next(pending) and elapsed >= 1.5) then
            return finish()
        end
        UIManager:scheduleIn(0.25, poll)
    end
    UIManager:scheduleIn(0.25, poll)
end

--- Remembers the phone this Kindle talks to.
function Api:use(hello)
    self:set("host", hello.host)
    self:set("port", hello.port)
    self.phone = hello.name
end

--- Reaches the phone: its last address first, then a search. Returns true and the hello once one answers. With
-- more than one phone and none paired, returns false and the list to choose from.
function Api:connect()
    local stored
    if self:get("host") then
        stored = self:hello({ host = self:get("host"), port = self:get("port", self.port) })
        -- Another phone can take the paired phone's old address: with a token, only the phone that knows it counts.
        if stored and (stored.paired or not self:get("token")) then
            self:use(stored)
            return true, stored
        end
    end
    local phones = self:findPhones()
    for _, hello in ipairs(phones) do
        if hello.paired then
            self:use(hello)
            return true, hello
        end
    end
    if #phones == 1 then
        self:use(phones[1])
        return true, phones[1]
    end
    if stored and #phones == 0 then
        self:use(stored)
        return true, stored
    end
    return false, nil, phones
end

--- The paired phone at a new address (its Wi-Fi address changes now and then, and iPhones rotate theirs): searched
-- in the background while check-ins fail. Calls back with true once it's found and remembered.
function Api:relocate(done)
    if self.finding or not self:get("token") then return done and done(false) end
    self:findPhonesAsync(function(phones)
        for _, hello in ipairs(phones) do
            if hello.paired then
                if hello.host ~= self:get("host") then logger.info("Exia: found the phone at a new address", hello.host) end
                self:use(hello)
                return done and done(true)
            end
        end
        if done then done(false) end
    end)
end

--- Typed in by hand, as shown in Exia on the phone (Kindle Settings › Address).
function Api:useAddress(text)
    local host, port = text:match("^%s*([%w%.%-]+):?(%d*)%s*$")
    if not host then return false end
    self:set("host", host)
    self:set("port", tonumber(port) or self.port)
    return true
end

-- Pairing ---------------------------------------------------------------------------------------------------------

function Api:newCode()
    math.randomseed(os.time() + os.clock() * 1000)
    return string.format("%06d", math.random(0, 999999))
end

function Api:startPairing(code)
    local code_status, reply = self:request("POST", "/pair", {
        id = self:deviceId(), name = self:deviceName(), model = Device.model or Here.noun(), family = Here.family(),
        code = code,
    }, { anonymous = true })
    if code_status == 202 and type(reply) == "table" then return reply.request end
end

--- "waiting", "paired", "declined" or "expired".
function Api:pairingState(request)
    local code, reply = self:request("GET", "/pair?request=" .. request, nil, { anonymous = true, block = 3, total = 5 })
    if code ~= 200 or type(reply) ~= "table" then return "waiting" end
    if reply.state == "paired" and reply.token then
        self:set("token", reply.token)
        self:set("phone_name", reply.phone or "iPhone")
        self.connected = true
    end
    return reply.state
end

return Api
