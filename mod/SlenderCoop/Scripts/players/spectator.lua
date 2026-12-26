-- Spectating a teammate after death: camera, first-person arms, flashlight, zoom and screen static.

local core = require("core")
local game = require("engine.game")
local V = require("engine.math3d")
local hooks = require("engine.hooks")
local messages = require("engine.messages")
local views = require("players.views")
local flashlight = require("players.flashlight")
local figure = require("players.figure")
local death_scene = require("players.death_scene")

local native, N, log, try, S, CLIENT, clock = core.native, core.N, core.log, core.try, core.S, core.CLIENT, core.clock
local valid, short_name, prop, find, engine_class, system_library, game_library =
    core.valid, core.short_name, core.prop, core.find, core.engine_class, core.system_library, core.game_library
local world, local_pc, pawn_of, players, distance_squared =
    game.world, game.local_pc, game.pawn_of, game.players, game.distance_squared

local spectator = {}

local camera_actor = nil
local view = { pitch = 0, yaw = 0 } -- current camera direction
local choice = 1 -- index into the living players

-- First-person arms -----------------------------------------------------------
-- A copy of the local player's first-person arms, attached to the spectator camera. Model and position are recorded
-- while the player is alive.

local model = nil -- recorded appearance of the local player's arms
local last_measure = nil
local arms = nil -- the copy: { mesh, gun, shown, state, hide_at, trail }

local SNAP = 2 -- EAttachmentRule::SnapToTarget

local function copy_vector(v)
    return { X = v.X, Y = v.Y, Z = v.Z }
end

local function copy_rotation(r)
    return { Pitch = r.Pitch, Yaw = r.Yaw, Roll = r.Roll }
end

-- Assets are stored by path, since the objects may be garbage collected between chapters.
local function path_of(asset)
    local path = valid(asset) and asset:GetFullName():match("^%S+%s+(/.+)$") or nil
    return path and not path:find("^/Engine/Transient") and not path:find("PersistentLevel", 1, true) and path or nil
end

-- Records the arms relative to the camera. Only while standing still with the flashlight raised, and only if two
-- measurements agree.
local function record_arms()
    local me, camera = pawn_of(local_pc()), game.camera()
    if not me or not camera or S.local_dead then
        return
    end
    local mesh, gun = prop(me.CosmeticsComponent, "Mesh1P"), prop(me.CosmeticsComponent, "Gun1P")
    local weapon, speed = flashlight.of(me), me:GetVelocity()
    local before = last_measure
    last_measure = nil
    if not weapon or not weapon:IsEquipped() or me:IsCaught() or speed.X ^ 2 + speed.Y ^ 2 > 100 then
        return
    end
    if not valid(mesh) or not valid(gun) or not valid(mesh:GetSkeletalMeshAsset()) then
        return
    end

    local from, look = camera:GetCameraLocation(), camera:GetCameraRotation()
    local at, hand =
        V.in_view(from, look, mesh:K2_GetComponentLocation()),
        V.in_view(from, look, mesh:GetSocketLocation(FName("hand_r")))
    last_measure = { at = at, hand = hand }
    for k = 1, 3 do
        if not before or math.abs(before.at[k] - at[k]) > 4 or math.abs(before.hand[k] - hand[k]) > 4 then
            return
        end
    end

    local F, R, U = V.axes(look)
    local function in_camera(axis)
        return { V.dot(axis, F), V.dot(axis, R), V.dot(axis, U) }
    end
    local X, Y, Z = V.axes(mesh:K2_GetComponentRotation())
    local materials = {}
    for i = 0, mesh:GetNumMaterials() - 1 do
        materials[i] = path_of(mesh:GetMaterial(i))
    end
    local parts = { mesh = path_of(mesh:GetSkeletalMeshAsset()), animation = path_of(mesh.AnimClass) }
    local gun_parts = { mesh = path_of(gun:GetSkeletalMeshAsset()), animation = path_of(gun.AnimClass) }
    if not parts.mesh or not gun_parts.mesh then
        return
    end
    if not model then
        log(
            "learned my arms: at (%.0f,%.0f,%.0f), right hand at (%.0f,%.0f,%.0f) in the picture",
            at[1],
            at[2],
            at[3],
            hand[1],
            hand[2],
            hand[3]
        )
    end
    model = {
        mesh = parts.mesh,
        animation = parts.animation,
        materials = materials,
        location = { X = at[1], Y = at[2], Z = at[3] },
        rotation = V.rot(in_camera(X), in_camera(Y), in_camera(Z)),
        scale = copy_vector(mesh:K2_GetComponentScale()),
        gun = {
            mesh = gun_parts.mesh,
            animation = gun_parts.animation,
            socket = gun:GetAttachSocketName():ToString(),
            location = copy_vector(gun.RelativeLocation),
            rotation = copy_rotation(gun.RelativeRotation),
            scale = copy_vector(gun.RelativeScale3D),
        },
    }
