-- Tracks which player an enemy is currently attacking. Until the attack is over, "player 0" is redirected to that
-- player, see enemies/targeting.lua.

local core = require("core")

local clock, valid, address = core.clock, core.valid, core.address

local victims = {}

local attacks = {} -- address of an enemy -> { pawn, till }

function victims.set(enemy, pawn, seconds)
    attacks[address(enemy)] = { pawn = pawn, till = clock() + seconds }
end

function victims.clear(enemy)
    attacks[address(enemy)] = nil
end

-- The pawn being attacked, or nil.
function victims.get(enemy)
    local h = attacks[address(enemy)]
    return h and clock() < h.till and valid(h.pawn) and h.pawn or nil
end

core.on_new_world(function()
    attacks = {}
end)

return victims
