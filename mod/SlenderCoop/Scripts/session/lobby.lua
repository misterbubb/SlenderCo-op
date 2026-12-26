-- The lobby. Players gather while still in their own main menu and vote for a chapter.
--
-- No level is loaded for this. The players exchange short text datagrams through the native helper (net.c). Since these
-- can get lost, nobody sends changes, only complete state: twice a second every member sends their name and vote to the
-- host, and the host sends the whole lobby to everyone. When a chapter starts, the lobby closes and the members connect
-- to the host's game.

local core = require("core")
local game = require("engine.game")
local steam = require("session.steam")
local travel = require("session.travel")
local screen = require("ui.screen")
local messages = require("engine.messages")
local progress = require("session.progress")

local native, N, log, try, cfg, S, SOLO, HOST =
    core.native, core.N, core.log, core.try, core.cfg, core.S, core.SOLO, core.HOST
local clock, valid, short_name = core.clock, core.valid, core.short_name
local status = screen.status

local lobby = {
    on_event = function() end, -- set by ui/menu.lua: "joined", "left" (reason), "starting" (chapter), "stopped", "following"
    revision = 0, -- increased whenever the players or their votes change
}

-- Native helper commands, see coop.c.
local OP = { OPEN = 40, CLOSE = 41, SEND = 42, RECEIVE = 43, RESOLVE = 44, RESOLVED = 45 }
local KIND = { ip = 1, steam = 2 }

local PROTOCOL = "7" -- increase whenever the message format changes
local PREFIX = "SC1L"
local PORT = 7777 -- the game's own port, only in use while a chapter is open
local SEND_EVERY = 0.5
local MEMBER_SILENT = 8 -- seconds
local HOST_SILENT = 12
local COUNTDOWN = 5
local PORT_PATIENCE = 6 -- seconds; the port may still be in use right after a chapter
local NAME_LENGTH = 32

local role = nil -- nil, "host", "joining" or "member"
local my_vote = nil -- level class, e.g. "LI_Level05_C"
local next_send, changed = 0, false

-- Host.
local members = {} -- in order of joining: { peer, token, name, version, vote, ping, seen, gone }
local open_deadline = nil -- deadline for opening the port
local direct_ip_deadline = nil -- deadline for additionally opening a Steam lobby for direct IP
local phase, chapter, phase_at = "gather", nil, 0 -- "gather", "countdown" or "go"
local setup = "" -- see session/progress.lua

-- Everyone else.
local host = {} -- { address, peer, port, who, since, seen, patience, direct, token, rounds }
local shared = nil -- last state received from the host: { players, max, everyone_votes, phase, seconds, chapter, me }

-- Messages --------------------------------------------------------------------

local function sanitize(text)
    text = text:gsub("[%c]", " "):gsub("^%s+", ""):gsub("%s+$", "")
    while #text > NAME_LENGTH or not utf8.len(text) and #text > 0 do
        text = text:sub(1, -2)
    end
    return text ~= "" and text or "Player"
end

-- Shortens long names.
function lobby.short(name)
    return utf8.len(name) > 20 and name:sub(1, utf8.offset(name, 19) - 1) .. "..." or name
end

local function send(peer, ...)
    return native(OP.SEND, peer, table.concat({ PREFIX, ... }, "\t")) == 1
end

