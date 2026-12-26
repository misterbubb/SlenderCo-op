-- Helpers for the third-person figure that teammates see. In the original game it only casts a shadow.

local core = require("core")
local V = require("engine.math3d")

local valid, prop, engine_class = core.valid, core.prop, core.engine_class

local figure = {}

local poseable = {} -- pawn address -> copy with posed hands that is rendered instead, see players/hands.lua

function figure.set_poseable(pawn, copy)
    poseable[pawn:GetAddress()] = copy
end

-- Makes the shadow figure visible.
function figure.show(body)
    body:SetHiddenInGame(false, false)
    body:SetVisibility(true, false)
    body:SetOwnerNoSee(true) -- hidden only while spectating through this player's eyes
    body:SetOnlyOwnerSee(false)
    body:SetRenderInMainPass(true)
    -- the figure uses a separate lighting channel so your own flashlight ignores your shadow; teammates have to be lit
    -- normally
    body:SetLightingChannels(true, true, true)
    body:SetCastShadow(true)
    body:SetCastHiddenShadow(false)
end

-- Removes the black shadow material, which brings back the model's own skin and clothes.
function figure.use_own_materials(part)
    part:SetOverlayMaterial(nil)
    for i = 0, part:GetNumMaterials() - 1 do
        part:SetMaterial(i, nil)
    end
end

-- Shows or hides a figure. While being spectated it keeps its shadow but isn't rendered.
function figure.draw(pawn, on)
    local copy = poseable[pawn:GetAddress()]
    for _, name in ipairs({ "ShadowCaster", "StaticMesh", "StaticMesh1" }) do
        local part = prop(pawn, name)
        if name == "ShadowCaster" and valid(part) and valid(copy) then
            -- The original keeps animating and casts the shadow. Its arms hang down, while the raised arms of the copy
            -- would block the flashlight beam.
            part:SetRenderInMainPass(false)
            part:SetRenderInDepthPass(false)
            part:SetCastShadow(true)
            part = copy
        end
        if valid(part) then
            part:SetRenderInMainPass(on)
            part:SetRenderInDepthPass(on)
            if valid(copy) then
                part:SetCastShadow(false)
            end
        end
    end
end

-- Adds an animated mesh to a pawn, without a shadow.
function figure.add_part(pawn, mesh, animation)
    local part = pawn:AddComponentByClass(engine_class("SkeletalMeshComponent"), true, V.IDENTITY, false)
    part:SetSkeletalMeshAsset(mesh)
    if valid(animation) then
        part:SetAnimClass(animation)
    end
    part:SetLightingChannels(true, true, false)
    part:SetCastShadow(false)
    return part
end

core.on_new_world(function()
    poseable = {}
end)

return figure
