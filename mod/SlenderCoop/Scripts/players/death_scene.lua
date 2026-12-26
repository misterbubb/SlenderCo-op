-- Plays the game's death scene for one player. Normally the level reloads right after it, so the scene removes the
-- level's sky and sun. These are protected here and only hidden for the duration.

local core = require("core")
local game = require("engine.game")
local V = require("engine.math3d")

local native, N, log, try, S, HOST, clock = core.native, core.N, core.log, core.try, core.S, core.HOST, core.clock
local valid, prop, find = core.valid, core.prop, core.find
local world, local_pc, pawn_of, controllers, living_pawns, location =
    game.world, game.local_pc, game.pawn_of, game.controllers, game.living_pawns, game.location

local death_scene = {}

local ROOM = "/Game/Blueprints/Slender/Gameplay/BP_GameOverRoom.BP_GameOverRoom_C"
local SHAKE = "/Game/Blueprints/Slender/Gameplay/BP_ScaredShake.BP_ScaredShake_C"
local SECONDS = 2.1
local MAX_SECONDS = 15 -- if nobody is left to spectate, stay in the dark room until the restart

local function protect_lights()
    local lights = {}
    native(N.KEEP, 0)
    for _, class in ipairs({ "DirectionalLight", "SkyLight" }) do
        for _, actor in ipairs(FindAllOf(class) or {}) do
            if valid(actor) then
                native(N.KEEP, actor:GetAddress())
                local light = prop(actor, "LightComponent")
                if valid(light) and light.bVisible then
                    lights[#lights + 1] = light
                    light:SetVisibility(false, false)
                end
            end
        end
    end
    return lights
end

-- On the host the scene also shakes every client's camera, so tell them to stop.
local function stop_client_shakes()
    local shake = find(SHAKE)
    if S.net ~= HOST or not valid(shake) then
        return
    end
    for _, c in ipairs(controllers()) do
        if not c.is_local then
            try("calm others", function()
                c.pc:ClientStopCameraShake(shake, true)
            end)
        end
    end
end

function death_scene.play()
    local pc, class = local_pc(), core.load(ROOM)
    if not pc then
        return
    end
    -- The game spawns the room 10 km away, which unloads the vegetation and textures around the next view. Spawn it
    -- high above the player who will be spectated instead.
    local near = living_pawns()[1] or pawn_of(pc)
    local l = near and location(near) or { X = 0.0, Y = 0.0, Z = 0.0 }
    local at = {
        Rotation = V.IDENTITY.Rotation,
        Translation = { X = l.X, Y = l.Y, Z = l.Z + 12000.0 },
        Scale3D = V.IDENTITY.Scale3D,
    }
    local statics = find("/Script/Engine.Default__GameplayStatics")
    S.scene = { lights = protect_lights(), till = clock() + SECONDS }
    local room = statics:BeginDeferredActorSpawnFromClass(world(), class, at, 0, nil, 0)
    S.scene.room = room
    room.PlayerController = pc
    room.bHaunted = false
    statics:FinishSpawningActor(room, at, 0)
    pc:SetViewTargetWithBlend(room, 0.0, 0, 0.0, false)
    stop_client_shakes()
    log("death scene started, %d light(s) of the level kept", #S.scene.lights)
end

local function finish()
    local scene = S.scene
    S.scene = nil
    native(N.KEEP, 0)
    for _, light in ipairs(scene.lights) do
        if valid(light) then
            light:SetVisibility(true, false)
        end
    end
    if valid(scene.room) then
        scene.room:K2_DestroyActor()
    end
    log("death scene over")
end

-- Every frame while the scene is playing. Returns true when it has just ended.
function death_scene.tick()
    local scene, pc = S.scene, local_pc()
    local over = clock() > scene.till and (#living_pawns() > 0 or clock() > scene.till + MAX_SECONDS)
    if over or not valid(scene.room) then
        finish()
        return true
    end
    if pc and pc:GetViewTarget() ~= scene.room then
        pc:SetViewTargetWithBlend(scene.room, 0.0, 0, 0.0, false)
    end
    return false
end

core.on_new_world(function()
    native(N.KEEP, 0)
end)

return death_scene
