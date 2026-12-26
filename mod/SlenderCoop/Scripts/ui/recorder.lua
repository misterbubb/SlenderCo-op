-- The camcorder's recording time. The game only counts it on the host, so clients are synced from there.

local core = require("core")
local hooks = require("engine.hooks")
local messages = require("engine.messages")

local log, S, HOST, CLIENT, clock, valid = core.log, core.S, core.HOST, core.CLIENT, core.clock, core.valid

local recorder = {}

local SEND_EVERY = 15
local time = nil -- { seconds, at }
local next_send = 0

local function now_shown()
    return time.seconds + clock() - time.at
end

local function on_update(context, seconds)
    if S.net == HOST then
        time = { seconds = seconds:get() + context:get().PreviousLevelTimer, at = clock() }
    elseif S.net == CLIENT and time then
        context:get().W_RecDisplay:UpdateTimer(now_shown())
    end
end
hooks.after(
    "/Game/Blueprints/UI/SlenderHUD/W_SlenderHUD.W_SlenderHUD_C:UpdateRecordingTime",
    "recording time",
    on_update
)

messages.from_host.rec = function(rest)
    if not time then
        log("recording time from the host: %s s", rest)
    end
    time = { seconds = tonumber(rest) or 0, at = clock() }
end

-- Sends the time again right away, for a player who just joined.
function recorder.resend()
    next_send = 0
end

-- Twice a second.
function recorder.tick(now)
    if not time then
        return
    end
    if S.net == HOST then
        if now > next_send then
            next_send = now + SEND_EVERY
            messages.to_all_clients(string.format("rec|%.1f", now_shown()))
        end
        return
    end
    for _, display in ipairs(FindAllOf("W_SlenderHUD_C") or {}) do
        if valid(display) then
            display.W_RecDisplay:UpdateTimer(now_shown())
        end
    end
end

core.on_new_world(function()
    time, next_send = nil, 0
end)

return recorder
