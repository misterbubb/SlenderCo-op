-- Shares story events between all players.
--
-- The game's level scripts are written for a single player. They run on every machine and only know "player 0", which
-- is always the local player. So every machine plays the whole story for its own player, and this module makes sure
-- that an event that happens on one machine happens exactly once on all of them, and that players who join later catch
-- up.
--
-- chapters.lua lists the events of each chapter. Enemies, item placement and level changes are controlled by the host
-- alone.

local core = require("core")
local game = require("engine.game")
local hooks = require("engine.hooks")
local messages = require("engine.messages")
local door_gates = require("story.door_gates")
local inventory = require("story.inventory")
local randomness = require("story.randomness")
local regroup = require("story.regroup")
local state = require("story.state")
local windows = require("story.windows")
local zones = require("story.zones")
require("story.interactions")

local log, try, S = core.log, core.try, core.S
local SOLO, HOST, CLIENT, clock, valid, prop = core.SOLO, core.HOST, core.CLIENT, core.clock, core.valid, core.prop
local address, short_name, full_name = core.address, core.short_name, core.full_name
local players, controllers, local_pc = game.players, game.controllers, game.local_pc
local location, distance_squared = game.location, game.distance_squared

local story = {}

local GRACE = 1.5 -- seconds a machine gets to trigger an event on its own
local GIVE_UP = 20 -- seconds

local happened = {} -- event index -> has run on this machine
local shared = {} -- event index -> has been shared
local waiting = {} -- events from other players that haven't run here yet: { index, who, at, since }, in order
local walked_in = false -- the local player is indoors

-- Events ----------------------------------------------------------------------

local function name_of(index)
    local event = state.chapter and state.chapter.events and state.chapter.events[index]
    return event and event[1]:gsub("^BndEvt__%w-_", ""):gsub("_K2Node.*_", " "):gsub("Signature$", "") or "?"
end

-- Logs the randomly chosen key of the Prologue, which stays hidden until someone finds the flashlight.
local function log_chosen_item()
    local item = prop(state.level_script(), state.chapter.chosen_item)
    if not valid(item) then
        log("no chosen item here")
        return
    end
    local at = location(item)
    log(
        "chosen item %s at (%.0f,%.0f,%.0f): hidden=%s in reach=%s can be used=%s",
        short_name(item),
        at.X,
        at.Y,
        at.Z,
        tostring(item.bHidden),
        tostring(item:GetActorEnableCollision()),
        tostring(item.InteractableComponent:IsActive())
    )
end

-- Co-op specific consequences of an event, see the attributes in chapters.lua.
local function apply_effects(event, index, who)
    if event.once then
        local trigger = game.find_placed(event.once)
        if trigger then
            trigger:SetActorEnableCollision(false)
        else
            log("trigger %s not found in this chapter", event.once)
        end
    end
    local all_in = door_gates.has_waited(index) -- everyone is already here
    if (event.gather or event.shuts) and who and not all_in then
        state.later(0.3, function()
            regroup.gather(who, name_of(index), regroup.NEAR)
        end)
    end
    if event.shuts and who and not all_in then
        regroup.follow(who, name_of(index))
    end
    local pawn = state.my_pawn()
    if event.posture and pawn then
        pawn[event.posture == "down" and "Crouch" or "UnCrouch"](pawn, false)
    end
    if event.slows then
        for _, p in ipairs(players()) do
            if p.pawn and address(p.pawn) ~= address(pawn) then
                p.pawn.CustomTimeDilation = 1.0
            end
        end
    end
    if event.freeze and pawn then
        pawn:ModifyCanMove(false)
    end
    if state.chapter.chosen_item and event.needs == "flashlight" then
        state.later(1, log_chosen_item)
    end
    if event.darkens and pawn then
        local flashlight = state.flashlight_of(pawn)
        if flashlight then
            flashlight:KillFlashlight()
        end
    end
    if event.apart then
        state.later(1, function()
            local place = 0
            for i, p in ipairs(players()) do
                place = p.id == state.my_id() and i - 1 or place
            end
            pawn = state.my_pawn()
            if pawn and place > 0 and not S.local_dead then
                local at, turn = location(pawn), math.rad(place * 90)
                local step = state.half_height(pawn) * 0.8
                pawn:K2_SetActorLocation(
                    { X = at.X + math.cos(turn) * step, Y = at.Y + math.sin(turn) * step, Z = at.Z },
                    true,
                    {},
                    false
                )
            end
        end)
    end
end

