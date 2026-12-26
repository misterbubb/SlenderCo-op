-- Poses teammates' hands around the camcorder and the flashlight. The game's shadow figure has open hands and only
-- roughly placed items, so a second, poseable copy is rendered instead: every frame it takes the animated pose, then
-- the arms, hands and fingers are bent around the items.

local core = require("core")
local game = require("engine.game")
local V = require("engine.math3d")
local views = require("players.views")
local flashlight = require("players.flashlight")
local figure = require("players.figure")

local log, try, S, clock, valid, engine_class = core.log, core.try, core.S, core.clock, core.valid, core.engine_class
local location = game.location

local hands = {}

local FLASHLIGHT = "/Game/Art/Characters/Slender/Player/Props/SK_FlashlightA.SK_FlashlightA" -- first-person model, front = +X
local CAMCORDER_MATERIAL =
    "/Game/Import/05_Mountain/Models/Camcorder/Materials/CameraMat_CameraMat_47_MatInstnace_NoShimmer.CameraMat_CameraMat_47_MatInstnace_NoShimmer"
local FLASHLIGHT_AXES = { 1, 1, 3, 1 } -- local axis and sign of the front, then of the top
local CAMCORDER_AXES = { 3, -1, 1, 1 }
local MAX_DISTANCE = 6000 -- no posing beyond this distance
local FINGERS = { "index", "middle", "ring", "pinky" }

local holders = {} -- pawn address -> { id, pawn, body, copy, flashlight, camcorder, ... }

-- Bones -----------------------------------------------------------------------

local names = {}
local function bone_name(text)
    if not names[text] then
        names[text] = FName(text)
    end
    return names[text]
end

local function bone_at(body, bone)
    return V.of(body:GetSocketLocation(bone_name(bone)))
end

local function bone_axes(body, bone)
    return { V.axes(body:GetSocketRotation(bone_name(bone))) }
end

local function turn_bone(h, bone, axes)
    h.copy:SetBoneRotationByName(bone_name(bone), V.rot(axes[1], axes[2], axes[3]), 0)
end

local function each_axis(turn, axes)
    return { turn(axes[1]), turn(axes[2]), turn(axes[3]) }
end

-- Hand coordinates: a = along the fingers, b = towards the thumb, n = out of the palm.
local function hand_frame(sc, side)
    local w, m = bone_at(sc, "hand_" .. side), bone_at(sc, "middle_01_" .. side)
    local a = V.unit(V.mix(m, 1, w, -1))
    local b = V.square_to(V.mix(bone_at(sc, "index_01_" .. side), 1, bone_at(sc, "pinky_01_" .. side), -1), a)
    return a, b, side == "r" and V.cross(a, b) or V.cross(b, a), V.length(V.mix(m, 1, w, -1))
end

