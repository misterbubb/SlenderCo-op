-- Ping display, in the menus and in the corner of the screen.

local core = require("core")
local game = require("engine.game")
local screen = require("ui.screen")

local S, HOST, SOLO, cfg, valid = core.S, core.HOST, core.SOLO, core.cfg, core.valid

local ping = {}

local PLAIN = "/Game/Blueprints/UI/Menus/W_TextElement.W_TextElement_C" -- the handwriting font has no readable digits
local PLACE = { X = 0.025, Y = 0.965 } -- bottom left, clear of the camcorder HUD and the subtitles
local SIZE, STRENGTH = 13, 0.4

-- Nil for the host, who has no ping.
function ping.of(player)
    local ms = player.ps:GetPingInMilliseconds()
    return ms >= 1 and math.floor(ms + 0.5) or nil
end

function ping.words(ms)
    return string.format("%d ms", ms)
end

-- The host sees everyone's ping, a client only their own.
function ping.lines()
    local lines, me = {}, game.local_pc()
    local mine = me and valid(me.PlayerState) and me.PlayerState.PlayerId
    for _, p in ipairs(game.players()) do
        local ms = (S.net == HOST) == (p.id ~= mine) and ping.of(p)
        if ms then
            lines[#lines + 1] = S.net == HOST and p.ps:GetPlayerName():ToString() .. "  " .. ping.words(ms)
                or "Ping  " .. ping.words(ms)
        end
    end
    return lines
end

local layer, text, shown = nil, nil, nil

-- Once a second.
function ping.tick()
    local words = ""
    if cfg.show_ping and S.net ~= SOLO and not S.travelling and not screen.film and not game.in_main_menu() then
        words = table.concat(ping.lines(), "\n")
    end
    if words == "" and not layer then
        return
    end
    if not screen.is_shown(layer) then
        layer, shown = screen.new_layer(4), nil
        local slot
        text, slot = screen.new_text(layer, "Ping", SIZE, { X = 0.0, Y = 1.0 })
        slot:SetAnchors({ Minimum = PLACE, Maximum = PLACE })
        text.Font.FontObject = core.load(PLAIN):GetCDO().Font.FontObject
        text:SetRenderOpacity(STRENGTH)
        screen.show_layer(layer)
    end
    if words ~= shown then
        shown = words
        text:SetText(FText(words))
    end
end

core.on_new_world(function()
    layer, text, shown = nil, nil, nil
end)

-- Summary for the log.
function ping.summary()
    local lines = ping.lines()
    return #lines > 0 and table.concat(lines, ", ") or "none yet"
end

return ping
