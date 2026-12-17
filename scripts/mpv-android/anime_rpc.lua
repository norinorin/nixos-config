local mp = require("mp")

local FALLBACK_SERVER = "http://192.168.12.1:8000"
local last_path = nil
local announced = false

local function url_encode(str)
    return (str or ""):gsub("([^%w%-_%.~])", function(c)
        return string.format("%%%02X", string.byte(c))
    end)
end

local function base_url(target)
    if not target then return nil end
    return target:match("^(https?://[^/]+)")
end

local function send_status(stopped)
    local path = mp.get_property("path") or last_path
    local server = base_url(path) or FALLBACK_SERVER
    if not server then return end

    if not stopped then
        last_path = path
    end

    local title = mp.get_property("media-title") or mp.get_property("filename", "")
    local pos = mp.get_property_number("time-pos", 0)
    local dur = mp.get_property_number("duration", 0)
    local paused = mp.get_property_bool("pause", false)
    local speed = mp.get_property_number("speed", 1)

    if not announced and not stopped and dur > 0 then
        mp.osd_message("anime_rpc active: " .. title, 3)
        announced = true
    end

    local query = string.format(
        "%s/_rpc_status?path=%s&title=%s&position=%.3f&duration=%.3f&paused=%s&stopped=%s&speed=%.2f",
        server,
        url_encode(path),
        url_encode(title),
        pos,
        dur,
        paused and "true" or "false",
        stopped and "true" or "false",
        speed
    )

    mp.command_native_async({"audio-add", query, "auto"}, function() end)
end

mp.add_periodic_timer(1.5, function()
    if not mp.get_property_bool("pause", true) then
        send_status(false)
    end
end)

mp.observe_property("pause", "bool", function() send_status(false) end)
mp.register_event("playback-restart", function() send_status(false) end)
mp.register_event("end-file", function()
    send_status(true)
    last_path = nil
    announced = false
end)
mp.register_event("shutdown", function() send_status(true) end)
