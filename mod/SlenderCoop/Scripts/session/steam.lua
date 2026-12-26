-- Steam integration: friends, invites, rich presence, and the tunnel to a friend's game.

local core = require("core")
local game = require("engine.game")

local native, log, cfg, S, SOLO, HOST, CLIENT =
    core.native, core.log, core.cfg, core.S, core.SOLO, core.HOST, core.CLIENT
local clock, valid, find = core.clock, core.valid, core.find
local world, players = game.world, game.players

local steam = {
    kind = "ip", -- "steam" (friends list and invites) or "ip" (address and UDP port 7777)
    ready = false,
    my_id = 0,
    invited = nil, -- text of an accepted invite, until it is handled
}

local APP_ID = 252330

-- Native helper commands, see coop.c.
local OP = {
    INIT = 20,
    REFRESH = 21,
    FRIEND = 22,
    RICH = 23,
    SET_RICH = 24,
    INVITE = 25,
    OVERLAY = 26,
    JOINED = 27,
    TEXT = 28,
    COMMAND_LINE = 29,
    ASK = 31,
    TUNNEL = 49,
    TUNNEL_COUNTS = 50,
}

local next_try, last_state = 0, nil
local presence_shown = false

-- Reads a text from the native helper's buffer.
function steam.text(len)
    local out = {}
    for o = 0, (len or 0) - 1, 32 do
        local a, b, c, d = native(OP.TEXT, o)
        out[#out + 1] = string.pack("<i8i8i8i8", a, b, c, d)
    end
    return table.concat(out):sub(1, len or 0)
end

-- True once Steam answers.
function steam.init()
    if steam.ready then
        return true
    end
    if clock() < next_try then
        return false
    end
    next_try = clock() + 2
    local state, id = native(OP.INIT)
    if state ~= last_state then
        last_state = state
        log("Steam: %s", state == 1 and "ready" or "not ready, code " .. tostring(state))
    end
    steam.ready, steam.my_id = state == 1, id or 0
    if steam.ready then
        local t = steam.text(native(OP.COMMAND_LINE))
        if #t > 0 then
            steam.invited = t
        end
    end
    return steam.ready
end

-- Sets how players find the lobby. The game connection itself is always UDP.
function steam.use(kind)
    steam.kind = kind
end

-- Tunnel (carries the game's packets inside Steam messages, see net.c) --------

local OFF, AS_HOST, AS_GUEST = 0, 1, 2
local tunnel = OFF
local next_count = 0

local function set_tunnel(mode, host_id)
    local result = native(OP.TUNNEL, mode, host_id or 0)
    if mode ~= tunnel or result < 1 then
        log(
            "tunnel: %s%s",
            ({ [OFF] = "closed", "open for friends on Steam", "to the host" })[mode],
            result < 1 and ", failed with " .. result or ""
        )
    end
    tunnel = result > 0 and mode or OFF
    return result
end

-- Host: accept game connections through Steam.
function steam.open_tunnel()
    if steam.ready then
        set_tunnel(AS_HOST)
    end
end

-- Opens a tunnel to a host ("steam.<id>[:port]") and returns the local address to connect to, or nil on failure.
function steam.tunnel_to(address)
    local id = math.tointeger(tonumber(address:match("^steam%.(%d+)")))
    if not id or not steam.init() then
        return nil
    end
    local port = set_tunnel(AS_GUEST, id)
    return port > 0 and "127.0.0.1:" .. port or nil
end

local function watch_tunnel()
    if S.armed or S.net == HOST then
        steam.open_tunnel()
    elseif tunnel ~= OFF and S.net == SOLO and not S.want_connected then
        set_tunnel(OFF)
    end
    if tunnel ~= OFF and clock() > next_count then
        next_count = clock() + 20
        local sent, received = native(OP.TUNNEL_COUNTS)
        if sent + received > 0 then
            log("tunnel: %d packets out, %d in", sent, received)
        end
    end
end

-- Online friends, those playing this game first.
function steam.friends()
    local out = {}
    if not steam.ready then
        return out
    end
    for i = 0, native(OP.REFRESH) - 1 do
        local id, state, app, len = native(OP.FRIEND, i)
        if id then
            out[#out + 1] = { id = id, state = state, here = app == APP_ID, name = steam.text(len) }
        end
    end
    table.sort(out, function(a, b)
        if a.here ~= b.here then
            return a.here
        end
        if (a.state == 1) ~= (b.state == 1) then
            return a.state == 1
        end
        return a.name:lower() < b.name:lower()
    end)
    return out
end

-- A friend's rich presence value, see steam.presence.
function steam.rich_presence(id, key)
    return steam.ready and steam.text(native(OP.RICH, id, key)) or ""
end

-- Extracts "steam.<id>:7777" from an invite. Invites are untrusted input, so anything else is rejected.
function steam.parse(t)
    local id = t:match("^%-?slendercoop=steam%.(%d+):7777$")
    if id and #id == 17 then
        return "steam." .. id .. ":7777", math.tointeger(tonumber(id))
    end
end

-- Readable name of the current level.
local function level_name()
    local w = world()
    local m = w and w:GetFullName():match("([%w_]+)$") or ""
    if game.in_main_menu() then
        return S.lobby and "Lobby" or "Main menu"
    end
    local n = m:match("^Level%d+_(.+)$")
    if n then
        return (n:gsub("(%l)(%u)", "%1 %2"))
    end
    n = m:match("^Level(%d+)")
    return n and "Chapter " .. math.tointeger(tonumber(n)) or m
end

-- Updates our rich presence: whether we can be joined, and where we are.
function steam.update_presence()
    if not steam.ready then
        return
    end
    local host = S.net == HOST or S.armed
    local target
    if steam.kind == "steam" then
        if host then
            target = string.format("steam.%d:7777", steam.my_id)
        elseif (S.net == CLIENT or S.lobby) and S.last_address and S.last_address:find("^steam%.") then
            target = S.last_address
        end
    end
    if target then
        presence_shown = true
        local info = string.format(
            "%s|%s|%d/%d",
            S.net == SOLO and "menu" or "game",
            level_name(),
            S.lobby and S.lobby.count or math.max(#players(), 1),
            cfg.max_players
        )
        native(OP.SET_RICH, "connect", "-slendercoop=" .. target)
        native(OP.SET_RICH, "slendercoop", info)
        native(OP.SET_RICH, "status", "Co-op: " .. level_name())
    elseif presence_shown then
        presence_shown = false
        for _, k in ipairs({ "connect", "slendercoop", "status" }) do
            native(OP.SET_RICH, k, "")
        end
    end
end

local next_presence = 0
function steam.refresh_presence()
    next_presence = 0
end

-- Twice a second.
function steam.tick()
    if not steam.init() then
        return
    end
    local length = native(OP.JOINED)
    if length and length > 0 then
        steam.invited = steam.text(length)
    end
    watch_tunnel()
    if clock() > next_presence then
        next_presence = clock() + 4
        steam.update_presence()
    end
end

function steam.request_presence(friend_id)
    native(OP.ASK, friend_id)
end

function steam.invite(friend_id, text)
    return native(OP.INVITE, friend_id, text) == 1
end

function steam.open_invite_window(text)
    native(OP.OVERLAY, text)
end

return steam