end

local function remove_arms()
    if not arms then
        return
    end
    for _, part in ipairs({ arms.gun, arms.mesh }) do
        if valid(part) then
            part:K2_DestroyComponent(part)
        end
    end
    arms = nil
end

local function show_arms(on)
    arms.shown = on
    arms.mesh:SetVisibility(on, false)
    arms.gun:SetVisibility(on, false)
end

local function build_arms(pawn)
    remove_arms()
    if not model then
        log("no arms to show, my own were never seen")
        return
    end
    local mesh = figure.add_part(pawn, core.load(model.mesh), model.animation and core.load(model.animation))
    mesh:K2_AttachToComponent(camera_actor.CameraComponent, FName("None"), SNAP, SNAP, SNAP, false)
    mesh:K2_SetRelativeLocationAndRotation(model.location, model.rotation, false, {}, true)
    mesh:SetRelativeScale3D(model.scale)
    for i, material in pairs(model.materials) do
        mesh:SetMaterial(i, core.load(material))
    end
    -- keep animating while the arms are off screen
    mesh.VisibilityBasedAnimTickOption = 0
    mesh:SetBoundsScale(5.0)
    local gun = figure.add_part(pawn, core.load(model.gun.mesh), model.gun.animation and core.load(model.gun.animation))
    gun:K2_AttachToComponent(mesh, FName(model.gun.socket), SNAP, SNAP, SNAP, false)
    gun:K2_SetRelativeLocationAndRotation(model.gun.location, model.gun.rotation, false, {}, true)
    gun:SetRelativeScale3D(model.gun.scale)
    arms = { mesh = mesh, gun = gun }
end

-- Plays the flashlight's raise or lower animation at the weapon's equip speed. Returns the duration.
local function play_swap(weapon, raise)
    local montage = raise and weapon.SwapWeaponIn1P or weapon.SwapWeaponOut1P
    local seconds = raise and weapon.EquipRate or weapon.UnequipRate
    local length = montage:GetPlayLength()
    if seconds <= 0 then
        seconds = length
    end
    arms.mesh:GetAnimInstance():Montage_Play(montage, length / seconds, 0, 0.0, true)
    log("watched player %s the flashlight, %s in %.2f s", raise and "raises" or "lowers", short_name(montage), seconds)
    return seconds
end

-- Updates the arms when the spectated player takes out or puts away the flashlight.
local function update_arms()
    if not arms or not valid(arms.mesh) then
        return
    end
    local weapon, now = flashlight.of(S.viewed), clock()
    if not weapon then
        return
    end
    local state, before = flashlight.state(weapon), arms.state
    local up = flashlight.is_up(state)
    if state ~= before then
        arms.state = state
        local was_up = before and flashlight.is_up(before)
        if not before then
            show_arms(up)
        elseif up and not was_up then
            show_arms(true)
            arms.hide_at = nil
            play_swap(weapon, true)
        elseif was_up and not up then
            arms.hide_at = now + play_swap(weapon, false)
        end
    end
    if arms.hide_at and now >= arms.hide_at then
        arms.hide_at = nil
        show_arms(false)
    end
end

