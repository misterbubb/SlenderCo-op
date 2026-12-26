-- Random choices of the level scripts. Every machine would roll its own, so the host's result is used everywhere.

local core = require("core")
local game = require("engine.game")
local hooks = require("engine.hooks")
local messages = require("engine.messages")
local state = require("story.state")

local log, try, S, HOST, CLIENT = core.log, core.try, core.S, core.HOST, core.CLIENT
local valid, prop, short_name, full_name = core.valid, core.prop, core.short_name, core.full_name
local world, location = game.world, game.location
local to_all_clients, to_host = messages.to_all_clients, messages.to_host

local randomness = {}

-- The Eight Pages: exits of the starting area are blocked depending on where the players start.
local GATES = "/Game/Blueprints/Slender/Gameplay/BP_GateRemover_Level02.BP_GateRemover_Level02_C"
for _, fn in ipairs({ "DoRemoval", "Restore" }) do
    hooks.after(GATES .. ":" .. fn, "gates " .. fn, function(context)
        if S.net == HOST then
            state.broadcast("gates|" .. short_name(context:get()) .. "|" .. fn)
        end
    end)
end

messages.from_host.gates = function(rest)
    local name, fn = rest:match("^([^|]+)|(%a+)$")
    for _, gate in ipairs(FindAllOf("BP_GateRemover_Level02_C") or {}) do
        if short_name(gate) == name and (fn == "DoRemoval" or fn == "Restore") then
            gate[fn](gate)
        end
    end
end

-- The game only remembers the start of the last player, so restore all gates.
local MODE = "/Game/Blueprints/Gameplay/GameModes/Slender/BP_ProjectXGameMode_Slender_Level02_TheEightPages"
hooks.after(
    MODE .. ".BP_ProjectXGameMode_Slender_Level02_TheEightPages_C:RestoreGateways",
    "all gates again",
    function()
        if S.net == HOST then
            for _, gate in ipairs(FindAllOf("BP_GateRemover_Level02_C") or {}) do
                if gate.bToggled then
                    gate:Restore()
                end
            end
        end
    end
)

-- The Arrival: the random path through the burning forest.
local NO_COLLISION, QUERY_ONLY, BLOCKS = 0, 1, 3

local function maze_points()
    return FindAllOf("BP_ForestFireMazePoint_C") or {}
end

local function is_open(point)
    return point.Trigger:GetCollisionEnabled() == NO_COLLISION
end

messages.from_host.maze = function(rest)
    local wanted, changed = {}, 0
    for name in rest:gmatch("[^,]+") do
        wanted[name] = true
    end
    for _, point in ipairs(maze_points()) do
        local open = wanted[short_name(point)] == true
        if open ~= is_open(point) then
            changed = changed + 1
            if open then
                point:Disable()
            else
                point.Trigger:SetCollisionEnabled(QUERY_ONLY)
                point.Collision:SetCollisionEnabled(BLOCKS)
                point.BP_Fire_Damage.ChildActor:SetActorEnableCollision(true)
            end
        end
    end
    log("maze: %d place(s) changed to the host's", changed)
end

-- Trees that fall when someone runs past. Each one falls once, for everyone.
local POINT = "/Game/Blueprints/BP_ForestFireMazePoint.BP_ForestFireMazePoint_C"
local TREE =
    "BndEvt__BP_ForestFireMazePoint_Trigger_K2Node_ComponentBoundEvent_0_ComponentBeginOverlapSignature__DelegateSignature"
local GRACE = 0.3 -- seconds to wait in case this machine sees the runner itself
local fallen = {} -- name of the maze point -> true
local replaying = false

local function on_trees_fall(context, _, other)
    local who = state.player_id(other and other:get())
    local name = short_name(context:get())
    if not who or fallen[name] then
        return
    end
    fallen[name] = true
    log("trees fall at %s, player %d", name, who)
    if replaying then
        return
    end
    if S.net == HOST then
        state.broadcast("tree|" .. name)
    elseif S.net == CLIENT then
        to_host("tree|" .. name)
    end
end
hooks.after(POINT .. ":" .. TREE, "falling trees", on_trees_fall)

local function drop_trees(name)
    if fallen[name] then
        return
    end
    for _, point in ipairs(maze_points()) do
        if short_name(point) == name then
            local runner = state.my_pawn() or S.viewed
            if not valid(runner) then
                return
            end
            replaying = true
            try("falling trees", function()
                point[TREE](point, point.Trigger, runner, runner.CapsuleComponent, 0, false, {})
            end)
            replaying = false
            fallen[name] = true
        end
    end
end

messages.from_host.tree = function(name)
    state.later(GRACE, function()
        drop_trees(name)
    end)
end