-- Works out the orientation of every finger bone in the closed hand, in hand coordinates. Only needed once per figure.
local function compute_grip(h, side, bend, thumb)
    local sc = h.body
    local a, b, n, len = hand_frame(sc, side)
    local function into(v)
        return { V.dot(v, a), V.dot(v, b), V.dot(v, n) }
    end
    local out = { side = side, len = len, bones = {} }
    local ax = bone_axes(sc, "hand_" .. side)
    out.hand = { into(ax[1]), into(ax[2]), into(ax[3]) }
    local function chain(name, dirs)
        local p, before = {}, function(v)
            return v
        end
        for j = 1, 3 do
            p[j] = bone_at(sc, name .. "_0" .. j .. "_" .. side)
        end
        local d = { into(V.mix(p[2], 1, p[1], -1)), into(V.mix(p[3], 1, p[2], -1)) }
        -- the last joint has no child bone, so assume it points along the same local axis as the one before
        local x2, x3 = bone_axes(sc, name .. "_02_" .. side), bone_axes(sc, name .. "_03_" .. side)
        local u, last = V.unit(d[2]), { 0, 0, 0 }
        for k = 1, 3 do
            last = V.mix(last, 1, into(x3[k]), V.dot(into(x2[k]), u))
        end
        d[3] = last
        for j = 1, 3 do
            local prev = before
            local t = V.turn(prev(d[j]), dirs[j])
            before = function(v)
                return t(prev(v))
            end
            local x = bone_axes(sc, name .. "_0" .. j .. "_" .. side)
            out.bones[#out.bones + 1] =
                { name .. "_0" .. j .. "_" .. side, { before(into(x[1])), before(into(x[2])), before(into(x[3])) } }
        end
    end
    for i, f in ipairs(FINGERS) do
        local dirs, sum = {}, 0
        for j = 1, 3 do
            sum = sum + math.rad(bend[i][j])
            dirs[j] = V.unit({ math.cos(sum), (bend[i].lean or 0) * math.cos(sum), math.sin(sum) })
        end
        chain(f, dirs)
    end
    chain("thumb", { V.unit(thumb[1]), V.unit(thumb[2]), V.unit(thumb[3]) })
    local shoulder, elbow, wrist =
        bone_at(sc, "upperarm_" .. side), bone_at(sc, "lowerarm_" .. side), bone_at(sc, "hand_" .. side)
    out.upper, out.lower = V.length(V.mix(elbow, 1, shoulder, -1)), V.length(V.mix(wrist, 1, elbow, -1))
    return out
end

-- Two-bone IK: moves the wrist to `to` with the elbow towards `pole`, then sets the hand (a, b, n) and fingers. `w`
-- blends from the animated pose (0) to the target (1).
local function reach(h, g, to, pole, a, b, n, w)
    local sc, side = h.body, g.side
    local s0, e0, w0 = bone_at(sc, "upperarm_" .. side), bone_at(sc, "lowerarm_" .. side), bone_at(sc, "hand_" .. side)
    if w < 1 then
        local a0, b0 = hand_frame(sc, side)
        to, a = V.mix(w0, 1 - w, to, w), V.unit(V.mix(a0, 1 - w, a, w))
        b = V.square_to(V.mix(b0, 1 - w, b, w), a)
        n = side == "r" and V.cross(a, b) or V.cross(b, a)
    end
    local L1, L2 = g.upper, g.lower
    local d = V.mix(to, 1, s0, -1)
    local dist = math.sqrt(V.dot(d, d))
    local dir = V.unit(d)
    dist = math.max(math.abs(L1 - L2) + 0.5, math.min((L1 + L2) * 0.985, dist))
    to = V.mix(s0, 1, dir, dist)
    local along = (L1 * L1 - L2 * L2 + dist * dist) / (2 * dist)
    local up = math.sqrt(math.max(0, L1 * L1 - along * along))
    local e = V.sum(s0, 1, dir, along, V.square_to(pole, dir), up)
    local t1 = V.turn(V.mix(e0, 1, s0, -1), V.mix(e, 1, s0, -1))
    local fore = V.unit(V.mix(to, 1, e, -1))
    local t2 = V.turn(t1(V.mix(w0, 1, e0, -1)), fore)
    turn_bone(h, "upperarm_" .. side, each_axis(t1, bone_axes(sc, "upperarm_" .. side)))
    local low = bone_axes(sc, "lowerarm_" .. side)
    for k = 1, 3 do
        low[k] = t2(t1(low[k]))
    end
    -- distribute the hand's roll along the forearm: a little at the elbow, most of it at the wrist
    local H0 = bone_axes(sc, "hand_" .. side)
    local function mine(v)
        local q = { 0, 0, 0 }
        for k = 1, 3 do
            q = V.mix(q, 1, t2(t1(H0[k])), g.hand[k][v])
        end
        return q
    end
    local from, goal = mine(2), b
    if math.abs(V.dot(b, fore)) > 0.8 then
        from, goal = mine(3), n
    end
    from, goal = V.square_to(from, fore), V.square_to(goal, fore)
    local roll = math.atan(V.dot(V.cross(from, goal), fore), V.dot(from, goal))
    turn_bone(h, "lowerarm_" .. side, each_axis(V.spin(fore, roll * 0.4), low))
    local twist = bone_axes(sc, "lowerarm_twist_01_" .. side)
    for k = 1, 3 do
        twist[k] = t2(t1(twist[k]))
    end
    turn_bone(h, "lowerarm_twist_01_" .. side, each_axis(V.spin(fore, roll * 0.85), twist))
    local function out(v)
        return V.sum(a, v[1], b, v[2], n, v[3])
    end
    turn_bone(h, "hand_" .. side, each_axis(out, g.hand))
    if w >= 0.5 then
        for _, x in ipairs(g.bones) do
            turn_bone(h, x[1], each_axis(out, x[2]))
        end
    end
    return to
end

-- Grips -----------------------------------------------------------------------
-- Finger bend in degrees per joint, from index to little finger. `lean` spreads a finger sideways. Thumbs are given as
-- directions.

-- Right hand: flashlight at the waist, lying diagonally in the fist.
local FIST = { { 44, 70, 44, lean = -0.10 }, { 56, 76, 46 }, { 64, 82, 48, lean = 0.05 }, { 70, 84, 50, lean = 0.10 } }
local FIST_THUMB = { { 0.60, 0.22, 0.72 }, { 0.80, 0.05, 0.55 }, { 0.90, 0.10, 0.25 } }
-- Left hand: camcorder resting on the palm.
local PALM = { { 2, 18, 62, lean = 0.02 }, { 2, 56, 34 }, { 2, 68, 26, lean = -0.05 }, { 4, 70, 26, lean = -0.12 } }
local PALM_THUMB = { { 0.10, 0.85, 0.45 }, { 0.15, 0.55, 0.80 }, { 0.30, 0.30, 0.88 } }
local ANGLE = math.rad(48) -- between flashlight and hand

local function hold_flashlight(h, F, R, U, w)
    local k, g = h.scale, h.right
    local s0 = bone_at(h.body, "upperarm_r")
    local flat = V.unit({ F[1], F[2], F[3] * 0.55 }) -- the arm only follows half of the pitch
    local up = V.cross(flat, R)
    local n = V.square_to(V.sum(R, -0.90, up, 0.40), F)
    local q = V.cross(F, n)
    local a = V.sum(F, math.cos(ANGLE), q, math.sin(ANGLE))
    local b = V.sum(F, math.sin(ANGLE), q, -math.cos(ANGLE))
    local wrist =
        reach(h, g, V.sum(s0, 1, flat, 28 * k, R, 1 * k, up, -36 * k), V.sum(up, -1, R, 0.45, flat, -0.35), a, b, n, w)
    return V.sum(wrist, 1, a, g.len * 0.80, n, 2.8 * k, F, 4 * k, q, -1.0 * k)
end

local function hold_camcorder(h, F, R, U)
    local k, g = h.scale, h.left
    local s0 = bone_at(h.body, "upperarm_l")
    local flat = V.unit({ F[1], F[2], F[3] * 0.4 })
    local up = V.cross(flat, R)
    local mid = V.sum(s0, 1, flat, 37 * k, R, 6 * k, up, 0)
    local a, n = V.sum(F, 0.60, R, 0.80), U
    local b = V.cross(n, a) -- towards the thumb
    b = { -b[1], -b[2], -b[3] }
    local palm = V.sum(mid, 1, U, -(h.box.high + 1.4 * k), F, -h.box.long * 0.10, R, 0.2 * k)
    local at = V.sum(palm, 1, a, -g.len * 0.75)
    local wrist = reach(h, g, at, V.sum(up, -1, R, -0.40), a, b, n, 1)
    -- if the arm couldn't reach, keep the camera in the hand
    return V.sum(mid, 1, wrist, 1, at, -1)
end

-- Items and rendering ---------------------------------------------------------

local function place(item, axes, at, F, U)
    local X, Y, Z = V.orient(axes[1], axes[2], axes[3], axes[4], F, U)
    item:K2_SetWorldLocationAndRotation({ X = at[1], Y = at[2], Z = at[3] }, V.rot(X, Y, Z), false, {}, true)
end

-- `middle` is where the center of the camcorder should be; the mesh origin is off-center.
local function place_camcorder(h, middle, F, U)
    local X, Y, Z = V.orient(CAMCORDER_AXES[1], CAMCORDER_AXES[2], CAMCORDER_AXES[3], CAMCORDER_AXES[4], F, U)
    local m = h.box.mid
    place(h.camcorder, CAMCORDER_AXES, V.sum(middle, 1, X, -m[1], Y, -m[2], Z, -m[3]), F, U)
end

local function add_copy(pawn, body)
    local copy = pawn:AddComponentByClass(engine_class("PoseableMeshComponent"), true, V.IDENTITY, false)
    copy:K2_AttachToComponent(body, FName("None"), 2, 2, 2, false)
    copy:SetSkinnedAssetAndUpdate(body:GetSkeletalMeshAsset(), true)
    for i = 0, body:GetNumMaterials() - 1 do
        copy:SetMaterial(i, body:GetMaterial(i))
    end
    -- always use the highest LOD, otherwise the eyes turn blurry first
    copy:SetForcedLOD(1)
    copy.bForceMipStreaming = true
    copy.VisibilityBasedAnimTickOption = 0
    body.VisibilityBasedAnimTickOption = 0
    copy:SetBoundsScale(1.5)
    copy:SetLightingChannels(true, true, true)
    copy:SetOwnerNoSee(true)
    copy:SetRenderInMainPass(false) -- hidden until it has its first pose
    copy:SetRenderInDepthPass(false)
    return copy
end

local function add_flashlight(pawn, body)
    local item = figure.add_part(pawn, core.load(FLASHLIGHT), nil)
    item:SetLightingChannels(true, true, true)
    item:SetRelativeScale3D(body:K2_GetComponentScale())
    item:K2_AttachToComponent(body, FName("None"), 1, 1, 1, false) -- moves along between updates
    return item
end

local function set_up_camcorder(h)
    local item = h.camcorder
    item:SetRenderCustomDepth(false) -- no interaction outline
    item:SetMaterial(0, core.load(CAMCORDER_MATERIAL))
    item:K2_AttachToComponent(h.body, FName("None"), 1, 1, 1, false)
    local bounds, scale = item.StaticMesh:GetBounds(), V.of(item:K2_GetComponentScale())
    local extent, origin = V.of(bounds.BoxExtent), V.of(bounds.Origin)
    local front, top = CAMCORDER_AXES[1], CAMCORDER_AXES[3]
    h.box = {
        mid = { origin[1] * scale[1], origin[2] * scale[2], origin[3] * scale[3] },
        high = extent[top] * math.abs(scale[top]),
        long = extent[front] * math.abs(scale[front]),
    }
end

-- Some chapters destroy these components. Calling a function on a destroyed component crashes the game, so always check
-- all of them first.
local PARTS = { "pawn", "body", "copy", "flashlight", "camcorder", "old_flashlight" }

local function is_complete(h)
    for _, part in ipairs(PARTS) do
        if not valid(h[part]) then
            return false
        end
    end
    return true
end

-- `body` is the player's visible figure, see players/bodies.lua.
function hands.add(id, pawn, body)
    if not valid(pawn.StaticMesh) or not valid(pawn.StaticMesh1) then
        log("player %d has nothing to hold", id)
        return
    end
    local h = { id = id, pawn = pawn, body = body, since = clock(), scale = body:K2_GetComponentScale().X }
    h.camcorder, h.old_flashlight = pawn.StaticMesh, pawn.StaticMesh1
    set_up_camcorder(h)
    h.flashlight = add_flashlight(pawn, body)
    h.copy = add_copy(pawn, body)
    holders[pawn:GetAddress()] = h
end

-- Has to wait for the first animated pose.
local function compute_grips(h)
    h.right, h.left = compute_grip(h, "r", FIST, FIST_THUMB), compute_grip(h, "l", PALM, PALM_THUMB)
    log("player %d holds camcorder and flashlight", h.id)
end

-- Raises or lowers the arm over a fifth of a second.
local function raise(h)
    local now = clock()
    local step = math.min(0.1, now - (h.raised_at or now)) * 5
    h.raised_at = now
    h.raised = math.max(0, math.min(1, (h.raised or 0) + (h.lit and step or -step)))
    return h.raised
end

local function pose(h, eye)
    h.copy:CopyPoseFromSkeletalComponent(h.body)
    if not h.drawn then
        h.drawn = true
        figure.set_poseable(h.pawn, h.copy)
        figure.draw(h.pawn, true)
    end
    if not h.right then
        if clock() - h.since < 0.5 then
            return
        end
        compute_grips(h)
    end
    local v, l = views.at(h.id), location(h.pawn)
    if not v or (l.X - eye.X) ^ 2 + (l.Y - eye.Y) ^ 2 > MAX_DISTANCE ^ 2 then
        return
    end
    local pitch, yaw = views.angles(v)
    local F, R, U = V.axes({ Pitch = math.max(-55, math.min(45, pitch)), Yaw = yaw, Roll = 0 })
    local raised = raise(h)
    if raised > 0 then
        local at = hold_flashlight(h, F, R, U, raised)
        if h.lit then
            place(h.flashlight, FLASHLIGHT_AXES, at, F, U)
        end
    end
    place_camcorder(h, hold_camcorder(h, F, R, U), F, U)
end

-- Every frame.
function hands.tick()
    local camera = game.camera()
    if not camera then
        return
    end
    local eye = camera:GetCameraLocation()
    for _, h in pairs(holders) do
        if S.viewed ~= h.pawn and is_complete(h) then
            try("hands", pose, h, eye)
        end
    end
end

local function show_flashlight(h)
    h.lit = flashlight.is_lit(flashlight.state(flashlight.of(h.pawn)))
    h.flashlight:SetVisibility(h.lit and S.viewed ~= h.pawn, false)
    -- the weapon shows its own model again every time it is equipped
    h.old_flashlight:SetVisibility(false, false)
    h.old_flashlight:SetCastHiddenShadow(false)
end

-- Ten times a second, in step with the light beam.
function hands.fast_tick()
    for _, h in pairs(holders) do
        if is_complete(h) then
            try("flashlight in hand", show_flashlight, h)
        end
    end
end

local function stream_textures(h)
    if clock() > (h.sharpen_at or 0) then
        h.sharpen_at = clock() + 20
        h.body:PrestreamTextures(30.0, true, 0)
    end
end

-- Twice a second.
function hands.slow_tick()
    for key, h in pairs(holders) do
        if valid(h.pawn) and valid(h.body) then
            try("textures", stream_textures, h)
        else
            holders[key] = nil
        end
    end
end

core.on_new_world(function()
    holders = {}
end)

return hands
