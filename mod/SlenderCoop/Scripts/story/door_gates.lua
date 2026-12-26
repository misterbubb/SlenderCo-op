-- Doors that slam shut behind the player wait until everyone is inside.
--
-- Each of these doors has a trigger behind a "do once" node in the level script. On every machine that node is set to
-- "already done", so walking through the trigger does nothing, but the mod still notices it. Once the last player is
-- inside, the host releases it and the scene plays for everyone as designed. chapters.lua (`waits`) lists where to find
-- the node for each door.

local core = require("core")
local game = require("engine.game")
local messages = require("engine.messages")
local screen = require("ui.screen")

local native, N, log, S, HOST, CLIENT = core.native, core.N, core.log, core.S, core.HOST, core.CLIENT
local clock, valid, address = core.clock, core.valid, core.address
local players, location = game.players, game.location

local door_gates = {
    -- set by story/story.lua: triggers event `index` on behalf of player `who`;
    -- `missing` = ids of players who are not inside yet
    on_ready = function() end,
}

local MAX_WAIT = 120 -- seconds; nobody can block the others for longer than this
local REMIND_EVERY, FIRST_REMINDER = 20, 4

local map, events = nil, {}
local gates = {} -- event index -> { held, frame, init, closed } or { held, offset, trigger }
local inside = {} -- host: event index -> { since, said, last, no_sides, [player id] = inside or not }
local initialized = false

-- The "do once" node ----------------------------------------------------------

local function set_flag(script, gate, flag, value)
    return native(N.FRAME_FLAG, address(script), gate.frame, flag, value)
end

local INIT, CLOSED = "Temp_bool_Has_Been_Initd_Variable", "Temp_bool_IsClosed_Variable"

local function trigger_name(waits)
    return string.format("%s_ExecuteUbergraph_%s_RefProperty", waits.trigger, map)
end

