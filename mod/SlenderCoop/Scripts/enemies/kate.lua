-- Kate (the chaser). The game only counts injuries for the host's own player and lets every machine decide on its own
-- when she attacks. Teammates could never die, and a deadly attack on one player removed another player's pawn. Here
-- the host decides when she attacks, whom, and whether it is deadly.

local core = require("core")
local game = require("engine.game")
local hooks = require("engine.hooks")
local messages = require("engine.messages")
local victims = require("enemies.victims")

local log, try, S, SOLO, HOST, CLIENT = core.log, core.try, core.S, core.SOLO, core.HOST, core.CLIENT
local clock, valid, address, prop, game_library = core.clock, core.valid, core.address, core.prop, core.game_library
local local_pc, pawn_of, location, distance_squared = game.local_pc, game.pawn_of, game.location, game.distance_squared

local kate = {
    on_kill = function() end, -- set by players/deaths.lua
}

local CLASS = "BP_Chaser_C"
local MAPS = { Level03_IntoTheAbyss = true, Level05_TheArrival = true, Level10 = true } -- chapters she appears in
-- Timing of the original attack, in seconds.
local KILL_AFTER, ESCAPE_AFTER, ATTACK_ENDS = 3.3, 5.3, 5
local NO_COLLISION = 0

local tasks = {} -- { at, fn }

local function later(seconds, fn)
    tasks[#tasks + 1] = { at = clock() + seconds, fn = fn }
end

local function find_all()
    local list = {}
    for _, chaser in ipairs(FindAllOf(CLASS) or {}) do
        if valid(chaser) then
            list[#list + 1] = chaser
        end
    end
    return list
end

local function controller_of_pawn(pawn)
    for _, c in ipairs(game.controllers()) do
        if address(c.pawn) == address(pawn) then
            return c
        end
    end
end

local function escape(c, pawn)
    if not valid(pawn) or S.dead[c.id] then
        return
    end
    pawn:ToggleLimping(true)
    log("player %d gets away, limping", c.id)
end

-- Host: she has just attacked someone. The game handles the host's own player, everyone else is handled here.
local function on_catch(context, caught)
    if S.net ~= HOST then
        return
    end
    local chaser, pawn = context:get(), caught:get()
    local c = valid(pawn) and controller_of_pawn(pawn)
    if not c then
        return
    end
    victims.set(chaser, pawn, ATTACK_ENDS)
    local times, enough = pawn:GetTimesHurt(), game_library():IsHardcoreMode() and 1 or 2
    local deadly = times >= enough
    log("Kate jumps at player %d, who was hurt %d time(s) before: %s", c.id, times, deadly and "deadly" or "not deadly")
    if c.is_local then
        return
    end
    messages.to_client(c.pc, "kate")
    if deadly then
        later(KILL_AFTER, function()
            kate.on_kill(c)
        end)
    else
        later(ESCAPE_AFTER, function()
            escape(c, pawn)
        end)
    end
end
hooks.after("/Game/Blueprints/AI/Classes/Chaser/BP_Chaser.BP_Chaser_C:CatchPlayer", "Kate's jump", function(...)
    try("Kate's jump", on_catch, ...)
end)

-- We are the one being attacked.
messages.from_host.kate = function()
    local me = pawn_of(local_pc())
    local nearest, best = nil, math.huge
    for _, chaser in ipairs(me and find_all() or {}) do
        local d = distance_squared(location(chaser), location(me))
        if d < best then
            nearest, best = chaser, d
        end
    end
    if nearest then
        nearest:CatchPlayer(me)
    end
end

-- Host: our own player was just killed. The game would now destroy "player 0" (by now a teammate) and Kate herself, so
-- cancel that.
function kate.after_kill()
    for _, chaser in ipairs(find_all()) do
        if chaser.bCaughtPlayer then
            game_library():CancelDelays(chaser)
            log("Kate has killed, she stays for the others")
            later(1.5, function()
                if not valid(chaser) then
                    return
                end
                victims.clear(chaser)
                chaser.PointLight1:SetVisibility(false, false)
                chaser.bCatchPlayerCooldown = game.world().GameState:GetServerWorldTimeSeconds()
                chaser.bCaughtPlayer = false
                game_library():ToggleCanPause(game.world(), true)
                chaser:GetController():RunAway()
            end)
        end
    end
end

-- A limping teammate would also make our own camera limp.
local removed_modifiers = {} -- address of a camera modifier -> true

local function fix_limping_camera()
    local camera, own = game.camera(), address(pawn_of(local_pc()))
    for _, p in ipairs(camera and game.players() or {}) do
        local effect = p.pawn and address(p.pawn) ~= own and p.pawn ~= S.viewed and prop(p.pawn, "LimpLoopModifier")
        if valid(effect) and not removed_modifiers[address(effect)] then
            removed_modifiers[address(effect)] = true
            camera:RemoveCameraModifier(effect)
            local shake = prop(p.pawn, "LimpLoopCameraShake")
            if valid(shake) then
                camera:StopCameraShake(shake, true)
            end
            log("player %d limps, but not this camera", p.id)
        end
    end
end

-- Twice a second.
function kate.slow_tick()
    try("limping camera", fix_limping_camera)
    if S.net ~= CLIENT or not MAPS[game.map_name()] then
        return
    end
    -- the host decides when she attacks
    for _, chaser in ipairs(find_all()) do
        local reach = prop(chaser, "PounceSphere")
        if valid(reach) and reach:GetCollisionEnabled() ~= NO_COLLISION then
            reach:SetCollisionEnabled(NO_COLLISION)
        end
    end
end

-- Every frame.
function kate.tick(now)
    for i = #tasks, 1, -1 do
        if now >= tasks[i].at then
            try("Kate", table.remove(tasks, i).fn)
        end
    end
end

core.on_new_world(function()
    tasks, removed_modifiers = {}, {}
end)

return kate