-- An event has just run on this machine, by itself or through run().
local function on_event(index, who)
    local event = state.chapter.events[index]
    if not happened[index] then
        happened[index] = true
        log("event %s, player %s", name_of(index), tostring(who))
        try("after " .. event[1], apply_effects, event, index, who)
    end
    if shared[index] then
        return
    end
    shared[index] = true
    local text = string.format("event|%s|%d|%s", state.map, index, tostring(who or ""))
    if S.net == HOST then
        state.broadcast(text)
    else
        messages.to_host(text)
    end
end

-- Arguments for the level script functions, as names of the values in run(). The first matching pattern is used.
local ARGUMENTS = {
    { "BeginOverlapSignature$", "nobody", "pawn" },
    { "OnPickedUp", "pawn", "nobody" },
    { "PickedUp$", "pawn", "nobody" },
    { "OnInteractedWith$", "pawn" },
    { "OnTriggered$", "pawn" },
    { "DoorEventSignature$", "pc" },
    { "OnTryButton$", "accepted" },
    { "OnFlashlightAdded$", "flashlight" },
}

local function arguments_for(name, values)
    for _, rule in ipairs(ARGUMENTS) do
        if name:find(rule[1]) then
            local list = {}
            for i = 2, #rule do
                list[i - 1] = values[rule[i]]
            end
            return table.unpack(list, 1, #rule - 1)
        end
    end
end

-- Runs an event that didn't happen on this machine. Returns false if that isn't possible yet.
local function run(index, who)
    local event, script = state.chapter.events[index], state.level_script()
    local own = { pc = local_pc(), pawn = state.my_pawn() or S.viewed, accepted = true }
    if not valid(script) or not valid(own.pawn) then
        return false
    end
    if event.needs == "flashlight" then
        own.flashlight = state.flashlight_of(own.pawn)
        if not own.flashlight then
            return false
        end
    end
    log("event %s did not happen here, running it", name_of(index))
    door_gates.release(index)
    state.running_for = who or 0
    try("event " .. event[1], function()
        if event.pressed then
            state.call(script, event[1], own.pc, nil)
        else
            state.call(script, event[1], arguments_for(event[1], own))
        end
    end)
    state.running_for = nil
    on_event(index, who)
    return true
end

-- Called when everyone is inside, or when it took too long. Anyone still missing is teleported.
function door_gates.on_ready(index, who, missing)
    waiting[#waiting + 1] = { index = index, who = who, at = clock(), since = clock() }
    for _, c in ipairs(controllers()) do
        if missing[c.id] and c.is_local then
            state.later(regroup.SHUT_AFTER, function()
                regroup.gather(who, name_of(index), 0)
            end)
        elseif missing[c.id] then
            messages.to_client(c.pc, "fetch|" .. who)
        end
    end
end

local function on_remote_event(rest)
    state.refresh()
    local where, index, who = rest:match("^([^|]*)|(%d+)|(%d*)$")
    index, who = tonumber(index), tonumber(who)
    if where ~= state.map or not state.chapter or not state.chapter.events or not state.chapter.events[index] then
        return
    end
    if S.net == CLIENT then
        shared[index] = true
    end
    if not happened[index] then
        -- a held event can't happen by itself, so don't wait for it
        local grace = door_gates.holds(index) and 0 or GRACE
        waiting[#waiting + 1] = { index = index, who = who, at = clock() + grace, since = clock() }
    end
end
messages.from_host.event = on_remote_event
messages.from_client.event = on_remote_event

-- Runs after the game has called an event's function.
local function watch_event(index, first, second)
    local event = state.chapter.events[index]
    local a = first and first:get()
    local who = state.player_id(a)
    if event[1]:find("BeginOverlapSignature$") then
        who = state.player_id(second and second:get())
        if not who then
            return -- not a player
        end
    end
    if door_gates.holds(index) then
        door_gates.passed(index, who, who == state.my_id())
        return
    end
    if event.needs == true and a ~= true or event.needs == "flashlight" and not full_name(a):find("Flashlight") then
        return
    end
    if state.running_for then
        who = state.running_for
    elseif not who then
        who = clock() - state.last_press.at < 3 and state.last_press.who or state.my_id()
    end
    on_event(index, who)
end

-- Hiding the landscape indoors ------------------------------------------------

local function show_outside(visible)
    local indoors = state.chapter.indoors
    for _, name in ipairs(indoors.hidden) do
        local actor = game.find_placed(name)
        if actor then
            actor:SetActorHiddenInGame(not visible)
        else
            log("%s not found in this chapter", name)
        end
    end
    local sky = game.find_tagged(indoors.tag)
    if sky then
        sky:SetActorHiddenInGame(not visible)
    end
end

local function watch_indoors(_, second)
    local who = state.running_for or state.player_id(second and second:get())
    if not who then
        return
    end
    walked_in = walked_in or who == state.my_id()
    state.later(0.05, function()
        show_outside(not walked_in)
    end)
end

-- Players who join later ------------------------------------------------------

-- Host: sends everything that has happened so far.
function story.catch_up(c)
    randomness.send(c)
    local count = state.replay(c.pc)
    local nearest, mate = math.huge, nil
    for _, p in ipairs(players()) do
        if p.pawn and c.pawn and p.id ~= c.id and not S.dead[p.id] then
            local distance = distance_squared(location(p.pawn), location(c.pawn))
            if distance < nearest then
                nearest, mate = distance, p.id
            end
        end
    end
    if mate and nearest > (state.half_height(c.pawn) * regroup.FAR) ^ 2 then
        messages.to_client(c.pc, "gather|" .. mate)
    end
    log("player %d caught up with %d thing(s)", c.id, count)
end

-- Setup and ticks -------------------------------------------------------------

local watched = {} -- function path -> already hooked (hooks survive level changes)
local watchers = {} -- function path -> { fn, ... }

local function watch(fn_name, what, fn)
    local suffix = fn_name:find("^BndEvt__") and "__DelegateSignature" or ""
    local path = string.format("/Game/Maps/Slender/%s.%s_C:%s%s", state.map, state.map, fn_name, suffix)
    watchers[path] = watchers[path] or {}
    table.insert(watchers[path], fn)
    if not watched[path] then
        watched[path] = true
        hooks.after(path, what, function(_, first, second)
            if S.net ~= SOLO then
                for _, watcher in ipairs(watchers[path] or {}) do
                    try(what, watcher, first, second)
                end
            end
        end)
    end
end

function state.on_enter(name)
    watchers = {}
    door_gates.enter(name, state.chapter and state.chapter.events)
    if not state.chapter then
        return
    end
    for index, event in ipairs(state.chapter.events or {}) do
        watch(event[1], name_of(index), function(first, second)
            watch_event(index, first, second)
        end)
    end
    for _, trigger in ipairs(state.chapter.indoors and state.chapter.indoors.triggers or {}) do
        watch(trigger, "indoors", watch_indoors)
    end
    for _, trigger in ipairs(state.chapter.own_light or {}) do
        -- the house lights react to whoever crosses the doorstep, so set them for our own player again
        watch(trigger, "light", function(_, second)
            local actor = second and second:get()
            if state.player_id(actor) and address(actor) ~= address(state.my_pawn()) then
                state.later(0.1, function()
                    if state.my_pawn() then
                        state.level_script():ToggleLights(state.my_pawn())
                    end
                end)
            end
        end)
    end
end

-- Host: level scripts teleport or lock the player locally on every machine, so trust each client's position.
local function trust_players()
    for _, p in ipairs(players()) do
        local movement = p.pawn and not p.pawn:IsLocallyControlled() and p.pawn.CharacterMovement
        if valid(movement) and not movement.bServerAcceptClientAuthoritativePosition then
            movement.bServerAcceptClientAuthoritativePosition = true
            movement.bIgnoreClientMovementErrorChecksAndCorrection = true
        end
    end
end

-- Twice a second.
function story.slow_tick(now)
    state.refresh()
    zones.tick(now)
    try("doors that wait", door_gates.tick)
    try("windows", windows.tick, state.broadcast)
    if state.chapter and state.chapter.charlie_after then
        try("Charlie", randomness.place_charlie, function(index)
            return happened[index]
        end)
    end
    if S.net == HOST then
        try("trust", trust_players)
        if state.chapter then
            try("pickups", inventory.share_pickups)
            try("supplies and score", inventory.keep_belongings, now)
        end
    end
end

-- Every frame.
function story.tick(now)
    state.run_tasks(now)
    -- in order, one per frame
    for i, event in ipairs(waiting) do
        if now >= event.at then
            if happened[event.index] or now - event.since > GIVE_UP or run(event.index, event.who) then
                table.remove(waiting, i)
                return
            end
            event.at = now + 0.5
        end
    end
end

core.on_new_world(function()
    happened, shared, waiting, watchers, walked_in = {}, {}, {}, {}, false
end)

return story
