-- Limits how far teammates can be heard. Most sounds in the game have no attenuation, because the only player is always
-- right next to them. This module creates two attenuation settings and tells the native helper which pawns are
-- teammates; the helper applies them (see coop.c).

local core = require("core")
local game = require("engine.game")

local native, N, log, valid = core.native, core.N, core.log, core.valid

local sounds = {}

-- Distances in capsule half heights, since most chapters use characters almost three times normal size.
local BODIES = { name = "bodies", full = 2, fades_over = 24 } -- footsteps, clothes, breathing
local THINGS = { name = "things", full = 3, fades_over = 50 } -- buttons, switches, impacts
local THEIRS = 3 -- sounds this close to a teammate count as caused by them
local NATURAL, AT_THE_END = 4, -60.0 -- EAttenuationDistanceModel::NaturalSound; dB at the maximum distance

-- The attenuation objects need a reference or they are garbage collected, so each is stored in a sound asset that is
-- always loaded with the player. Both sounds are only played non-spatialized, so this doesn't affect them.
local KEEPERS = {
    bodies = "/Game/Audio/tinnitus_Cue.tinnitus_Cue",
    things = "/Game/Audio/Explosions/Explosion_PlayerHurt2_Cue.Explosion_PlayerHurt2_Cue",
}

local made = nil -- { bodies, things }, recreated for every level
local tries, levels = 0, 0

local function distance(kind, half_height)
    local keeper = core.load(KEEPERS[kind.name])
    local object = StaticConstructObject(
        core.find("/Script/Engine.SoundAttenuation"),
        keeper,
        FName(string.format("SlenderCoop_%s_%d", kind.name, levels))
    )
    local settings = object.Attenuation
    settings.bAttenuate, settings.bSpatialize = true, true
    settings.DistanceAlgorithm = NATURAL
    settings.dBAttenuationAtMax = AT_THE_END
    settings.AttenuationShapeExtents.X = kind.full * half_height
    settings.FalloffDistance = kind.fades_over * half_height
    keeper.AttenuationSettings = object
    log(
        "distance for the sound of %s: full up to %.0f, gone %.0f further on, way of fading %s",
        kind.name,
        settings.AttenuationShapeExtents.X,
        settings.FalloffDistance,
        tostring(settings.DistanceAlgorithm)
    )
    return object
end

-- Twice a second.
function sounds.tick()
    local others, mine = {}, nil
    for _, p in ipairs(game.players()) do
        if p.pawn and p.pawn:IsLocallyControlled() then
            mine = p.pawn
        elseif p.pawn then
            others[#others + 1] = p.pawn:GetAddress()
        end
    end
    native(N.MATES, others[1] or 0, others[2] or 0, others[3] or 0)
    if not made and mine and #others > 0 and tries < 3 then
        tries = tries + 1
        local half_height = mine.CapsuleComponent:GetScaledCapsuleHalfHeight()
        local bodies, things = distance(BODIES, half_height), distance(THINGS, half_height)
        made = { bodies = bodies, things = things }
        native(N.SOUNDS, bodies:GetAddress(), things:GetAddress(), math.floor(half_height * THEIRS))
    elseif made and not (valid(made.bodies) and valid(made.things)) then
        log("the distances for sounds are gone, making them again")
        native(N.SOUNDS, 0, 0, 0)
        made = nil
    end
end

-- Summary for the log.
function sounds.summary()
    local bodies, things, held_back = native(N.CO_OP_COUNTS)
    return string.format(
        "%d of teammates' bodies and %d next to them got a distance; %d double message(s) held back",
        bodies,
        things,
        held_back
    )
end

core.on_new_world(function()
    native(N.SOUNDS, 0, 0, 0)
    native(N.MATES, 0, 0, 0)
    made, tries, levels = nil, 0, levels + 1
end)

return sounds