-- The arms lag slightly behind when the view turns. The game derives this from the player's input, which a spectator
-- doesn't have. The animation also checks only once whether the flashlight is equipped, which fails for a copy.
hooks.after(
    "/Game/Art/Characters/Animations/Flashlight/1P/ABP_FlashLight_Slender.ABP_FlashLight_Slender_C:BlueprintUpdateAnimation",
    "spectated arms",
    function(context)
        if not arms or not valid(arms.mesh) then
            return
        end
        local animation = context:get()
        arms.animation = arms.animation or arms.mesh:GetAnimInstance():GetAddress()
        if animation:GetAddress() ~= arms.animation then
            return
        end
        animation.bWeaponEquipped = true

        local now = clock()
        local k = math.min(1, math.min(0.1, now - (arms.trailed_at or now)) * 10)
        arms.trailed_at = now
        local function short(angle)
            return (angle + 180) % 360 - 180
        end
        local function sway(angle)
            return math.max(-15, math.min(15, angle * 0.3 * (1 - k)))
        end
        local trail = arms.trail or { pitch = view.pitch, yaw = view.yaw }
        local pitch, yaw = short(view.pitch - trail.pitch), short(view.yaw - trail.yaw)
        arms.trail = { pitch = trail.pitch + pitch * k, yaw = trail.yaw + yaw * k }
        local delta = animation.DeltaRotation
        delta.Pitch, delta.Yaw, delta.Roll = sway(-pitch), sway(yaw), 0.0
    end
)

-- The spectator's flashlight model if visible. The beam starts there.
function spectator.flashlight_model()
    if arms and arms.shown and not S.scene and valid(arms.gun) then
        return arms.gun
    end
end

-- Zoom ------------------------------------------------------------------------
local smooth = {}
local next_modifier_check = 0

local function show_zoom(seen, dt)
    local k = math.min(1, dt * 14)
    if seen.fov > 5 then
        smooth.fov = smooth.fov and smooth.fov + (seen.fov - smooth.fov) * k or seen.fov
        camera_actor.CameraComponent:SetFieldOfView(smooth.fov)
    end
    smooth.zoom = smooth.zoom and smooth.zoom + (seen.zoom - smooth.zoom) * k or seen.zoom
    if math.abs(smooth.zoom - (smooth.zoom_shown or -1)) > 0.004 then
        smooth.zoom_shown = smooth.zoom
        game_library():UpdateZoomUIIndicator(camera_actor, smooth.zoom)
    end
end

