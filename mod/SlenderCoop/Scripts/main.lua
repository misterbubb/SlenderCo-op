-- SlenderCoop: co-op for Slender: The Arrival (Unreal Engine 5.3, Steam)
--
-- The game is built on a multiplayer shooter framework, so Unreal's listen server and replication do most of the work.
-- This mod moves everyone between chapters together and removes the single-player assumptions. A small native helper
-- (native/coop.c) hooks the few functions Lua can't reach.
--
-- See CONTRIBUTING.md for an overview of the modules.

local core = require("core")
if not core.ready then
    core.log("STOPPING: the native helper refused this game build. The game stays single-player.")
    return
end

local game = require("engine.game")
local hooks = require("engine.hooks")
local messages = require("engine.messages")
local screen = require("ui.screen")
local travel = require("session.travel")
local views = require("players.views")
local flashlight = require("players.flashlight")
local spectator = require("players.spectator")
local deaths = require("players.deaths")
local hands = require("players.hands")
local items = require("story.items")
local targeting = require("enemies.targeting")
local pages = require("enemies.pages")
local kate = require("enemies.kate")
local spawns = require("players.spawns")
local bodies = require("players.bodies")
local events = require("engine.events")
local steam = require("session.steam")
local lobby = require("session.lobby")
local menu = require("ui.menu")
local diagnostics = require("dev.diagnostics")
local recorder = require("ui.recorder")
local progress = require("session.progress")
local story = require("story.story")
local doors = require("story.doors")
local openings = require("story.openings")
local cutscenes = require("story.cutscenes")
local profiler = require("dev.profiler")
local ping = require("session.ping")
local monsters = require("enemies.monsters")
local sounds = require("players.sounds")

local native, N, log, try, cfg, S, SOLO = core.native, core.N, core.log, core.try, core.cfg, core.S, core.SOLO
local HOST, CLIENT, clock, valid, full_name, system_library =
    core.HOST, core.CLIENT, core.clock, core.valid, core.full_name, core.system_library
local world, players, controller_of = game.world, game.players, game.controller_of
local status, measure = screen.status, profiler.measure

-- Key bindings ----------------------------------------------------------------

local function on_key(key, what, fn)
    RegisterKeyBind(key, function()
        -- with two game windows on one PC, both receive the key
        if not core.is_focused() then
            return
        end
        ExecuteInGameThread(function()
            try(what, fn)
        end)
    end)
end
on_key(Key.F8, "F8", function()
    diagnostics.snapshot("F8")
end)
on_key(Key.SPACE, "skip, next player", function()
    if not cutscenes.vote() and S.local_dead then
        spectator.next_player()
    end
end)

-- Level changes ---------------------------------------------------------------

RegisterLoadMapPreHook(function()
    try("level unloads", core.forget_world)
end)

RegisterLoadMapPostHook(function()
    try("level loaded", function()
        local w, library = world(), system_library()
        if not w then
            return
        end
        S.level_loaded_at = clock()
        log("loaded %s", full_name(w))
        if not library:IsStandalone(w) and not library:IsServer(w) then
            items.remove_local_spawners()
            try("blank pages", items.clear_blank_pages)
        end
    end)
end)

RegisterInitGameStatePostHook(function()
    try("game state", function()
        local mode = FindFirstOf("ProjectXGameMode")
        if not valid(mode) then
            return
        end
        mode.MaxPlayers = cfg.max_players
        if valid(mode.GameSession) then
            mode.GameSession.MaxPlayers = cfg.max_players
        end
        -- Has to happen before BeginPlay, so items the level removes at startup are removed for clients too.
        if S.armed then
            items.share()
        end
    end)
end)

-- Each client says hello once it has loaded. The host replies with the current state of the chapter.
local hello_at = nil

messages.from_client.hello = function(version, player_state)
    local c = controller_of(player_state)
    if not c then
        return
    end
    if version ~= core.VERSION then
        log("a player has mod version %s", version)
        status("A player has another version of the mod")
    end
    flashlight.resend()
    recorder.resend()
    messages.to_client(c.pc, "setup|" .. progress.describe(true))
    items.send_list(c.pc)
    doors.send_list(c.pc)
    story.catch_up(c)
end

-- Connection ------------------------------------------------------------------

local ROLE_NAMES = { [SOLO] = "solo", [HOST] = "host", [CLIENT] = "client" }
local world_name = ""

-- A restarted chapter has the same name but counts as a new one, so clients have to say hello again.
core.on_new_world(function()
    world_name = ""
end)

local function connection_changed(before)
    core.set_role(ROLE_NAMES[S.net])
    log("now in %s as %s", world_name, ROLE_NAMES[S.net])
    if S.net == CLIENT then
        S.armed = false
        travel.connected()
        try("send rate", views.send_often)
        hello_at = clock() + 2
    elseif S.net == HOST then
        steam.refresh_presence()
    elseif S.armed and not game.in_main_menu() then
        status("Could not open the connection")
    end
    if before == CLIENT and S.net == SOLO and S.want_connected then
        travel.connection_lost()
    end
    native(N.MODE, S.net == SOLO and S.armed and HOST or S.net)
    diagnostics.level_started()
end

local function check_connection()
    local w, library = world(), system_library()
    if not w then
        return
    end
    -- while connecting, the engine already reports the main menu as a client world
    local alone = library:IsStandalone(w) or game.in_main_menu()
    local net = alone and SOLO or library:IsServer(w) and HOST or CLIENT
    local name = w:GetFullName()
    if name == world_name and net == S.net then
        return
    end
    local before = S.net
    world_name, S.net = name, net
    connection_changed(before)
end

-- The game shows every loading screen for at least 10 seconds, and clients can't start loading before the host is done.
local NORMAL_LOADING_MS = 10000
local loading_ms = NORMAL_LOADING_MS

