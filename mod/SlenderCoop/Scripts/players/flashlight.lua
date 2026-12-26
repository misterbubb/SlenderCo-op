-- Flashlight state and teammates' light beams.

local core = require("core")
local game = require("engine.game")
local V = require("engine.math3d")
local messages = require("engine.messages")
local views = require("players.views")

local log, try, S, HOST, CLIENT, valid, prop = core.log, core.try, core.S, core.HOST, core.CLIENT, core.valid, core.prop
local players, controllers = game.players, game.controllers

local flashlight = {}

-- Values of WeaponState. In all other states the flashlight is raised.
local DOWN, TAKING_OUT, PUTTING_AWAY, ABOUT_TO_PUT_AWAY, NONE = 1, 5, 6, 7, 255

function flashlight.of(pawn)
    local weapons = prop(pawn, "WeaponComponent")
    local class =
        core.find("/Game/Blueprints/Weapons/Slender/BP_WeaponInstanceFlashlight.BP_WeaponInstanceFlashlight_C")
    if not valid(weapons) or not valid(class) then
        return nil
    end
    local weapon = weapons:GetWeaponFromClass(class, true)
    return valid(weapon) and weapon or nil
end

function flashlight.state(weapon)
    return weapon and weapon.WeaponState or DOWN
end

function flashlight.is_up(state)
    return state ~= DOWN and state ~= NONE and state ~= PUTTING_AWAY and state ~= ABOUT_TO_PUT_AWAY
end

-- The light stays on until the flashlight has been put away completely.
function flashlight.is_lit(state)
    return flashlight.is_up(state) and state ~= TAKING_OUT or state == PUTTING_AWAY or state == ABOUT_TO_PUT_AWAY
end

-- Teammates' beams ------------------------------------------------------------
-- The game aims beams from the first-person arms, which only exist for the local player, so a teammate's beam would end
-- up at the map origin. Instead it is attached to the visible figure, in front of the head, and follows that player's
-- view.

local REACH = 60 -- distance in front of the head

local beams = {} -- pawn address -> { pawn, id, body, spot, on, strong, watched }
local focused = {} -- player id -> beam is focused (right mouse button)

local function take_over(p, weapon)
    local spot, body = weapon.SpotLight, p.pawn.ShadowCaster
    weapon.SpotLight = nil
    spot:K2_AttachToComponent(body, FName("None"), 1, 1, 1, false)
    log("taking over player %d's flashlight beam (head bone found: %s)", p.id, body:DoesSocketExist(FName("head")))
    return { pawn = p.pawn, id = p.id, body = body, spot = spot }
end

local function update_beam(p)
    local key, weapon = p.pawn:GetAddress(), flashlight.of(p.pawn)
    if not weapon then
        return
    end
    if not beams[key] and valid(weapon.SpotLight) then
        beams[key] = take_over(p, weapon)
    end
    local beam = beams[key]
    if not beam or not valid(beam.spot) then
        return
    end
    local on = flashlight.is_lit(flashlight.state(weapon)) and not S.dead[p.id]
    local strong = on and focused[p.id] or false
    if on == beam.on and strong == beam.strong then
        return
    end
    beam.on, beam.strong = on, strong
    if on then
        beam.spot:SetIntensity(strong and weapon.HighBeamLightIntensity or weapon.LightIntensity)
        beam.spot:SetOuterConeAngle(strong and weapon.HighBeamConeAngle or weapon.ConeAngle)
        beam.spot:SetAttenuationRadius(strong and weapon.HighBeamLightRadius or weapon.LightRadius)
    end
    beam.spot:SetVisibility(on, false)
    log("player %d's flashlight %s%s", p.id, on and "on" or "off", strong and " (focused)" or "")
end

-- Host: focused beams aren't replicated by the game.
local function share_focus()
    for _, c in ipairs(controllers()) do
        local weapon = c.pawn and flashlight.of(c.pawn)
        local strong = weapon ~= nil and weapon:IsEquipped() and weapon.bBeamModeActive == true
        if strong ~= (focused[c.id] or false) then
            focused[c.id] = strong
            messages.to_all_clients("beam|" .. c.id .. "|" .. (strong and 1 or 0))
        end
    end
end
messages.from_host.beam = function(rest)
    local id, strong = rest:match("^(%d+)|(%d)$")
    if id and S.net == CLIENT then
        focused[tonumber(id)] = strong == "1"
    end
end

-- Sends all focused beams again, for a player who just joined.
function flashlight.resend()
    focused = {}
end

function flashlight.tick()
    if S.net == HOST then
        try("focused beams", share_focus)
    end
    for _, p in ipairs(players()) do
        if p.pawn and not p.pawn:IsLocallyControlled() then
            try("beam", update_beam, p)
        end
    end
end

-- Same as the game: half a meter in front of the flashlight model.
local function aim_from_model(spot, model)
    local p, r = model:K2_GetComponentLocation(), model:K2_GetComponentRotation()
    local dx, dy, dz = V.forward(r.Pitch, r.Yaw)
    spot:K2_SetWorldLocationAndRotation(
        { X = p.X + dx * 50, Y = p.Y + dy * 50, Z = p.Z + dz * 50 },
        { Pitch = r.Pitch, Yaw = r.Yaw, Roll = r.Roll },
        false,
        {},
        true
    )
end

-- Only the direction comes from the (delayed) view. With its position as well, a running player would outrun their own
-- light and be lit from behind.
local function aim_from_head(beam, v)
    local pitch, yaw = views.angles(v)
    local head = beam.body:GetSocketLocation(FName("head"))
    local ahead, side = V.forward(0, yaw)
    local _, _, up = V.forward(pitch, yaw)
    beam.spot:K2_SetWorldLocationAndRotation(
        { X = head.X + ahead * REACH, Y = head.Y + side * REACH, Z = head.Z + up * REACH - 20 },
        { Pitch = pitch, Yaw = yaw, Roll = 0.0 },
        false,
        {},
        true
    )
end

-- Normally the beam moves with the figure. The spectator's flashlight model isn't part of the figure, so while
-- spectating the beam is placed in world space.
local function set_attachment(beam, watched)
    if beam.watched ~= watched then
        beam.watched = watched
        -- The game's flashlight casts no shadows. The player holding it can't tell, but teammates would see the light
        -- pass through walls.
        beam.spot:SetCastShadows(not watched)
        beam.spot:SetAbsolute(watched, true, false)
    end
end

local function aim(beam, model)
    local watched, v = model ~= nil and beam.pawn == S.viewed, views.at(beam.id)
    set_attachment(beam, watched)
    if watched then
        aim_from_model(beam.spot, model)
    elseif v then
        aim_from_head(beam, v)
    end
end

-- Every frame. `model` is the spectator's flashlight model, if there is one.
function flashlight.aim(model)
    for key, beam in pairs(beams) do
        if not valid(beam.pawn) or not valid(beam.spot) or not valid(beam.body) then
            beams[key] = nil
        elseif beam.on then
            try("aiming a beam", aim, beam, model)
        end
    end
end

core.on_new_world(function()
    beams, focused = {}, {}
end)

return flashlight
