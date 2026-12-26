-- Makes everyone spawn where the host does. Some chapters pick a random PlayerStart for each player, and in The Eight
-- Pages each one has its own gate, so a player at a different start could be locked in.

local core = require("core")
local game = require("engine.game")

local log, S = core.log, core.S
local valid, short_name = core.valid, core.short_name
local location, distance_squared = game.location, game.distance_squared

local spawns = {}

local done = false

-- Tagged PlayerStarts belong to checkpoints, the game selects those itself.
local function has_name(start)
    return start.PlayerStartTag:ToString() ~= "None"
end

-- Host: removes all other untagged PlayerStarts before anyone else joins.
function spawns.tick()
    local me = not done and game.pawn_of(game.local_pc())
    if not me then
        return
    end
    done = true
    local list, own, nearest = {}, nil, math.huge
    for _, start in ipairs(FindAllOf("PlayerStart") or {}) do
        if valid(start) then
            local d = distance_squared(location(start), location(me))
            list[#list + 1] = start
            if d < nearest then
                own, nearest = start, d
            end
        end
    end
    local removed = 0
    for _, start in ipairs(list) do
        if start ~= own and not has_name(start) then
            start:K2_DestroyActor()
            removed = removed + 1
        end
    end
    log(
        "everyone starts at %s, %.0f away from the host, %d other place(s) taken away",
        short_name(own),
        math.sqrt(nearest),
        removed
    )
end

core.on_new_world(function()
    done = false
end)

return spawns