local function set_loading_time()
    local co_op = S.net ~= SOLO or S.armed or S.joining or S.want_connected
    local wanted = co_op and math.floor(cfg.loading_screen_seconds * 1000) or NORMAL_LOADING_MS
    if wanted ~= loading_ms then
        loading_ms = wanted
        native(N.LOADING, wanted)
    end
end

-- Announces players who join or leave. During a restart everyone drops out and comes back, which is neither.
local crew = {} -- { count, seen, since, checked }

local function watch_crew(now)
    local seen = #players()
    -- new session
    if now - (crew.checked or 0) > 20 then
        crew = {}
    end
    crew.checked = now
    if seen ~= crew.seen then
        crew.seen, crew.since = seen, now
    end
    local settled = now - crew.since
    if seen == 0 then
        return
    end
    if not crew.count then
        if settled > 2 then
            crew.count = seen
        end
    elseif seen > crew.count and settled > 1 then
        crew.count = seen
        status("A player joined")
    elseif seen < crew.count and settled > 20 then
        crew.count = seen
        status("A player left")
    end
end

-- Main loop -------------------------------------------------------------------

local function every_frame(now)
    measure("views", views.tick)
    measure("spectator guard", spectator.guard)
    if S.local_dead then
        measure("spectator camera", try, "spectator camera", spectator.drive)
    end
    measure("bodies", bodies.tick)
    measure("light beams", flashlight.aim, spectator.flashlight_model()) -- has to run after bodies.tick
    measure("hands", hands.tick)
    measure("story", story.tick, now)
    measure("Kate", kate.tick, now)
end

local function say_hello(now)
    if hello_at and now > hello_at then
        hello_at = nil
        try("blank pages", items.clear_blank_pages) -- pages that arrived with the host's world
        messages.to_host("hello|" .. core.VERSION)
    end
end

-- Jobs that don't need to run every frame. Running all of them in the same frame causes a visible hitch, so each frame
-- only takes jobs from the queue until its time budget is used up.
local BUDGET = 1000 -- microseconds per frame
local ALWAYS, TOGETHER, AS_HOST, AS_CLIENT = 1, 2, 3, 4 -- when a job is active

local jobs = {
    { "connection", 0.1, ALWAYS, check_connection },
    { "loading time", 0.1, ALWAYS, set_loading_time },
    { "starts", 0.1, AS_HOST, spawns.tick },
    { "travel", 0.1, ALWAYS, travel.tick },
    { "lobby", 0.1, ALWAYS, lobby.tick },
    { "progress", 0.1, ALWAYS, progress.tick },
    { "flashlights", 0.1, TOGETHER, flashlight.tick },
    { "hands often", 0.1, TOGETHER, hands.fast_tick },
    { "enemies", 0.1, TOGETHER, targeting.tick },
    { "spectator", 0.1, TOGETHER, spectator.tick },
    { "deaths", 0.1, AS_HOST, deaths.tick },
    { "view report", 0.1, AS_CLIENT, views.report },
    { "hooks", 0.1, ALWAYS, hooks.tick },
    { "bodies slow", 0.5, TOGETHER, bodies.slow_tick },
    { "hands slow", 0.5, TOGETHER, hands.slow_tick },
    { "spectator slow", 0.5, TOGETHER, spectator.slow_tick },
    { "enemies slow", 0.5, TOGETHER, targeting.slow_tick },
    { "pages", 0.5, TOGETHER, pages.tick },
    { "Kate slow", 0.5, TOGETHER, kate.slow_tick },
    { "monsters often", 0.1, TOGETHER, monsters.fast_tick },
    { "monsters", 0.5, TOGETHER, monsters.tick },
    { "recorder", 0.5, TOGETHER, recorder.tick },
    { "crew", 0.5, TOGETHER, watch_crew },
    { "story slow", 0.5, TOGETHER, story.slow_tick },
    { "share items", 0.5, AS_HOST, items.share },
    { "doors", 0.5, AS_HOST, doors.share },
    { "local enemies", 0.5, AS_CLIENT, items.remove_local_enemies },
    { "hello", 0.5, AS_CLIENT, say_hello },
    { "ping", 1.0, TOGETHER, ping.tick },
    { "sounds", 0.5, TOGETHER, sounds.tick },
}
local due = {} -- job index -> next run time
local turn = 1 -- position in the queue

local function has_work(when)
    return when == ALWAYS
        or S.net ~= SOLO
            and world_name ~= ""
            and (when == TOGETHER or when == (S.net == HOST and AS_HOST or AS_CLIENT))
end

local function run_jobs(now)
    local began = profiler.now()
    for _ = 1, #jobs do
        local name, every, when, fn = table.unpack(jobs[turn])
        if now >= (due[turn] or 0) and has_work(when) then
            due[turn] = now + every
            measure(name, try, name, fn, now)
        end
        turn = turn % #jobs + 1
        if profiler.now() - began > BUDGET then
            return
        end
    end
end

LoopInGameThreadAfterFrames(1, function()
    local now = clock()
    profiler.next_frame(core.log_time())
    measure("events", events.tick)
    measure("enemies guard", targeting.guard)
    measure("menu", try, "menu", menu.tick)
    measure("lobby", try, "lobby", lobby.receive, now)
    measure("arrivals", openings.tick, now)
    measure("films", cutscenes.tick, now)
    if S.net ~= SOLO and not S.travelling and not game.in_main_menu() then
        try("every frame", every_frame, now)
    end
    measure("screen", screen.tick, now)
    measure("diagnostics", diagnostics.tick, now)
    run_jobs(now)
end)

log("ready, F8 writes a state dump to this log")