-- Removes the local player's old zoom and the effects of the copied arms, which would add up with the spectated
-- player's.
local function drop_camera_modifiers()
    local camera = game.camera()
    local list, drop = camera.ModifierList, {}
    for i = 1, #list do
        local modifier = list[i]
        if valid(modifier) and not modifier:GetFullName():find("CameraShake", 1, true) then
            drop[#drop + 1] = modifier
        end
    end
    for _, modifier in ipairs(drop) do
        camera:RemoveCameraModifier(modifier)
    end
end

-- Post-processing and static --------------------------------------------------
-- The film look and the static come from a post-process component on the player's pawn, which is gone after death. The
-- spectator camera gets a copy.
local LOOK =
    "/Game/Blueprints/Gameplay/PlayerClasses/BP_ProjectXCharacter.BP_ProjectXCharacter_C:PostProcess_GEN_VARIABLE"
local STATIC = {
    "ChromaticAbberationIntensity",
    "GlitchIntensity",
    "GlitchAltIntensity",
    "DistortionIntensityX",
    "DistortionIntensityY",
}
local look, look_count = nil, 0
local static_is_off = false

local function set_look(name, value)
    game_library():SetPostProcessMaterialScalarParameter(look, 0, FName(name), value)
end

local function build_look()
    if valid(look) then
        return
    end
    look_count = look_count + 1
    local original = find(LOOK)
    look = StaticConstructObject(
        original:GetClass(),
        camera_actor,
        FName("SlenderCoopLook" .. look_count),
        0,
        0,
        false,
        false,
        original
    )
    set_look("BlackScreen", 0.0) -- starts at full black
    camera_actor:FinishAddComponent(look, false, V.IDENTITY)
    look.bEnabled = true
end

local function remove_look()
    if valid(look) then
        look:K2_DestroyComponent(look)
    end
    look = nil
end

-- Same formula as the game: random strengths up to the fear level every frame, with an occasional horizontal tear.
local function show_static(glitch)
    if not valid(look) then
        return
    end
    local effects = S.viewed.EffectsSystem
    -- also drives the static noise
    if math.abs(effects.GlitchIntensity - glitch) > 0.01 then
        effects.GlitchIntensity = glitch
    end
    if glitch > 0.004 and math.random() < glitch + 0.35 then
        static_is_off = false
        set_look("ChromaticAbberationIntensity", math.random() * glitch * effects.ChromaticAberrationMultiplier)
        set_look("GlitchIntensity", math.random() * glitch)
        set_look("GlitchAltIntensity", math.random() * glitch)
        if math.random() > 0.85 then
            local tear = glitch * effects.DistortionMultiplier
            set_look("DistortionIntensityX", (math.random() * 2 - 1) * tear)
            set_look("DistortionIntensityY", (math.random() * 2 - 1) * tear)
        end
    elseif not static_is_off then
        static_is_off = true
        for _, name in ipairs(STATIC) do
            set_look(name, 0.0)
        end
    end
end

-- Slender Man as seen by the spectated player ---------------------------------
-- His tentacles and flickering outline are driven 30 times a second by the local pawn. Without one they would freeze,
-- so update them from the spectated player.
local teleporters, next_teleporters, next_warp = {}, 0, 0

local function show_slender(glitch, now)
    if now < next_warp then
        return
    end
    next_warp = now + 0.033
    if now > next_teleporters then
        teleporters, next_teleporters = FindAllOf("BP_Teleporter_C") or {}, now + 1
    end
    local size = 1.0 - 0.999 * math.max(0, math.min(1, S.viewed.Sanity / 25))
    local warp = glitch > 0.004 and math.random() > 0.85 and 0.1 + 0.9 * math.random() or 0.0
    for _, enemy in ipairs(teleporters) do
        if valid(enemy) then
            local tentacles = prop(enemy, "TentacleGroup")
            if valid(tentacles) then
                tentacles:SetRelativeScale3D({ X = size, Y = size, Z = size })
            end
            for _, name in ipairs({ "Mesh", "RotatingPlane" }) do
                local part = prop(enemy, name)
                if valid(part) then
                    part:SetScalarParameterValueOnMaterials(FName("RefractionMult"), warp)
                end
            end
        end
    end
end

-- After a catch, the enemy's looping camera shake and close-range static keep playing, because they are only updated
-- while the local player has a pawn.
local QUIET_SECONDS = 5
local quiet_until = 0

local function stop_shakes()
    local camera = game.camera()
    if camera then
        camera:StopAllCameraShakes(true)
    end
end

local function mute_enemies()
    for _, enemy in ipairs(FindAllOf("BP_Teleporter_C") or {}) do
        local sound = prop(enemy, "RoamingNonSpatial")
        if valid(sound) then
            sound:SetVolumeMultiplier(0.0)
        end
    end
end

-- Vegetation ------------------------------------------------------------------
-- Grass and debris are generated around the camera during play, but not reliably around a spectator or a client who
-- just joined.
local has_grass, grown_at, next_grass_check, started = false, nil, 0, false

-- Returns whether there is any grass, and whether there is any near `at`. Stops at the first match because the checks
-- are slow.
local function find_grass(at)
    local any = false
    for _, grass in ipairs(FindAllOf("GrassInstancedStaticMeshComponent") or {}) do
        if valid(grass) and grass:GetInstanceCount() > 0 then
            any = true
            local origin, extent = {}, {}
            system_library():GetComponentBounds(grass, origin, extent, {})
            if math.abs(origin.X - at.X) < extent.X + 1000 and math.abs(origin.Y - at.Y) < extent.Y + 1000 then
                return true, true
            end
        end
    end
    return any, false
end

local function grow_grass(at)
    local start = clock()
    game_library():ForceLoadGrassAtLocation({ X = at.X, Y = at.Y, Z = at.Z })
    log("grew the plants around the camera in %.0f ms", (clock() - start) * 1000)
end

local function update_grass(now)
    local camera = game.camera()
    if not camera or S.scene then
        return
    end
    local at = camera:GetCameraLocation()
    if S.net == CLIENT and not started and pawn_of(local_pc()) then
        started = true
        grow_grass(at)
    end
    if not S.local_dead or now < next_grass_check then
        return
    end
    next_grass_check = now + 10
    local any, near = find_grass(at)
    has_grass = has_grass or any -- some chapters have no grass at all
    if not near and has_grass and (not grown_at or distance_squared(grown_at, at) > 1500 ^ 2) then
        grown_at = copy_vector(at)
        grow_grass(at)
    end
end

-- Choosing whom to spectate ---------------------------------------------------

function spectator.stop()
    remove_arms()
    remove_look()
    if valid(S.viewed) then
        figure.draw(S.viewed, true)
    end
    S.viewed, S.viewed_id = nil, nil
    native(N.FALLBACK_PLAYER, 0)
end

local function spectate(p)
    spectator.stop()
    S.viewed, S.viewed_id = p.pawn, p.id
    native(N.FALLBACK_PLAYER, p.pawn:GetAddress())
    if not valid(camera_actor) then
        camera_actor = world():SpawnActor(
            engine_class("CameraActor"),
            { X = 0, Y = 0, Z = 0 },
            { Pitch = 0, Yaw = 0, Roll = 0 }
        )
        camera_actor.CameraComponent:SetConstraintAspectRatio(false)
    end
    figure.draw(p.pawn, false)
    build_arms(p.pawn)
    log("spectating player %d", p.id)
    if S.net == CLIENT then
        messages.to_host("watch|" .. p.id)
    end
end

local function choose()
    local alive = {}
    for _, p in ipairs(players()) do
        if p.pawn and not S.dead[p.id] then
            alive[#alive + 1] = p
        end
    end
    if #alive == 0 then
        if S.viewed then
            spectator.stop()
        end
        return
    end
    local p = alive[(choice - 1) % #alive + 1]
    if S.viewed ~= p.pawn then
        spectate(p)
    end
end

-- Actors are replicated by distance to the client's view target, so the host has to know whom a dead client is
-- spectating.
messages.from_client.watch = function(rest, player_state)
    local id, pc = tonumber(rest), valid(player_state) and player_state:GetOwner() or nil
    for _, p in ipairs(players()) do
        if p.id == id and p.pawn and valid(pc) then
            pc:SetViewTargetWithBlend(p.pawn, 0.0, 0, 0.0, false)
        end
    end
end

function spectator.start()
    choice, quiet_until = 1, clock() + QUIET_SECONDS
    -- the death scene has its own shakes
    if not S.scene then
        stop_shakes()
    end
end

function spectator.next_player()
    choice = choice + 1
    choose()
end

-- Ticks -----------------------------------------------------------------------

-- Ten times a second.
function spectator.tick()
    if not S.local_dead or not local_pc() then
        return
    end
    choose()
    if S.scene then
        return
    end
    if clock() < quiet_until then
        mute_enemies()
    end
    if S.viewed then
        build_look()
    end
end

-- Twice a second.
function spectator.slow_tick(now)
    try("learn arms", record_arms)
    try("plants", update_grass, now)
end

local last_frame = 0

-- Every frame while dead: moves the camera to the spectated player's eyes.
function spectator.drive()
    local now = clock()
    local dt = math.min(0.1, now - last_frame)
    last_frame = now
    if S.scene then
        if not death_scene.tick() then
            return
        end
        stop_shakes()
        quiet_until, next_grass_check = now + QUIET_SECONDS, now + 2
        -- rebuild the arms to restart the walking shake that was just stopped
        if S.viewed then
            build_arms(S.viewed)
        end
    end
    if not valid(S.viewed) or not valid(camera_actor) then
        return
    end
    local pc, v, seen = local_pc(), views.at(S.viewed_id), views.seen_by(S.viewed_id)
    if not pc or not v or not seen then
        return
    end
    if pc:GetViewTarget() ~= camera_actor then
        pc:SetViewTargetWithBlend(camera_actor, 0.0, 0, 0.0, false)
    end
    view.pitch, view.yaw = views.angles(v)
    camera_actor:K2_SetActorLocationAndRotation(
        { X = v.x, Y = v.y, Z = v.z },
        { Pitch = view.pitch, Yaw = view.yaw, Roll = 0.0 },
        false,
        {},
        true
    )
    try("zoom", show_zoom, seen, dt)
    try("static", show_static, seen.glitch)
    try("slender look", show_slender, seen.glitch, now)
    try("arms", update_arms)
    if now > next_modifier_check then
        next_modifier_check = now + 0.5
        try("camera modifiers", drop_camera_modifiers)
    end
end

-- Every frame: drops references to a player who is gone.
function spectator.guard()
    if S.viewed and not valid(S.viewed) then
        remove_arms()
        S.viewed, S.viewed_id = nil, nil
        native(N.FALLBACK_PLAYER, 0)
    end
end

core.on_new_world(function()
    camera_actor, model, last_measure, arms, look, smooth = nil, nil, nil, nil, nil, {}
    teleporters, next_teleporters, static_is_off = {}, 0, false
    has_grass, grown_at, next_grass_check, started = false, nil, 0, false
    native(N.FALLBACK_PLAYER, 0)
end)

return spectator
