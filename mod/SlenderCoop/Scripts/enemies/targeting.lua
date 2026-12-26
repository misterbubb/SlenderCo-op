-- Enemy targeting. The game's Blueprints only know "player 0"; the native helper redirects that to whoever an enemy is
-- chasing. Slender Man also switches targets from time to time.

local core = require("core")
local game = require("engine.game")
local pages = require("enemies.pages")
local victims = require("enemies.victims")

local native, N, log, try, cfg, S, HOST = core.native, core.N, core.log, core.try, core.cfg, core.S, core.HOST
local clock, valid, address, short_name, prop = core.clock, core.valid, core.address, core.short_name, core.prop
local pawn_of, living_pawns, location, distance_squared =
    game.pawn_of, game.living_pawns, game.location, game.distance_squared

local targeting = {}

local controllers = {} -- all AI controllers in the level
local next_choice = {} -- controller address -> next time to reconsider the target
local last_choice = {} -- controller address -> last logged target
local next_try = {} -- controller address -> next attempt after losing the target

NotifyOnNewObject("/Script/ProjectX.ProjectXAIController", function(controller)
    controllers[#controllers + 1] = controller
end)

local function is_slender(enemy)
    return enemy:GetClass():GetFullName():find("SlenderMan", 1, true) ~= nil
end

-- Choosing targets ------------------------------------------------------------

-- Prefers isolated players, then close ones, with some randomness.
local function pick_target(enemy, list)
    local best, best_score, e = nil, -math.huge, location(enemy)
    for _, p in ipairs(list) do
        local pl, near = location(p), math.huge
        for _, q in ipairs(list) do
            if q ~= p then
                near = math.min(near, distance_squared(pl, location(q)))
            end
        end
        local alone = near == math.huge and 0 or math.min(math.sqrt(near) / 5000, 3)
        local score = alone * cfg.slender_isolation_weight
            - math.sqrt(distance_squared(pl, e)) / 10000
            + math.random() * 0.5
        if score > best_score then
            best, best_score = p, score
        end
    end
    return best
end

local function nearest(enemy, list)
    local best, best_distance
    for _, p in ipairs(list) do
        local d = distance_squared(location(p), location(enemy))
        if not best or d < best_distance then
            best, best_distance = p, d
        end
    end
    return best
end

local function update_enemy(controller, list, by_address)
    local enemy = pawn_of(controller)
    if not enemy then
        return
    end
    game.replicate_fast(enemy)
    local key, slender = controller:GetAddress(), is_slender(enemy)
    local target = by_address[address(controller:GetTarget())]
    -- time to reconsider, or the current target is dead
    local due = clock() > (next_choice[key] or 0) and #list > 1
    local lost = not target and clock() > (next_try[key] or 0)
    local choice, harder
    if slender then
        choice, harder = pages.next_target(key, enemy, target, list)
        due = due and not harder
    end
    if slender and (due or lost or choice) then
        next_choice[key], next_try[key] = clock() + cfg.slender_retarget_seconds, clock() + 2
        choice = choice or pick_target(enemy, list)
        if choice ~= target then
            -- he can lose sight of a player every few seconds, so only log actual changes
            if last_choice[key] ~= address(choice) then
                last_choice[key] = address(choice)
                log("Slender Man goes after %s", short_name(choice))
            end
            controller:SetTarget(choice, 2, false, 1.0)
            target = choice
        end
    end
    target = victims.get(enemy) or target or nearest(enemy, list)
    local pc = address(target:GetController())
    native(N.REDIRECT, key, target:GetAddress(), pc)
    -- Slender Man's pawn uses "player 0" for screen effects, so only redirect his controller
    if not slender then
        native(N.REDIRECT, enemy:GetAddress(), target:GetAddress(), pc)
    end
end

local redirected = {} -- pawns the native helper currently points to

-- Host, ten times a second.
function targeting.tick()
    if S.net ~= HOST then
        return
    end
    local list, by_address = living_pawns(), {}
    native(N.CLEAR_REDIRECTS)
    redirected = list
    if #list == 0 then
        return
    end
    for _, p in ipairs(list) do
        by_address[p:GetAddress()] = p
    end
    for i = #controllers, 1, -1 do
        if valid(controllers[i]) then
            try("enemy", update_enemy, controllers[i], list, by_address)
        else
            table.remove(controllers, i)
        end
    end
end

-- Every frame: drops all redirects if one of the players is gone.
function targeting.guard()
    for _, p in ipairs(redirected) do
        if not valid(p) then
            redirected = {}
            native(N.CLEAR_REDIRECTS)
            return
        end
    end
end

-- Catching more than one player -----------------------------------------------
-- Slender Man's catch is behind a Blueprint "do once" node, so he can only catch one player per level load. After a
-- death with survivors, reset it on every machine.

local GATE_FLAG = "Temp_bool_IsClosed_Variable"
local GATES = {
    {
        class = "BP_Teleporter_C",
        path = "/Game/Blueprints/AI/Classes/Teleporter/BP_Teleporter.BP_Teleporter_C",
        graph = "ExecuteUbergraph_BP_Teleporter",
    },
    {
        class = "BP_SlenderMan_TheArrival_C",
        path = "/Game/Blueprints/AI/Classes/Teleporter/BP_SlenderMan_TheArrival.BP_SlenderMan_TheArrival_C",
        graph = "ExecuteUbergraph_BP_SlenderMan_TheArrival",
    },
}
local gates_open_at = nil

local function open_gate(gate)
    for _, enemy in ipairs(FindAllOf(gate.class) or {}) do
        gate.frame = gate.frame
            or core.property_offsets(StaticFindObject(gate.path), { "UberGraphFrame" }).UberGraphFrame
        gate.flag = gate.flag
            or core.property_offsets(StaticFindObject(gate.path .. ":" .. gate.graph), { GATE_FLAG })[GATE_FLAG]
        if native(N.FRAME_FLAG, enemy:GetAddress(), gate.frame, gate.flag, 0) == 1 then
            log("%s can catch again", short_name(enemy))
        end
    end
end

local function open_gates()
    for _, gate in ipairs(GATES) do
        try("catch gate", open_gate, gate)
    end
end

-- Delayed until the current catch is over.
function targeting.reset_catch_gates()
    gates_open_at = clock() + 1
end

local close_since = {} -- pawn address -> since when this player has been in reach

-- He only catches players who *enter* his reach, and not while he is busy with someone else. A player who was already
-- standing next to him would be safe forever, so check for that after a death.
local function catch_bystanders(controller, list)
    local enemy = pawn_of(controller)
    local sphere = enemy and is_slender(enemy) and prop(enemy, "AttackSphere") or nil
    if not valid(sphere) or enemy.bHidden or sphere:GetCollisionEnabled() == 0 then
        return
    end
    local e, reach = location(enemy), sphere:GetScaledSphereRadius()
    for _, p in ipairs(list) do
        local l, key, pc = location(p), p:GetAddress(), p:GetController()
        local within = (l.X - e.X) ^ 2 + (l.Y - e.Y) ^ 2 < reach ^ 2 and math.abs(l.Z - e.Z) < reach + 160
        if within and valid(pc) and pc:LineOfSightTo(enemy, { X = 0.0, Y = 0.0, Z = 0.0 }, false) then
            close_since[key] = close_since[key] or clock()
            if clock() - close_since[key] > 0.4 then
                close_since[key] = nil
                log("%s stands within Slender Man's reach, catching", short_name(p))
                open_gates()
                enemy:CaughtPlayer(p)
                return
            end
        else
            close_since[key] = nil
        end
    end
end

-- Twice a second, on every machine.
function targeting.slow_tick(now)
    local list = living_pawns()
    if gates_open_at and now > gates_open_at then
        gates_open_at = nil
        if #list > 0 then
            open_gates()
        end
    end
    if S.net ~= HOST or #list == 0 then
        return
    end
    for _, controller in ipairs(controllers) do
        local enemy = valid(controller) and pawn_of(controller)
        if enemy and is_slender(enemy) then
            try("harder rules", pages.update_speed, controller, enemy, #list, now)
        end
    end
    if not next(S.dead) then
        return
    end
    for _, p in ipairs(list) do
        if p:IsCaught() then
            return
        end
    end
    for _, controller in ipairs(controllers) do
        if valid(controller) then
            try("bystanders", catch_bystanders, controller, list)
        end
    end
end

core.on_new_world(function()
    controllers, next_choice, next_try, last_choice, redirected, gates_open_at, close_since =
        {}, {}, {}, {}, {}, nil, {}
    native(N.CLEAR_REDIRECTS)
end)

return targeting
