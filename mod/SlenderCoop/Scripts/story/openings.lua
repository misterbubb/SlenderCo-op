-- Opening scenes of chapters. The game plays them whenever a player pawn spawns, no matter whose it is. This stops the
-- ones of teammates, so everyone only sees their own.

local core = require("core")
local game = require("engine.game")
local hooks = require("engine.hooks")
local chapters = require("story.chapters")

local log, try, S, SOLO, HOST, clock = core.log, core.try, core.S, core.SOLO, core.HOST, core.clock
local valid, prop, address, game_library = core.valid, core.prop, core.address, core.game_library
local local_pc, world = game.local_pc, game.world

local openings = {}

local MAX_WAIT = 5 -- seconds to wait until the owner of a pawn is known
local pending = {} -- { pawn, since, screens }
local seen_screens = {} -- black screens that were already assigned to a scene

local function new_black_screens()
    local list = {}
    for _, screen in ipairs(FindAllOf("W_BlackScreen_C") or {}) do
        if valid(screen) and not seen_screens[screen:GetAddress()] then
            seen_screens[screen:GetAddress()] = true
            list[#list + 1] = screen
        end
    end
    return list
end

local function in_coop()
    return S.net ~= SOLO or S.armed or S.want_connected or S.lobby ~= nil
end

-- The hooks have to be in place before the first co-op chapter loads.
local hooks_installed = false

local function install_hooks()
    hooks_installed = true
    for _, chapter in ipairs(chapters.openings) do
        local class = "BP_ProjectXCharacter_Survivor_" .. chapter
        local path = string.format("/Game/Blueprints/Gameplay/PlayerClasses/%s.%s_C:ReceiveBeginPlay", class, class)
        hooks.after(path, "opening of " .. chapter, function(context)
            if in_coop() then
                pending[#pending + 1] = { pawn = context:get(), since = clock(), screens = new_black_screens() }
            end
        end, true)
    end
end

-- Returns true for a teammate's pawn, false for our own, nil if unknown yet.
local function is_teammate(pawn)
    local pc = local_pc()
    local own, ps = pc and pc.PlayerState, prop(pawn, "PlayerState")
    if valid(own) and valid(ps) then
        return address(own) ~= address(ps)
    end
end

local function stop_scene(entry)
    local pawn, library = entry.pawn, game_library()
    library:CancelDelays(pawn)
    for _, screen in ipairs(entry.screens) do
        if valid(screen) then
            screen:RemoveFromParent()
        end
    end
    if S.net == HOST then
        pawn:SetActorTickEnabled(true)
    end
    pawn:ModifyCanMove(true)
    pawn:ModifyCanRotate(true)
    local own = game.pawn_of(local_pc())
    if own and own.bCanMove then
        library:ToggleCanPause(world(), true)
    end
    log("a teammate appeared, their opening scene stays on their screen")
end

-- Into the Abyss opens with the player waking up on the ground. The scene takes the eye height shortly after the pawn
-- has spawned, when the host's pawn may not have one yet, and then the camera starts below the ground.
-- eye height above the pawn's center, and how far the scene moves the camera down
local EYE_HEIGHT, CAMERA_DROP = 130.0, 280.0
local OPENING_WINDOW = 30 -- seconds after loading; there is no scene when starting from a checkpoint
local checked_pawn = nil -- the pawn that was already checked

local function fix_opening_camera()
    local me = game.pawn_of(local_pc())
    if not me or checked_pawn == address(me) then
        return
    elseif game.map_name() ~= "Level03_IntoTheAbyss" or clock() - S.level_loaded_at > OPENING_WINDOW then
        checked_pawn = address(me)
        return
    elseif me.bCanMove then
        return
    end
    local from = prop(me, "CachedLocation")
    if not from or from.X == 0 and from.Y == 0 then
        return -- the scene hasn't started yet
    end
    checked_pawn = address(me)
    local at, feet = game.location(me), 160.0
    local eyes = at.Z + EYE_HEIGHT
    log(
        "opening: the camera begins %.0f above the ground, %.0f is right",
        from.Z - CAMERA_DROP - (at.Z - feet),
        eyes - CAMERA_DROP - (at.Z - feet)
    )
    if math.abs(from.Z - eyes) > 15 then
        from.Z = eyes
        me.FirstPersonCameraComponent:K2_SetWorldLocation(
            { X = from.X, Y = from.Y, Z = eyes - CAMERA_DROP },
            false,
            {},
            true
        )
    end
end

-- Every frame.
function openings.tick(now)
    if S.net ~= SOLO then
        try("opening camera", fix_opening_camera)
    end
    if not hooks_installed and in_coop() then
        install_hooks()
    end
    for i = #pending, 1, -1 do
        local entry = pending[i]
        local teammate = valid(entry.pawn) and is_teammate(entry.pawn)
        if teammate ~= nil or now - entry.since > MAX_WAIT then
            table.remove(pending, i)
            if teammate then
                try("a teammate's opening", stop_scene, entry)
            end
        end
    end
end

core.on_new_world(function()
    pending, seen_screens, checked_pawn = {}, {}, nil
end)

return openings
