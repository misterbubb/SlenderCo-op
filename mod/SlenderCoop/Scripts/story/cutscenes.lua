-- Synchronizes films, scenes and the credits. Everyone starts them at the same time and they are skipped by vote.
--
-- Every machine plays its own copy. When one is about to start, it is held at the beginning and reported to the host,
-- who releases it once everyone is ready. While it plays, each player can vote to skip with Space or Escape. When
-- everyone who is watching has voted, it is skipped for all.
--
-- film: the two videos of the Prologue; the first one is blocked natively before it opens, see coop.c
-- scene: an in-engine level sequence, listed in story/chapters.lua
-- credits: not held, only skipped together

local core = require("core")
local game = require("engine.game")
local hooks = require("engine.hooks")
local messages = require("engine.messages")
local screen = require("ui.screen")
local chapters = require("story.chapters")

local native, N, log, try, S = core.native, core.N, core.log, core.try, core.S
local SOLO, HOST, CLIENT, clock, valid = core.SOLO, core.HOST, core.CLIENT, core.clock, core.valid
local address, short_name, game_library = core.address, core.short_name, core.game_library
local world, controllers, local_pc = game.world, game.controllers, game.local_pc

local cutscenes = {}

local OPENING = "IntroSequence" -- the opening film of the Prologue
local CREDITS = "Credits"
local HOST_TIMEOUT = 45 -- seconds the host waits for missing players
local CLIENT_TIMEOUT = 60 -- seconds until a client gives up waiting for the host
local REPORT_EVERY = 1
local FORCE_START_AFTER = 8 -- seconds until the host may start without the others
local OPENING_TIMEOUT = 8 -- seconds after the local pawn has spawned
local GATE_MS = 500 -- the native gate reopens by itself after this time
local PROMPT_SECONDS = 8
local BEFORE_THE_END = 0.15

-- Local state
local widgets = {} -- film players and credits shown in this level
local sequences = nil -- { id, actor, ends, opening }
-- { id, kind, object, ends, state = "held" | "running", since, asked, voted, prompt_until, votes, voters }
local current = nil
local released, skipped, finished = {}, {}, {} -- by id
local opening_done, spawned_at = false, nil

-- Host state
local ready, votes, over = {}, {}, {} -- by id
local first_ready = {} -- by id
local last_count = {}

local function in_coop()
    return S.net ~= SOLO or S.armed or S.want_connected
end

local function my_id()
    local pc = local_pc()
    return pc and valid(pc.PlayerState) and pc.PlayerState.PlayerId or nil
end

-- Detecting films and scenes --------------------------------------------------