messages.from_client.tree = function(name)
    if not name:find("^[%w_]+$") then
        return
    end
    state.later(GRACE, function()
        if not fallen[name] then
            drop_trees(name)
            state.broadcast("tree|" .. name)
        end
    end)
end

-- Escape: the house plays a random noise whenever something is closed.
local HOUSE = "/Game/Blueprints/Slender/Gameplay/BP_DoorWindowRandomizer_Level06_Escape"
hooks.after(HOUSE .. ".BP_DoorWindowRandomizer_Level06_Escape_C:WindowClosed", "noises", function(context)
    if S.net ~= HOST then
        return
    end
    local house = context:get()
    local sound = house.RandomSound
    if not valid(sound) then
        return
    end
    if sound == house.RadioSound then
        to_all_clients("noise|radio")
        return
    end
    local source = sound == house.JarringPiano and house.PianoReference or house.RandomLocation
    if valid(source) then
        local at = location(source)
        local path = full_name(sound):match("^%S+%s+(.+)$")
        to_all_clients(string.format("noise|%s|%.0f|%.0f|%.0f", path, at.X, at.Y, at.Z))
    end
end)

messages.from_host.noise = function(rest)
    if rest == "radio" then
        local radio = FindFirstOf("BP_Interact_RadioMusic_C")
        if valid(radio) then
            radio:OnItemInteracted(state.my_pawn())
        end
        return
    end
    local path, x, y, z = rest:match("^(/Game/[^|]+)|([-%d]+)|([-%d]+)|([-%d]+)$")
    if path then
        local at, turn = { X = tonumber(x), Y = tonumber(y), Z = tonumber(z) }, { Pitch = 0, Yaw = 0, Roll = 0 }
        local statics = core.find("/Script/Engine.Default__GameplayStatics")
        statics:PlaySoundAtLocation(world(), core.load(path), at, turn, 1.0, 1.0, 0.0, nil, nil, nil, nil)
    end
end

-- Prologue: which of the hidden keys is the real one.
messages.from_host.chosen = function(name)
    state.refresh()
    local function choose()
        local script = state.chapter and state.chapter.chosen_item and state.level_script()
        for _, item in ipairs(script and FindAllOf("Item") or {}) do
            if valid(item) and short_name(item) == name then
                script[state.chapter.chosen_item] = item
            end
        end
    end
    -- the level script makes its own choice a second after the start, so override it afterwards
    for _, seconds in ipairs({ 0, 1, 2, 4 }) do
        state.later(seconds, choose)
    end
end

-- Prologue: Charlie sits crying at one of six locations behind the gate.
local charlie = nil -- the host's location: { X, Y, Z, yaw }
local charlie_placed = false

function randomness.place_charlie(has_happened)
    local first, second = table.unpack(state.chapter.charlie_after)
    if charlie_placed or not has_happened(first) and not has_happened(second) then
        return
    end
    for _, him in ipairs(FindAllOf("BP_CharlieCrying_C") or {}) do
        if valid(him) then
            local at, yaw = location(him), him:K2_GetActorRotation().Yaw
            if S.net == HOST then
                charlie_placed = true
                state.broadcast(string.format("charlie|%.0f|%.0f|%.0f|%.0f", at.X, at.Y, at.Z, yaw))
            elseif charlie then
                charlie_placed = true
                him:K2_SetActorLocationAndRotation(
                    charlie,
                    { Pitch = 0.0, Yaw = charlie.yaw, Roll = 0.0 },
                    false,
                    {},
                    true
                )
                log("Charlie moved from (%.0f,%.0f) to the host's place (%.0f,%.0f)", at.X, at.Y, charlie.X, charlie.Y)
            end
            return
        end
    end
end

messages.from_host.charlie = function(rest)
    local x, y, z, yaw = rest:match("^([-%d]+)|([-%d]+)|([-%d]+)|([-%d]+)$")
    if x then
        charlie = { X = tonumber(x) + 0.0, Y = tonumber(y) + 0.0, Z = tonumber(z) + 0.0, yaw = tonumber(yaw) + 0.0 }
    end
end

-- Host: sends the choices of this chapter to a player who just joined.
function randomness.send(c)
    if state.chapter and state.chapter.chosen_item then
        local item = prop(state.level_script(), state.chapter.chosen_item)
        if valid(item) then
            messages.to_client(c.pc, "chosen|" .. short_name(item))
        end
    end
    if state.map == "Level05_TheArrival" then
        local open = {}
        for _, point in ipairs(maze_points()) do
            if is_open(point) then
                open[#open + 1] = short_name(point)
            end
        end
        messages.to_client(c.pc, "maze|" .. table.concat(open, ","))
    end
end

core.on_new_world(function()
    fallen, charlie, charlie_placed = {}, nil, false
end)

return randomness
