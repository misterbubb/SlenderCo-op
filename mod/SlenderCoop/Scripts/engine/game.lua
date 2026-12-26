-- Access to the running game: world, players and positions.

local core = require("core")

local S, valid, prop = core.S, core.valid, core.prop

local game = {}

local engine
function game.engine()
    if not valid(engine) then
        engine = FindFirstOf("GameEngine")
    end
    return valid(engine) and engine or nil
end

function game.world()
    local e = game.engine()
    local viewport = e and e.GameViewport
    local w = valid(viewport) and viewport.World
    return valid(w) and w or nil
end
local world = game.world

function game.in_main_menu()
    local w = world()
    return w ~= nil and w:GetFullName():find("MainMenu", 1, true) ~= nil
end

function game.game_instance()
    local w = world()
    local gi = w and w.OwningGameInstance
    return valid(gi) and gi or nil
end

function game.local_pc()
    local gi = game.game_instance()
    if not gi then
        return nil
    end
    local lp = gi.LocalPlayers
    if not lp or #lp < 1 then
        return nil
    end
    local pc = lp[1].PlayerController
    return valid(pc) and pc or nil
end

function game.pawn_of(pc)
    local p = pc and prop(pc, "Pawn")
    return valid(p) and p or nil
end

local game_instance, local_pc, pawn_of = game.game_instance, game.local_pc, game.pawn_of

-- The local player's camera manager.
function game.camera()
    local pc = local_pc()
    local camera = pc and pc.PlayerCameraManager
    return valid(camera) and camera or nil
end

-- Some monsters have a PlayerState too. They use id 0 or are flagged as bots.
local function is_person(ps)
    return ps.PlayerId ~= 0 and prop(ps, "bIsABot") ~= true
end

-- All players as { ps, pawn, id }, sorted by id.
function game.players()
    local out, w = {}, world()
    local gs = w and w.GameState
    if not valid(gs) then
        return out
    end
    local arr = gs.PlayerArray
    for i = 1, #arr do
        local ps = arr[i]
        if valid(ps) and is_person(ps) then
            local pawn = prop(ps, "PawnPrivate")
            out[#out + 1] = { ps = ps, pawn = valid(pawn) and pawn or nil, id = ps.PlayerId or i }
        end
    end
    table.sort(out, function(a, b)
        return a.id < b.id
    end)
    return out
end

-- Host only: all connected players, including their controllers.
function game.controllers()
    local out = {}
    for _, p in ipairs(game.players()) do
        local pc = p.ps:GetOwner()
        if valid(pc) then
            out[#out + 1] = { pc = pc, ps = p.ps, pawn = p.pawn, id = p.id, is_local = pc:IsLocalPlayerController() }
        end
    end
    return out
end

function game.living_pawns()
    local out = {}
    for _, p in ipairs(game.players()) do
        if p.pawn and not S.dead[p.id] then
            out[#out + 1] = p.pawn
        end
    end
    return out
end

local controllers = game.controllers

-- Host only: finds the player entry for a PlayerState.
function game.controller_of(player_state)
    for _, c in ipairs(controllers()) do
        if valid(player_state) and c.ps:GetAddress() == player_state:GetAddress() then
            return c
        end
    end
end

function game.location(actor)
    return actor:K2_GetActorLocation()
end

function game.distance_squared(a, b)
    local x, y, z = a.X - b.X, a.Y - b.Y, a.Z - b.Z
    return x * x + y * y + z * z
end

-- Host only: timestamp of the player's last movement in milliseconds, by the player's own clock. Nil before the first
-- one.
function game.client_clock(pawn)
    local ms = core.native(core.N.CLIENT_CLOCK, pawn.CharacterMovement:GetAddress())
    return ms >= 0 and ms or nil
end

local UPDATES_PER_SECOND = 100 -- higher than the server can reach, i.e. as often as possible

-- Host only: replicate this actor at the highest rate. By default idle actors only update twice a second and react late
-- when they start moving.
function game.replicate_fast(actor)
    actor.bAlwaysRelevant = true
    actor.NetUpdateFrequency = UPDATES_PER_SECOND
    actor.MinNetUpdateFrequency = UPDATES_PER_SECOND
end

-- The current map name, e.g. "Level09_Genesis".
function game.map_name()
    local w = world()
    return w and w:GetFullName():match("([^%.:/]+)$")
end

-- The first actor with this tag, or nil.
function game.find_tagged(tag)
    local list = {}
    core.find("/Script/Engine.Default__GameplayStatics"):GetAllActorsWithTag(game.world(), FName(tag), list)
    -- depending on the version, UE4SS returns the entries wrapped or unwrapped
    local ok, actor = pcall(function()
        return list[1]:get()
    end)
    actor = ok and actor or list[1]
    return valid(actor) and actor or nil
end

-- The level script actor of the current map, or nil if it isn't loaded yet.
function game.level_script()
    local w = world()
    local level = w and core.prop(w, "PersistentLevel")
    local script = valid(level) and core.prop(level, "LevelScriptActor")
    return valid(script) and script or nil
end

-- Finds an actor referenced by the level script, by its editor name. Cooked builds store these as
-- "<name>_ExecuteUbergraph_<map>_RefProperty".
function game.find_placed(name)
    local script = game.level_script()
    local map = script and world():GetFullName():match("([^%.:/]+)$")
    local thing = map and core.prop(script, name .. "_ExecuteUbergraph_" .. map .. "_RefProperty")
    return valid(thing) and thing or nil
end

return game