-- Returns the next message: sender, verb, list of arguments.
local function receive()
    local peer, length = native(OP.RECEIVE)
    if not peer then
        return nil
    end
    local parts = {}
    for part in (steam.text(length) .. "\t"):gmatch("(.-)\t") do
        parts[#parts + 1] = part
    end
    if table.remove(parts, 1) ~= PREFIX then
        return peer, "", parts
    end
    return peer, table.remove(parts, 1) or "", parts
end

-- Only accepts known chapters, since this comes from other players.
local function chapter_from(text)
    return text and travel.is_chapter(text) and text or nil
end

-- Ping in milliseconds, or nil if invalid.
local function ping_from(text)
    local ms = math.tointeger(tonumber(text))
    return ms and ms >= 0 and ms < 10000 and ms or nil
end

local function my_name()
    local pc = game.local_pc()
    local ps = pc and pc.PlayerState
    return sanitize(valid(ps) and ps:GetPlayerName():ToString() or "Player")
end

local function mark_changed()
    changed, lobby.revision = true, lobby.revision + 1
end

-- State for the menu ----------------------------------------------------------

function lobby.role()
    return role
end

function lobby.is_open()
    return role == "host" or role == "member"
end

function lobby.who()
    return host.who or host.address
end

-- All players: { name, vote, ping, host, me }. If the host picks the chapter, only the host has a vote.
function lobby.players()
    if role == "host" then
        local list = { { name = my_name(), vote = my_vote, host = true, me = true } }
        for _, m in ipairs(members) do
            list[#list + 1] = { name = m.name, vote = cfg.everyone_votes and m.vote or nil, ping = m.ping }
        end
        return list
    end
    local list = shared and shared.players or {}
    for i, p in ipairs(list) do
        p.host, p.me = i == 1, i == shared.me
        if p.me and shared.everyone_votes then
            p.vote = my_vote -- show our own vote immediately, before the host confirms it
        end
    end
    return list
end

function lobby.max()
    return role == "host" and cfg.max_players or shared and shared.max or 4
end

function lobby.everyone_votes()
    if role == "host" then
        return cfg.everyone_votes
    end
    return not shared or shared.everyone_votes
end

-- Returns the votes per chapter, the number of voters, and the leading chapters.
function lobby.votes()
    local count, voted, most, leading = {}, 0, 0, {}
    for _, p in ipairs(lobby.players()) do
        if p.vote then
            voted = voted + 1
            count[p.vote] = (count[p.vote] or 0) + 1
            most = math.max(most, count[p.vote])
        end
    end
    for class, n in pairs(count) do
        if n == most then
            leading[#leading + 1] = class
        end
    end
    table.sort(leading)
    return count, voted, leading
end

-- The chapter that is about to start and the seconds left, or nil.
function lobby.starting()
    if role == "host" and phase ~= "gather" then
        return chapter, math.max(0, math.ceil(phase_at - clock()))
    elseif role == "member" and shared.phase ~= "gather" then
        return shared.chapter, math.max(0, math.ceil(shared.seconds - (clock() - host.seen)))
    end
end

-- Leaving ---------------------------------------------------------------------

local function reset()
    native(OP.CLOSE)
    role, my_vote, members, open_deadline, direct_ip_deadline, shared, host = nil, nil, {}, nil, nil, nil, {}
    phase, chapter = "gather", nil
    S.lobby = nil
    mark_changed()
end

-- `reason` is shown to the player; nil if they left on their own.
function lobby.leave(reason)
    if not role then
        return
    end
    for _ = 1, 2 do
        if role == "host" then
            for _, m in ipairs(members) do
                send(m.peer, "NO", "closed")
            end
        elseif host.peer then
            send(host.peer, "BYE", host.token)
        end
    end
    log("lobby: left as %s%s", role, reason and ", " .. reason or "")
    reset()
    S.armed = false
    native(N.MODE, SOLO)
    steam.use("ip")
    steam.refresh_presence()
    lobby.on_event("left", reason)
end

-- Host ------------------------------------------------------------------------

local function get_port()
    local result = native(OP.OPEN, KIND[steam.kind], PORT)
    if result == 1 then
        open_deadline = nil
        direct_ip_deadline = steam.kind == "steam" and clock() + PORT_PATIENCE or nil
        log("lobby: open (%s)", steam.kind)
    elseif clock() > open_deadline then
        log("lobby: could not open, error %s", tostring(result))
        lobby.leave(
            steam.kind == "steam" and "Steam would not open the lobby. See the log"
                or "Port " .. PORT .. " is taken. Is another copy hosting on this PC?"
        )
    end
end

-- Also opens a Steam lobby for direct IP. If the port is taken, it stays Steam only.
local function open_direct_ip(now)
    local result = native(OP.OPEN, KIND.ip, PORT)
    if result == 1 then
        direct_ip_deadline = nil
        log("lobby: also open for direct IP")
    elseif now > direct_ip_deadline then
        direct_ip_deadline = nil
        log("lobby: not open for direct IP, error %s", tostring(result))
    end
end

-- Opens a lobby. Returns an error message, or nil.
function lobby.open(kind)
    if role then
        lobby.leave()
    end
    core.load_config()
    if kind == "steam" and not steam.init() then
        return "Steam is not answering. Use Direct IP, or start the game from Steam"
    end
    steam.use(kind)
    role, S.lobby = "host", { count = 1 }
    S.armed, S.want_connected, open_deadline = true, false, clock() + PORT_PATIENCE
    native(N.MODE, HOST)
    get_port()
    mark_changed()
    steam.refresh_presence()
    return nil
end

local function member_at(peer)
    for i, m in ipairs(members) do
        if m.peer == peer then
            return m, i
        end
    end
end

local function remove_member(index, why)
    log("lobby: %s %s", members[index].name, why)
    status("%s left the lobby", members[index].name)
    table.remove(members, index)
    mark_changed()
end

local function on_hello(peer, protocol, version, token, vote, ping, name)
    if protocol ~= PROTOCOL or not name then
        send(peer, "NO", "version", core.VERSION)
        return
    end
    local m = member_at(peer)
    if not m then
        if phase == "go" or #members + 1 >= cfg.max_players then
            send(peer, "NO", phase == "go" and "started" or "full")
            return
        end
        local kind = peer >> 48 == 0 and "ip" or "steam" -- Steam ids use the upper 16 bits, see net.c
        m = { peer = peer, kind = kind }
        members[#members + 1] = m
    end
    if m.token ~= token then -- new player, or the same address after a restart of the game
        m.token, m.version, m.name, m.gone = token, version, nil, false
    end
    m.seen, m.ping = clock(), ping_from(ping)
    name, vote = sanitize(name), chapter_from(vote)
    if m.name ~= name or m.vote ~= vote then
        if not m.name then
            log("lobby: %s joined (%s), mod %s", name, m.kind, version)
            status(
                version == core.VERSION and "%s joined the lobby" or "%s joined with another version of the mod",
                name
            )
        end
        m.name, m.vote = name, vote
        mark_changed()
    end
end

local function send_lobby()
    local line = { "LOBBY", PROTOCOL, core.VERSION, 0, cfg.max_players, cfg.everyone_votes and 1 or 0, phase }
    line[#line + 1] = string.format("%.1f", math.max(0, phase_at - clock()))
    line[#line + 1] = (chapter or "") .. (phase == "go" and "|" .. setup or "")
    for _, p in ipairs(lobby.players()) do
        line[#line + 1] = p.name
        line[#line + 1] = p.vote or ""
        line[#line + 1] = p.ping or ""
    end
    for i, m in ipairs(members) do
        line[4] = i + 1 -- index of this member in the player list
        send(m.peer, table.unpack(line))
    end
end

-- Everyone knows about the start: open the chapter so the members can join.
local function launch()
    local class, count = chapter, #members
    log("lobby: starting %s with %d member(s)", class, count)
    reset() -- frees the port for the game
    travel.host_travel(travel.level_address(class), 1, 0, nil, count)
end

local function receive_as_host()
    local peer, verb, rest = receive()
    while peer do
        local m, index = member_at(peer)
        if verb == "HELLO" then
            on_hello(peer, table.unpack(rest))
        elseif verb == "PING" and m then
            send(peer, "PONG", rest[1] or "")
        elseif verb == "BYE" and m and m.token == rest[1] then
            remove_member(index, "left")
        elseif verb == "GONE" and m and m.token == rest[1] then
            m.gone = true
        end
        peer, verb, rest = receive()
    end
end

local function host_tick(now)
    if open_deadline then
        get_port()
        return
    end
    if direct_ip_deadline then
        open_direct_ip(now)
    end
    for i = #members, 1, -1 do
        if now - members[i].seen > MEMBER_SILENT then
            remove_member(i, "went silent")
        end
    end
    if phase == "countdown" and now >= phase_at then
        phase, phase_at, setup = "go", now + 2, progress.describe(false)
    end
    if phase == "go" then
        local waiting = false
        for _, m in ipairs(members) do
            waiting = waiting or not m.gone
        end
        if not waiting or now > phase_at then
            launch()
            return
        end
        next_send = 0
    end
    if changed or now >= next_send then
        next_send, changed = now + SEND_EVERY, false
        S.lobby.count = #members + 1
        send_lobby()
    end
end

-- Host: starts the countdown for `class`, or for the chapter with the most votes. Returns an error message, or nil.
function lobby.start(class)
    if role ~= "host" or phase ~= "gather" then
        return nil
    end
    if not class then
        local _, _, leading = lobby.votes()
        if #leading == 0 then
            return cfg.everyone_votes and "Vote for a chapter first" or "Pick a chapter first"
        end
        class = leading[math.random(#leading)]
        if #leading > 1 then
            status("A tie. %s was picked at random", travel.chapter_name(class))
        end
    end
    chapter = class
    phase, phase_at = "countdown", clock() + (#members > 0 and COUNTDOWN or 0)
    mark_changed()
    lobby.on_event("starting", travel.chapter_name(class))
end

function lobby.cancel_start()
    if role == "host" and phase == "countdown" then
        phase, chapter = "gather", nil
        mark_changed()
        lobby.on_event("stopped")
    end
end

-- Joining ---------------------------------------------------------------------

-- Options:
-- who: name of the host, for the menu
-- patience: seconds to look for the lobby
-- direct: try to join the host's running game if there is no lobby
function lobby.join(address, options)
    if role then
        lobby.leave()
    end
    local kind = address:find("^steam%.") and "steam" or "ip"
    if kind == "steam" and not steam.init() then
        lobby.on_event("left", "Steam is not answering. Start the game from Steam")
        return
    end
    steam.use(kind)
    if native(OP.OPEN, KIND[kind], 0) ~= 1 then
        steam.use("ip")
        lobby.on_event("left", "This connection type could not be set up. See the log")
        return
    end
    local where, port = address:match("^(.-):(%d+)$")
    role, S.last_address, next_send = "joining", address, 0
    host = {
        address = address,
        port = tonumber(port) or PORT,
        since = clock(),
        token = tostring(math.random(1, 1 << 30)),
        who = options.who,
        direct = options.direct,
        patience = options.patience or kind == "steam" and 12 or 4,
        steam_id = kind == "steam" and math.tointeger(tonumber(address:match("%d+"))) or nil,
    }
    host.peer = host.steam_id
    if not host.peer then
        native(OP.RESOLVE, where or address)
    end
    log("lobby: looking for %s", address)
    mark_changed()
end

-- Joins the host's game, which is running or still loading.
local function join_game(after, class)
    local address, who = host.address, host.who
    log("lobby: on to the game at %s", address)
    reset()
    native(N.MODE, SOLO)
    lobby.following = { address = address, who = who, at = clock() + after, expected = after > 0, chapter = class }
    lobby.on_event("following")
end

local REASONS = {
    full = "That lobby is full",
    started = "The host is just starting a chapter. Try again in a moment",
    closed = "The host closed the lobby",
}

local function on_lobby(parts)
    local protocol, version, me, max, everyone_votes, new_phase, seconds, class = table.unpack(parts)
    local setup
    class, setup = (class or ""):match("^([^|]*)|?(.*)$")
    if protocol ~= PROTOCOL then
        lobby.leave("The host has mod version " .. sanitize(version or "?") .. ", you have " .. core.VERSION)
        return
    end
    local list = {}
    parts[7] = "" -- ignore the countdown and pings when checking for changes
    for i = 9, #parts - 2, 3 do
        if #list < 8 then
            list[#list + 1] =
                { name = sanitize(parts[i]), vote = chapter_from(parts[i + 1]), ping = ping_from(parts[i + 2]) }
        end
        parts[i + 2] = ""
    end
    local line, before, old_phase =
        table.concat(parts, "\t"), shared and shared.line, shared and shared.phase or "gather"
    shared = {
        line = line,
        players = list,
        me = tonumber(me),
        max = tonumber(max) or 4,
        everyone_votes = everyone_votes == "1",
        phase = new_phase,
        seconds = tonumber(seconds) or 0,
        chapter = chapter_from(class),
    }
    S.lobby = { count = #list }
    if role == "joining" then
        role = "member"
        native(N.MODE, core.CLIENT) -- chapter clicks are votes from now on, see engine/events.lua
        log("lobby: joined, %d player(s), host has mod %s", #list, version)
        if version ~= core.VERSION then
            status("The host has another version of the mod")
        end
        steam.refresh_presence()
        lobby.on_event("joined")
    end
    if line ~= before then
        mark_changed()
    end
    if new_phase == "countdown" and old_phase == "gather" and shared.chapter then
        lobby.on_event("starting", travel.chapter_name(shared.chapter))
    elseif new_phase == "gather" and old_phase == "countdown" then
        lobby.on_event("stopped")
    end
    if new_phase == "go" then
        for _ = 1, 3 do
            send(host.peer, "GONE", host.token)
        end
        progress.apply(setup)
        join_game(2, shared.chapter)
    end
end

local function find_host()
    local found = native(OP.RESOLVED)
    if found == -1 then
        lobby.leave("There is no such address")
    elseif found ~= 0 then
        host.peer = found << 16 | host.port
    end
end

-- Round trip time in milliseconds. Messages also wait for the next frame on both ends, so the lowest of the last few
-- samples is the most accurate.
local PING_SAMPLES = 8

local function now_ms()
    return native(N.MICROSECONDS) // 1000
end

local function round_trip()
    return host.rounds and #host.rounds > 0 and math.min(table.unpack(host.rounds)) or nil
end

local function on_pong(stamp)
    local ms = stamp and now_ms() - stamp
    if ms and ms >= 0 and ms < 10000 then
        host.rounds = host.rounds or {}
        table.insert(host.rounds, ms)
        if #host.rounds > PING_SAMPLES then
            table.remove(host.rounds, 1)
        end
    end
end

local function receive_as_client(now)
    local peer, verb, parts = receive()
    while peer do
        if peer == host.peer and verb == "LOBBY" then
            host.seen = now
            on_lobby(parts)
        elseif peer == host.peer and verb == "PONG" then
            on_pong(math.tointeger(tonumber(parts[1])))
        elseif peer == host.peer and verb == "NO" then
            lobby.leave(
                REASONS[parts[1]]
                    or "The host has mod version " .. sanitize(parts[2] or "?") .. ", you have " .. core.VERSION
            )
        end
        if not role then
            return
        end
        peer, verb, parts = receive()
    end
end

local function client_tick(now)
    if not host.peer then
        find_host()
        if not host.peer then
            return
        end
    end
    if role == "member" and now - host.seen > HOST_SILENT then
        lobby.leave("The lobby does not answer any more")
        return
    end
    if role == "joining" then
        local in_game = false
        if host.steam_id and now > (host.next_look or 0) then
            host.next_look = now + 1.5
            steam.request_presence(host.steam_id)
            in_game = steam.rich_presence(host.steam_id, "slendercoop"):find("^game|") ~= nil
        end
        if in_game or now - host.since > host.patience then
            if host.direct then
                join_game(0)
            else
                lobby.leave("The lobby could not be found again")
            end
            return
        end
    end
    if changed or now >= next_send then
        next_send, changed = now + SEND_EVERY, false
        send(host.peer, "HELLO", PROTOCOL, core.VERSION, host.token, my_vote or "", round_trip() or "", my_name())
        send(host.peer, "PING", now_ms())
    end
end

-- Votes -----------------------------------------------------------------------

-- Called when a chapter is clicked while in a lobby. This only selects it, the host starts it separately.
function lobby.pick(class)
    if not chapter_from(class) then
        return
    end
    if lobby.starting() then
        status("%s is about to start", travel.chapter_name(lobby.starting()))
        return
    end
    if not lobby.everyone_votes() and role ~= "host" then
        status("The host picks the chapter")
        return
    end
    my_vote = class
    mark_changed()
    status(lobby.everyone_votes() and "You voted for %s" or "You picked %s", travel.chapter_name(class))
end

local tiles_marked = false

-- Shows the number of votes on each tile of the chapter selection.
local function mark_tiles()
    local count = lobby.is_open() and lobby.everyone_votes() and lobby.votes() or {}
    for _, tile in ipairs(FindAllOf("W_Sub_ChapterEntry_C") or {}) do
        -- skip the widget templates
        if valid(tile) and tile:GetFullName():find("/Engine/Transient", 1, true) then
            local class, label = short_name(tile.GotoLevel), tile.DisplayText
            local n, unlocked = count[class] or 0, tile.ButtonArea.btn_Button.bIsEnabled
            local name = unlocked and travel.is_chapter(class) and travel.chapter_name(class) or ""
            local wanted = n > 0 and string.format("(%d) %s", n, name) or name
            -- compare with the actual text, because the game resets it whenever the page opens
            if label.Text:ToString() ~= wanted then
                label["Set Text"](label, FText(wanted), false, false)
            end
        end
    end
end

-- Returning from a chapter ----------------------------------------------------

local resume_with = nil -- what to do in the main menu: { host, kind } or { address, options }

-- Host: takes all clients back to the main menu and into a new lobby.
local function recall_clients(finished)
    local guests = 0
    for _, c in ipairs(game.controllers()) do
        guests = guests + (c.is_local and 0 or 1)
    end
    if guests > 0 then
        resume_with = { host = true, kind = steam.kind }
        messages.to_all_clients(finished and "lobby|finished" or "lobby")
    end
    return guests
end

-- Returns everyone to the main menu.
function lobby.leave_chapter(level, absolute, completed)
    -- wait a few frames so the message gets out to the clients
    local wait = S.net == HOST and recall_clients(completed == 1) > 0 and 4 or 1
    S.armed, S.want_connected = false, false
    ExecuteInGameThreadAfterFrames(wait, function()
        try("to the menu", travel.load_level, level, absolute, completed, 0)
    end)
end

messages.from_host.lobby = function(rest)
    resume_with = { address = S.last_address }
    travel.stop_joining()
    travel.to_menu(rest == "finished")
end

-- Called when the main menu is ready. Returns true if there is a lobby to return to.
function lobby.resume()
    local what = resume_with
    resume_with = nil
    if not what then
        return false
    end
    if what.host then
        local problem = lobby.open(what.kind)
        if problem then
            status("%s", problem)
        end
        return not problem
    end
    -- the host may need longer to load the menu
    lobby.join(what.address, what.options or { patience = 40, who = "the host" })
    return role ~= nil
end

-- Leaves the current chapter to join a lobby.
function lobby.join_from_chapter(address, who)
    resume_with = { address = address, options = { who = who, direct = true } }
    travel.to_menu()
end

-- Every frame -----------------------------------------------------------------

-- Runs every frame instead of through the job queue, since any delay here would add to the measured ping.
function lobby.receive(now)
    if role == "host" then
        receive_as_host()
    elseif role and host.peer then
        receive_as_client(now)
    end
end

-- Ten times a second ----------------------------------------------------------

local next_tiles = 0

function lobby.tick(now)
    if role == "host" then
        host_tick(now)
    elseif role then
        client_tick(now)
    end
    if (role or tiles_marked) and now > next_tiles and game.in_main_menu() then
        next_tiles, tiles_marked = now + 0.5, role ~= nil
        mark_tiles()
    end
    local following = lobby.following
    if following and now > following.at then
        lobby.following = nil
        travel.join(following.address, following.expected)
    end
end

core.on_new_world(function()
    tiles_marked = false
    if role then
        reset()
    end
end)

return lobby