-- Finds the "do once" nodes of all waiting events. If one isn't found, its door behaves as in the original game.
local function find_gates(script)
    local in_class, in_graph = { "UberGraphFrame" }, {}
    for _, event in ipairs(events) do
        local waits = event.waits
        if waits and waits.trigger then
            in_class[#in_class + 1] = trigger_name(waits)
        elseif waits then
            in_graph[#in_graph + 1] = INIT .. waits.init
            in_graph[#in_graph + 1] = CLOSED .. waits.closed
        end
    end
    local graph = core.find(string.format("/Game/Maps/Slender/%s.%s_C:ExecuteUbergraph_%s", map, map, map), true)
    local class_offsets = core.property_offsets(script:GetClass(), in_class)
    local graph_offsets = #in_graph > 0 and valid(graph) and core.property_offsets(graph, in_graph) or {}
    local found = {}
    for index, event in ipairs(events) do
        local waits = event.waits
        if waits and waits.trigger then
            -- this script checks whether the trigger still exists instead
            local trigger, offset = core.prop(script, trigger_name(waits)), class_offsets[trigger_name(waits)]
            found[index] = valid(trigger) and offset and { trigger = address(trigger), offset = offset } or nil
        elseif waits then
            local frame, init, closed =
                class_offsets.UberGraphFrame, graph_offsets[INIT .. waits.init], graph_offsets[CLOSED .. waits.closed]
            found[index] = frame and init and closed and { frame = frame, init = init, closed = closed } or nil
        end
    end
    return found
end

local function hold(script, gate)
    if gate.trigger then
        gate.held = native(N.SWAP_POINTER, address(script), gate.offset, gate.trigger, 0) == 1
    else
        -- if it is already 1, the event has already happened
        gate.held = set_flag(script, gate, gate.closed, 1) == 0 and set_flag(script, gate, gate.init, 1) >= 0
    end
end

-- Is this event currently being held back?
function door_gates.holds(index)
    return gates[index] ~= nil and gates[index].held
end

-- Did this event wait for everyone?
function door_gates.has_waited(index)
    return gates[index] ~= nil and gates[index].waited == true
end

function door_gates.release(index)
    local gate, script = gates[index], game.level_script()
    if not gate or not gate.held or not script then
        return
    end
    gate.held, gate.waited = false, true
    if gate.trigger then
        native(N.SWAP_POINTER, address(script), gate.offset, 0, gate.trigger)
    else
        set_flag(script, gate, gate.closed, 0)
    end
end

-- Who is inside ---------------------------------------------------------------

local function say(c, text)
    if c.is_local then
        screen.status("%s", text)
    else
        messages.to_client(c.pc, "say|" .. text)
    end
end

messages.from_host.say = function(text)
    screen.status("%s", text)
end

-- Returns whether the player is inside, or nil if they aren't close to the door. A player who is far ahead may be
-- behind the door's plane again without having gone back.
local DOOR_RANGE = 5 -- capsule half heights

local function side_of(waits, pawn)
    local door = waits.door and game.find_placed(waits.door)
    if not door then
        return nil
    end
    local d, p = location(door), location(pawn)
    local near = DOOR_RANGE * pawn.CapsuleComponent:GetScaledCapsuleHalfHeight()
    if game.distance_squared(d, p) > near * near then
        return nil
    end
    local yaw = math.rad(door:K2_GetActorRotation().Yaw)
    return ((p.Y - d.Y) * math.cos(yaw) - (p.X - d.X) * math.sin(yaw)) * waits.inner > 0
end

-- Host: triggers the event if everyone is inside or the time is up.
local function check(index)
    local group, missing = inside[index], {}
    for _, p in ipairs(players()) do
        if p.pawn and not S.dead[p.id] then
            -- players can walk back out
            if group[p.id] ~= nil and not group.no_sides then
                local side = side_of(events[index].waits, p.pawn)
                if side ~= nil then
                    group[p.id] = side
                end
            end
            missing[p.id] = not group[p.id] or nil
        end
    end
    local now = clock()
    if not next(missing) or now - group.since > MAX_WAIT then
        inside[index] = nil
        log("event %d: %s", index, next(missing) and "waited long enough" or "everyone is in")
        door_gates.on_ready(index, group.last, missing)
        return
    end
    if now - group.said > REMIND_EVERY then
        group.said = now
        for _, c in ipairs(game.controllers()) do
            if not S.dead[c.id] then
                say(c, missing[c.id] and "Your teammate is waiting for you" or "Waiting for everyone to come in")
            end
        end
    end
end

local function player_entered(index, id)
    for _, p in ipairs(players()) do
        if p.id == id and p.pawn then
            local group = inside[index] or { since = clock(), said = clock() - REMIND_EVERY + FIRST_REMINDER }
            inside[index] = group
            if not group[id] then
                log("event %d: player %d is in", index, id)
            end
            if side_of(events[index].waits, p.pawn) == false then
                log("event %d: the trigger reaches to the other side of the door, sides do not count", index)
                group.no_sides = true
            end
            group[id], group.last = true, id
            check(index)
            return
        end
    end
end

-- Called when a player walks through the trigger of a held event.
function door_gates.passed(index, id, mine)
    if S.net == HOST then
        player_entered(index, id)
    elseif S.net == CLIENT and mine then
        -- report it, the host sees this player with a delay and may have missed it
        messages.to_host(string.format("passed|%s|%d", map, index))
    end
end

messages.from_client.passed = function(rest, player_state)
    local where, index = rest:match("^([^|]+)|(%d+)$")
    index = tonumber(index)
    local c = game.controller_of(player_state)
    if c and where == map and door_gates.holds(index) then
        player_entered(index, c.id)
    end
end

-- Tick ------------------------------------------------------------------------

function door_gates.enter(name, list)
    map, events, gates, inside, initialized = name, list or {}, {}, {}, false
end

-- Twice a second.
function door_gates.tick()
    local script = map and game.level_script()
    if script and not initialized then
        initialized = true
        local held, all = 0, 0
        for _, event in ipairs(events) do
            all = all + (event.waits and 1 or 0)
        end
        if all > 0 then
            gates = find_gates(script)
            for _, gate in pairs(gates) do
                hold(script, gate)
                held = held + (gate.held and 1 or 0)
            end
            log("%d of %d door(s) of this chapter wait for everyone", held, all)
        end
    end
    if S.net == HOST then
        for index in pairs(inside) do
            check(index)
        end
    end
end

core.on_new_world(function()
    door_gates.enter(nil, nil)
end)

return door_gates