local function track_widget(kind, class)
    return function(context)
        local widget = context:get()
        if widget:GetClass():GetFName():ToString() ~= class then
            return -- the hook also fires for other widgets with a function of the same name
        end
        for _, known in ipairs(widgets) do
            if known.at == widget:GetAddress() then
                return
            end
        end
        widgets[#widgets + 1] = { widget = widget, at = widget:GetAddress(), kind = kind }
    end
end
hooks.after(
    "/Game/Blueprints/UI/Slender/W_MoviePlayer.W_MoviePlayer_C:Construct",
    "films",
    track_widget("film", "W_MoviePlayer_C"),
    true
)
hooks.after(
    "/Game/Blueprints/UI/W_Credits.W_Credits_C:OnWidgetVisible",
    "credits",
    track_widget("credits", "W_Credits_C")
)

local function find_widget()
    for _, known in ipairs(widgets) do
        if valid(known.widget) and known.widget:IsInViewport() then
            local id = known.kind == "credits" and CREDITS or short_name(known.widget.DisplayedMovie)
            if id ~= "none" and not finished[id] then
                return { id = id, kind = known.kind, object = known.widget }
            end
        end
    end
end

local function list_sequences(map)
    local chapter = chapters.list[map]
    if not chapter or not chapter.scenes then
        return {}
    end
    if not game.level_script() then
        return nil -- not loaded yet
    end
    local list = {}
    for _, scene in ipairs(chapter.scenes) do
        local actor = game.find_placed(scene[1])
        if actor then
            list[#list + 1] = { id = scene[1], actor = actor, ends = scene.ends, opening = scene.opening }
        else
            log("scene %s not found in this chapter", scene[1])
        end
    end
    return list
end

local function find_sequence()
    for _, scene in ipairs(sequences or {}) do
        local player = not finished[scene.id] and valid(scene.actor) and scene.actor:GetSequencePlayer()
        if valid(player) and player:IsPlaying() then
            return { id = scene.id, kind = "scene", object = player, ends = scene.ends, opening = scene.opening }
        end
    end
end

local function is_running(film)
    if film.kind == "gate" then
        return true
    elseif not valid(film.object) then
        return false
    elseif film.kind == "scene" then
        return film.state == "held" or film.object:IsPlaying()
    end
    return film.object:IsInViewport()
end

-- Hold, release, skip ---------------------------------------------------------

-- Called repeatedly, because a film that is still opening starts on its own later.
local function hold(film)
    local player = film.kind == "scene" and film.object or film.kind == "film" and film.object.MediaPlayer
    if player and player:IsPlaying() then
        player:Pause()
    end
end

local function release(film)
    if film.kind == "scene" then
        film.object:Play()
    elseif film.kind == "film" then
        film.object.MediaPlayer:Play()
    end
end

-- The story continues from the "finished" event of a scene, which only fires if it plays past its last frame. So jump
-- to just before the end.
local function skip_scene(film)
    game_library():StopAnnouncer(world())
    film.object:Pause()
    film.object:SetPlaybackPosition({ Time = film.ends - BEFORE_THE_END, PositionType = 1, UpdateMethod = 1 })
    film.object:Play()
end

local function skip(film)
    log("%s: skipped", film.id)
    film.skipped_at = clock()
    if film.kind == "scene" then
        skip_scene(film)
    elseif film.kind == "film" then
        film.object:CleanUpAndClose()
    elseif film.kind == "credits" then
        film.object:EndCredits()
    end
end

local function start(film)
    if film.kind == "gate" then
        opening_done, current = true, nil
        native(N.FILM_GATE, 0)
        return
    end
    if film.state == "held" then
        release(film)
    end
    film.state, film.started = "running", clock()
    film.prompt_until = clock() + PROMPT_SECONDS
end

-- Host ------------------------------------------------------------------------

local function send(what, id, rest)
    messages.to_all_clients(string.format("film|%s|%s|%s", what, id, rest or ""))
end

local function connected_players()
    local ids = {}
    for _, c in ipairs(controllers()) do
        ids[c.id] = true
    end
    return ids
end

local function count(set, among)
    local n = 0
    for id in pairs(set or {}) do
        n = n + (among[id] and 1 or 0)
    end
    return n
end

local function release_for_all(id, why)
    log("%s: starts for everyone, %s", id, why)
    released[id] = true
    send("go", id)
end

local function player_ready(id, who)
    if not ready[id] then
        ready[id], votes[id], over[id], first_ready[id] = {}, {}, {}, clock()
    end
    released[id] = released[id] or id == CREDITS or nil
    if not ready[id][who] then
        ready[id][who] = true
        log("%s: player %d is ready", id, who)
    end
end

-- For opening scenes, include players who are still loading.
local function expected_players(id, present)
    local n = count(present, present)
    local film = current
    local opening = film and film.id == id and (film.kind == "gate" or film.opening)
    return opening and math.max(n, S.expected_players or 0) or n
end

local function host_tick(now)
    local present = connected_players()
    for id, players_ready in pairs(ready) do
        if not released[id] then
            local n, of = count(players_ready, present), expected_players(id, present)
            if n >= of then
                release_for_all(id, n .. " ready")
            elseif now - first_ready[id] > HOST_TIMEOUT then
                release_for_all(id, string.format("only %d of %d ready", n, of))
            end
        elseif not skipped[id] then
            local watching = {}
            for player in pairs(players_ready) do
                watching[player] = present[player] and not over[id][player] or nil
            end
            local n, of = count(votes[id], watching), count(watching, watching)
            local text = n .. "|" .. of
            if n > 0 and n >= of then
                skipped[id] = true
                send("skip", id)
            elseif n > 0 and text ~= last_count[id] then
                last_count[id] = text
                send("votes", id, text)
                cutscenes.set_votes(id, n, of)
            end
        end
    end
end

function cutscenes.set_votes(id, n, of)
    if current and current.id == id then
        current.votes, current.voters = n, of
    end
end

messages.from_client.film = function(rest, player_state)
    local what, id = rest:match("^(%w+)|([^|]*)")
    local who = player_state.PlayerId
    if what == "ready" then
        player_ready(id, who)
        if released[id] then
            for _, c in ipairs(controllers()) do
                if c.id == who then
                    messages.to_client(c.pc, string.format("film|%s|%s|", skipped[id] and "skip" or "go", id))
                end
            end
        end
    elseif ready[id] and what == "vote" then
        votes[id][who] = true
    elseif ready[id] and what == "over" then
        over[id][who] = true
    end
end

messages.from_host.film = function(rest)
    local what, id, n, of = rest:match("^(%w+)|([^|]*)|(%d*)|?(%d*)$")
    if what == "go" then
        released[id] = true
    elseif what == "skip" then
        released[id], skipped[id] = true, true
    elseif what == "votes" then
        cutscenes.set_votes(id, tonumber(n), tonumber(of))
    end
end

-- Reports to the host, which may be this machine.
local function report(what, id)
    if S.net == CLIENT then
        messages.to_host("film|" .. what .. "|" .. id)
        return
    end
    local me = my_id()
    if S.net ~= HOST or not me then
        return
    elseif what == "ready" then
        player_ready(id, me)
    elseif ready[id] then
        (what == "vote" and votes or over)[id][me] = true
    end
end

-- Voting ----------------------------------------------------------------------

-- Called for Space, Escape and the controller's back button. Returns true if there was something to vote on.
function cutscenes.vote()
    local film = current
    if not film or not in_coop() then
        return false
    end
    if film.state == "held" then
        if S.net == HOST and ready[film.id] and not released[film.id] and clock() - film.since > FORCE_START_AFTER then
            release_for_all(film.id, "the host did not want to wait any longer")
        end
    elseif not film.voted then
        film.voted = true
        log("%s: this player wants to skip", film.id)
        report("vote", film.id)
    end
    return true
end

-- Prompts ---------------------------------------------------------------------

-- Spelled out, because the handwriting font has no readable digits.
local NUMBERS = { "one", "two", "three", "four" }
local function number(n)
    return NUMBERS[n] or "many"
end

local function vote_text(film, now)
    local n, of = film.votes or 0, film.voters or 0
    if film.skipped_at then
        return nil
    elseif n > 0 and of > 2 then
        return (number(n):gsub("^%l", string.upper))
            .. " of "
            .. number(of)
            .. (n == 1 and " wants to skip" or " want to skip")
    elseif film.voted then
        return of > 1 and "Waiting for your teammate to skip" or nil
    elseif n > 0 then
        return "Your teammate wants to skip. Press Space to skip"
    elseif now < film.prompt_until then
        return "Press Space to skip"
    end
end

local function update_prompt(now)
    local film = current
    if not film then
        screen.film = nil
    elseif film.state == "held" then
        local waited, opening = now - film.since, film.kind == "gate" or film.opening
        screen.film = {
            black = opening,
            head = waited > 0.7 and "Waiting for the others" or nil,
            hint = S.net == HOST and waited > FORCE_START_AFTER and "Press Space to start without them" or nil,
        }
    else
        screen.film = { corner = vote_text(film, now) }
    end
end

-- Every frame -----------------------------------------------------------------

-- The opening film of the Prologue is held before it is created: the game keeps requesting it and gets nothing.
local function update_gate(map, now)
    if opening_done or map ~= "Level01_Prologue" then
        return
    end
    spawned_at = spawned_at or game.pawn_of(local_pc()) and now or nil
    if not current and spawned_at and now - spawned_at > OPENING_TIMEOUT then
        opening_done = true -- no opening film this time; don't block the next one
        native(N.FILM_GATE, 0)
        return
    end
    if native(N.FILM_GATE, GATE_MS) > 0 and not current then
        current = { id = OPENING, kind = "gate", state = "held", since = now, asked = 0 }
        log("%s: held", OPENING)
    end
end

local function on_started(film, now)
    current = film
    film.since, film.asked = now, 0
    if released[film.id] or film.kind == "credits" then
        start(film)
        log("%s: on", film.id)
        report("ready", film.id)
    else
        film.state = "held"
        hold(film)
        log("%s: held", film.id)
    end
end

local function update_held(film, now)
    if released[film.id] then
        start(film)
        log("%s: goes on after %.1f s", film.id, now - film.since)
        return
    end
    hold(film)
    if now - film.since > CLIENT_TIMEOUT then
        log("%s: no word from the host", film.id)
        released[film.id] = true
    elseif now - film.asked > REPORT_EVERY then
        film.asked = now
        report("ready", film.id)
    end
end

local function update_running(film, now)
    if film.kind == "credits" then
        film.object:SetVisibility(3) -- ignore mouse clicks, which would end the credits for this player only
    end
    if skipped[film.id] and not film.skipped_at and now - film.started > 0.3 then
        skip(film)
    elseif film.kind == "scene" and film.skipped_at and now - film.skipped_at > 2 and not film.hurried then
        film.hurried = true
        log("%s: still running, hurrying it along", film.id)
        film.object:SetPlayRate(50.0)
    end
end

local function update(now)
    local map = game.map_name()
    sequences = sequences or list_sequences(map)
    update_gate(map, now)
    if not current then
        local film = find_widget() or find_sequence()
        if film then
            on_started(film, now)
        end
        return
    end
    local film = current
    if not is_running(film) then
        log("%s: over", film.id)
        finished[film.id], current = true, nil
        report("over", film.id)
    elseif film.state == "held" then
        update_held(film, now)
    else
        update_running(film, now)
    end
end

function cutscenes.tick(now)
    if not in_coop() or S.travelling or game.in_main_menu() or not world() then
        current, screen.film = nil, nil
        return
    end
    try("films", update, now)
    if S.net == HOST then
        try("films, host", host_tick, now)
    end
    local film = current
    native(N.FILM_WIDGET, film and (film.kind == "film" or film.kind == "credits") and address(film.object) or 0)
    update_prompt(now)
end

core.on_new_world(function()
    widgets, sequences, current = {}, nil, nil
    released, skipped, finished = {}, {}, {}
    opening_done, spawned_at = false, nil
    ready, votes, over, first_ready, last_count = {}, {}, {}, {}, {}
    screen.film = nil
    native(N.FILM_WIDGET, 0)
end)

return cutscenes
