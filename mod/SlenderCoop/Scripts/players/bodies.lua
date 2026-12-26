-- Teammates' bodies. The game's shadow-only figure becomes a visible character whose head follows the player's view and
-- who walks smoothly. Also keeps players from interfering with each other.

local core = require("core")
local game = require("engine.game")
local hooks = require("engine.hooks")
local views = require("players.views")
local figure = require("players.figure")
local hands = require("players.hands")
local chapters = require("story.chapters")
local screen = require("ui.screen")

local native, N, log, try, S, HOST, CLIENT = core.native, core.N, core.log, core.try, core.S, core.HOST, core.CLIENT
local clock, valid, short_name, prop = core.clock, core.valid, core.short_name, core.prop
local local_pc, pawn_of, players, controllers, location =
    game.local_pc, game.pawn_of, game.players, game.controllers, game.location

local bodies = {}

local MODELS = {
    "/Game/Art/Characters/Slender/CharliesParents/sk_laurenshadow.sk_laurenshadow",
    "/Game/Art/Characters/Slender/CharliesParents/SK_CharliesDadShadow.SK_CharliesDadShadow",
}

local figures = {} -- pawn address -> { id, pawn, body, pitch, animation, height, eased_at }

-- Setting up a body -----------------------------------------------------------

local function model_height(body)
    return body:GetSkeletalMeshAsset():GetBounds().BoxExtent.Z
end

-- Swaps the model and scales the new one to the height of the original.
local function change_model(body, path)
    local before, scale = model_height(body), body.RelativeScale3D.Z
    body:SetSkeletalMeshAsset(core.load(path))
    local k = scale * before / model_height(body)
    body:SetRelativeScale3D({ X = k, Y = k, Z = k })
end

-- The pawn's own tick keeps the figure under the player, but it doesn't run for teammates on a client. There the figure
-- is attached to the character mesh, which the engine already moves smoothly.
local function attach_to_mesh(pawn, body)
    local l = location(pawn)
    body:SetAbsolute(false, body.bAbsoluteRotation, body.bAbsoluteScale)
    body:K2_AttachToComponent(pawn.Mesh, FName("None"), 1, 1, 1, false)
    body:K2_SetWorldLocation(
        { X = l.X, Y = l.Y, Z = l.Z - pawn.CapsuleComponent:GetScaledCapsuleHalfHeight() },
        false,
        {},
        true
    )
end

