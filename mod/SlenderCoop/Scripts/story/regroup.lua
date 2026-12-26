-- Brings players back together: teleports the local player to a teammate when a scene starts, when a door has closed
-- between them, or on request from the pause menu.

local core = require("core")
local game = require("engine.game")
local messages = require("engine.messages")
local screen = require("ui.screen")
local state = require("story.state")

local log, S, valid, address = core.log, core.S, core.valid, core.address
local local_pc, location, distance_squared = game.local_pc, game.location, game.distance_squared

local regroup = {}

-- Teleports the local player to a teammate.
local function move_to(mate, why)
    local pawn = state.my_pawn()
    if S.local_dead or not pawn or not valid(mate) or address(mate) == address(pawn) then
        return
    end
    if pawn:IsCaught() then
        log("this player is caught and stays here: %s", why)
        return
    end
    local to = location(mate)
    pawn:K2_SetActorLocation({ X = to.X, Y = to.Y, Z = to.Z + 2 }, false, {}, true)
    -- then step back a little, unless there is a wall
    local yaw, step = math.rad(mate:K2_GetActorRotation().Yaw), state.half_height(pawn)
    local back = { X = to.X - math.cos(yaw) * step, Y = to.Y - math.sin(yaw) * step, Z = to.Z + 2 }
    pawn:K2_SetActorLocation(back, true, {}, false)
    log("this player was brought to a teammate: %s", why)
end

-- In capsule half heights.
regroup.NEAR, regroup.FAR = 6, 24

local function in_reach(a, b, reach)
    return distance_squared(a, b) <= (state.half_height(state.my_pawn()) * reach) ^ 2
end

local function living_mate(who)
    local mate = state.player(who)
    return mate and mate.pawn and not S.dead[who] and address(mate.pawn) ~= address(state.my_pawn()) and mate.pawn
        or nil
end

local function can_see(mate)
    return local_pc():LineOfSightTo(mate, { X = 0.0, Y = 0.0, Z = 0.0 }, false)
end

function regroup.gather(who, why, reach)
    local pawn, mate = state.my_pawn(), living_mate(who)
    if pawn and mate and not in_reach(location(pawn), location(mate), reach) then
        move_to(mate, why)
        screen.status("Your teammate went ahead")
    end
end

-- A door has closed behind a teammate. Distance doesn't help here, so teleport anyone who can't see that teammate.
regroup.SHUT_AFTER = 1.6 -- seconds until even the slowest door is closed

function regroup.follow(who, why)
    state.later(regroup.SHUT_AFTER, function()
        local mate = state.my_pawn() and living_mate(who)
        if mate and not can_see(mate) then
            move_to(mate, why .. ", the way is shut")
            screen.status("Your teammate went ahead")
        end
    end)
end

-- A teammate has closed a door permanently. Only players right behind it are locked out, everyone else can stay where
-- they are.
local BEHIND_THE_DOOR = 10 -- capsule half heights

function regroup.closed_between(door, who)
    local pawn, mate = state.my_pawn(), living_mate(who)
    if not pawn or not mate then
        return
    end
    local at, me, them = location(door), location(pawn), location(mate)
    local same_side = (me.X - at.X) * (them.X - at.X) + (me.Y - at.Y) * (them.Y - at.Y) > 0
    if not same_side and in_reach(me, at, BEHIND_THE_DOOR) then
        regroup.follow(who, "door closed for good")
    end
end

-- Teleport requested from the pause menu. Returns the reason if it isn't possible, or nil.
function regroup.go_to(id)
    local mate = living_mate(id)
    if S.local_dead or not state.my_pawn() or not mate then
        return "Not while one of you is dead"
    elseif screen.film or S.scene or not state.my_pawn().bCanMove then
        return "Not during a scene"
    end
    move_to(mate, "asked for it")
    return nil
end

messages.from_host.gather = function(rest)
    local who = tonumber(rest)
    state.later(2, function()
        regroup.gather(who, "joined late", regroup.FAR)
    end)
end

messages.from_host.fetch = function(rest)
    local who = tonumber(rest)
    state.later(regroup.SHUT_AFTER, function()
        regroup.gather(who, "the way is shut", 0)
    end)
end

return regroup