local function set_up_body(p, number)
    local pawn, body = p.pawn, p.pawn.ShadowCaster
    figures[pawn:GetAddress()] = { id = p.id, pawn = pawn, body = body }
    local keeps_model = chapters.own_figure[game.map_name()]
    if not keeps_model then
        change_model(body, MODELS[(number - 1) % #MODELS + 1])
    end
    figure.use_own_materials(body)
    if S.net == CLIENT then
        attach_to_mesh(pawn, body)
    end
    body:SetAbsolute(body.bAbsoluteLocation, true, body.bAbsoluteScale) -- rotation is set in turn_figure
    figure.show(body)
    body:SetForcedLOD(1)
    body.bForceMipStreaming = true
    log("player %d's body is %s", p.id, short_name(body:GetSkeletalMeshAsset()))
    if keeps_model then
        return
    end
    for _, name in ipairs({ "StaticMesh", "StaticMesh1" }) do -- camcorder and flashlight are shadow-only too
        local item = pawn[name]
        figure.use_own_materials(item)
        item:SetHiddenInGame(false, false)
        item:SetOnlyOwnerSee(false)
        item:SetLightingChannels(true, true, true)
    end
    hands.add(p.id, pawn, body)
end

-- Turning and walking ---------------------------------------------------------
-- A teammate's rotation arrives in uneven steps, so the figure follows that player's interpolated view instead.

local function turn_figure(f)
    local v = views.at(f.id)
    if not v then
        return
    end
    local pitch, yaw = views.angles(v)
    f.pitch = pitch
    f.body:K2_SetWorldRotation({ Pitch = 0.0, Yaw = yaw - 90.0, Roll = 0.0 }, false, {}, true)
end

-- The animation gets the pitch in steps of 1.4 degrees, and as 359, 358... when looking down, which the pose treats as
-- looking all the way up. Replace it with the interpolated pitch.
hooks.after(
    "/Game/Art/Characters/Animations/Default/3P/ABP_Character_ThirdPerson_Unarmed.ABP_Character_ThirdPerson_Unarmed_C:BlueprintUpdateAnimation",
    "head pitch",
    function(context)
        local animation = context:get()
        local look, address = animation.LookDirection, animation:GetAddress()
        for _, f in pairs(figures) do
            if f.pitch and valid(f.body) then
                f.animation = f.animation or f.body:GetAnimInstance():GetAddress()
                if f.animation == address then
                    look.Pitch = f.pitch
                    return
                end
            end
        end
        if look.Pitch > 180 then
            look.Pitch = look.Pitch - 360
        end
    end
)

-- On the host, a client's position updates in steps. After the game has placed the figure, move it to the interpolated
-- position. The height is eased with the same delay, so feet stay on slopes and stairs don't jerk.
local function smooth_walk(context)
    if S.net ~= HOST then
        return
    end
    local pawn = context:get()
    local f = figures[pawn:GetAddress()]
    if not f or not valid(f.body) then
        return
    end
    local key, l, ms = "walk" .. f.id, location(pawn), game.client_clock(pawn)
    if not ms then
        return
    end
    views.add_timed_sample(key, ms, l.X, l.Y, l.Z, 0, 0, 0)
    local v, now = views.at(key), clock()
    local feet = l.Z - pawn.CapsuleComponent:GetScaledCapsuleHalfHeight()
    local height = f.height
    -- first update, teleport or fall
    if not height or math.abs(feet - height) > 200 then
        height = feet
    end
    f.height = height + (feet - height) * (1 - math.exp(-(now - (f.eased_at or now)) / views.lateness(key)))
    f.eased_at = now
    f.body:K2_SetWorldLocation({ X = v.x, Y = v.y, Z = f.height }, false, {}, true)
end
for _, class in ipairs({ "BP_ProjectXCharacter_Survivor_Upscaled", "BP_ProjectXCharacter_Survivor" }) do
    hooks.after(
        string.format("/Game/Blueprints/Gameplay/PlayerClasses/%s.%s_C:ReceiveTick", class, class),
        "smooth walk",
        smooth_walk
    )
end

-- Keeping per-player effects separate -----------------------------------------

local noise = {} -- pawn address -> "heard", "fading" or "silent"

-- A teammate's screen static and its sound must not show up here, unless we are spectating them.
local function update_effects(pawn)
    local effects, screen_effect = prop(pawn, "EffectsSystem"), prop(pawn, "PostProcess")
    if not valid(effects) then
        return
    end
    if valid(screen_effect) then
        screen_effect.bEnabled = false
    end
    local key, wanted = pawn:GetAddress(), S.viewed == pawn and not S.scene and "heard" or "silent"
    if noise[key] == wanted then
        return
    end
    if wanted == "heard" then
        noise[key] = "heard"
        effects:SetComponentTickEnabled(true)
        effects:TogglePlayerSounds(true)
    elseif noise[key] ~= "fading" then
        noise[key] = "fading" -- needs one more tick to fade out
        effects.GlitchIntensity = 0.0
        effects:TogglePlayerSounds(false)
    else
        noise[key] = "silent"
        effects.GlitchIntensity = 0.0
        effects:SetComponentTickEnabled(false)
    end
end

-- The game crashes if a character's EffectsSystem still points at a destroyed post-process component.
local function clear_dangling_effects(pawn)
    local effects = prop(pawn, "EffectsSystem")
    if valid(effects) and not valid(prop(pawn, "PostProcess")) then
        native(N.DROP_EFFECTS, effects:GetAddress())
    end
end

-- The focused flashlight stuns everything it hits, including teammates. The native helper ignores damage between these
-- pawns.
local function protect_team()
    local team = {}
    for _, p in ipairs(players()) do
        if p.pawn and #team < 4 then
            team[#team + 1] = p.pawn:GetAddress()
        end
    end
    native(N.TEAM, team[1] or 0, team[2] or 0, team[3] or 0, team[4] or 0)
end

-- Host: pages count per team, so everyone joins the host's team. Pawns also stay relevant at any distance.
local function share_team()
    local list, team = controllers(), nil
    for _, c in ipairs(list) do
        if c.is_local then
            team = c.ps.Team
        end
        if c.pawn then
            game.replicate_fast(c.pawn)
        end
    end
    for _, c in ipairs(list) do
        if team and c.ps.Team ~= team then
            log("player %d joins the host's team", c.id)
            c.ps:SetTeam(team)
        end
    end
end

-- Eye height ------------------------------------------------------------------
-- The game sometimes stores a wrong eye height: zero if the host crouches before the level has started, and the full
-- body height whenever a player stands up again.

local standing = {} -- { pawn, since, height }

local function fix_eye_height()
    local me = pawn_of(local_pc())
    if not me or not valid(prop(me, "FirstPersonCameraComponent")) then
        return
    end
    if standing.pawn ~= me:GetAddress() then
        standing = {
            pawn = me:GetAddress(),
            since = clock(),
            height = me:GetClass():GetCDO().FirstPersonCameraComponent.RelativeLocation.Z,
        }
    end
    local now = me.BaseEyeHeight
    local too_low = now < 10 and not me.bIsCrouched and clock() - standing.since > 1.5
    if now > standing.height + 0.5 or too_low then
        me.BaseEyeHeight = standing.height
    end
end

-- Ticks -----------------------------------------------------------------------

-- Hides teammates during films and scenes.
local function hide(f, on)
    f.hidden = on
    f.body:SetHiddenInGame(on, true)
    for _, name in ipairs({ "StaticMesh", "StaticMesh1" }) do
        local item = prop(f.pawn, name)
        if valid(item) then
            item:SetHiddenInGame(on, true)
        end
    end
end

-- Every frame.
function bodies.tick()
    local in_film = screen.film ~= nil
    for key, f in pairs(figures) do
        if valid(f.pawn) and valid(f.body) then
            if (f.hidden or false) ~= in_film then
                try("figures in a film", hide, f, in_film)
            end
            try("turning", turn_figure, f)
        else
            figures[key] = nil
        end
    end
    try("eye height", fix_eye_height)
end

-- Twice a second.
function bodies.slow_tick()
    for number, p in ipairs(players()) do
        if p.pawn then
            try("effects", clear_dangling_effects, p.pawn)
            if not p.pawn:IsLocallyControlled() then
                try("noise", update_effects, p.pawn)
                if not figures[p.pawn:GetAddress()] then
                    try("body", set_up_body, p, number)
                end
            end
        end
    end
    for _, f in pairs(figures) do -- hands and light may have been added in the meantime
        if f.hidden and valid(f.pawn) and valid(f.body) then
            try("figures in a film", hide, f, true)
        end
    end
    if S.net == HOST then
        try("team protection", protect_team)
        try("team", share_team)
    end
end

core.on_new_world(function()
    figures, noise, standing = {}, {}, {}
    native(N.TEAM, 0, 0, 0, 0)
end)

return bodies
