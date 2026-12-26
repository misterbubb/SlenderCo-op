-- On-screen UI: messages, prompts, the black loading screen and teammates' names, all in the style of the game's own
-- notices. Also removes the health bars left over from the shooter framework.

local core = require("core")
local game = require("engine.game")
local V = require("engine.math3d")
local hooks = require("engine.hooks")

local log, try, S, SOLO, clock, valid, find = core.log, core.try, core.S, core.SOLO, core.clock, core.valid, core.find
local game_instance, local_pc, players, location = game.game_instance, game.local_pc, game.players, game.location

local screen = {
    film = nil, -- set by story/cutscenes.lua while a film is held or playing: { black, head, hint, corner }
}

local FONT = "/Game/Art/UI/dbehavior_Font.dbehavior_Font"
local MESSAGE_SECONDS = 6
local NOT_IN_THE_WAY = 3 -- ESlateVisibility::HitTestInvisible

-- Creates a full-screen widget with an empty canvas.
local built = 0
local function new_layer(z_order)
    built = built + 1
    local widget =
        StaticConstructObject(find("/Script/UMG.UserWidget"), game_instance(), FName("SlenderCoopLayer" .. built))
    local tree = StaticConstructObject(find("/Script/UMG.WidgetTree"), widget, FName("Tree"))
    local canvas = StaticConstructObject(find("/Script/UMG.CanvasPanel"), tree, FName("Canvas"))
    widget.WidgetTree = tree
    tree.RootWidget = canvas
    return { widget = widget, tree = tree, canvas = canvas, z_order = z_order }
end

local function show_layer(layer)
    layer.widget:AddToViewport(layer.z_order)
    layer.widget:SetVisibility(NOT_IN_THE_WAY)
end

local function is_shown(layer)
    return layer ~= nil and valid(layer.widget) and layer.widget:IsInViewport()
end

local function new_text(layer, name, size, alignment)
    local text = StaticConstructObject(find("/Script/UMG.TextBlock"), layer.tree, FName(name))
    text.Font.FontObject = core.load(FONT)
    text.Font.Size = size
    text:SetText(FText(" "))
    text:SetRenderOpacity(0.0)
    local slot = layer.canvas:AddChildToCanvas(text)
    slot:SetAutoSize(true)
    slot:SetAlignment(alignment)
    return text, slot
end

screen.new_layer, screen.show_layer, screen.is_shown, screen.new_text = new_layer, show_layer, is_shown, new_text

-- Messages and prompts --------------------------------------------------------

local LINES = { head = 44, hint = 24, note = 26, corner = 24 } -- name -> font size; the hint sits right below the head
local HINT_BELOW = 0.055
local CORNER = { x = 0.85, y = 0.94 } -- next to the subtitles
local STRENGTH = 0.5 -- opacity of the game's own notices

local prompts = nil
local lines = {}
local next_check, last_tick = 0, 0
local note, note_until = nil, 0

function screen.status(format, ...)
    note, note_until = string.format(format, ...), clock() + MESSAGE_SECONDS
    log("on screen: %s", note)
end

local function build_prompts()
    prompts, lines = new_layer(1000), {}
    for name, size in pairs(LINES) do
        local text, slot = new_text(prompts, "Text_" .. name, size, { X = 0.5, Y = 0.5 })
        text:SetJustification(1)
        lines[name] = { text = text, slot = slot, alpha = 0 }
    end
    show_layer(prompts)
end

-- Updates one line of text: fade out, change, fade in. `x` and `y` are screen fractions.
local function update_line(name, wanted, y, dt, strength, x)
    local line = lines[name]
    if wanted and line.alpha == 0 then
        if line.shown ~= wanted then
            line.shown = wanted
            line.text:SetText(FText(wanted))
        end
        if line.y ~= y then
            line.y = y
            line.slot:SetAnchors({ Minimum = { X = x or 0.5, Y = y }, Maximum = { X = x or 0.5, Y = y } })
        end
    end
    local stays = wanted and line.shown == wanted and line.y == y
    line.alpha = math.max(0, math.min(1, line.alpha + (stays and 1.5 or -3) * dt))
    local opacity = line.alpha * (strength or STRENGTH)
    if opacity ~= line.opacity then
        line.opacity = opacity
        line.text:SetRenderOpacity(opacity)
    end
end

local blackout = nil

local function update_prompts(now, dt)
    if now > note_until then
        note = nil
    end
    local head, hint, y, hint_strength
    local film = screen.film
    if blackout and blackout.on then
        head, hint, y = blackout.head, blackout.hint, 0.46
        hint_strength = 0.35 + 0.2 * math.sin(now * 3) -- pulsing, so it doesn't look frozen
    elseif film and film.head then
        head, hint, y = film.head, film.hint, 0.46
    elseif S.viewed and not S.scene and not film then
        head, hint, y = "Spectating", "Press Space to switch player", 0.72
    end
    local corner = film and film.corner or nil
    if not prompts and not head and not note and not corner then
        return
    end
    if now > next_check then
        next_check = now + 0.5
        if not is_shown(prompts) then
            build_prompts()
        end
    end
    if not prompts then
        return
    end
    update_line("head", head, y, dt)
    update_line("hint", hint, y and y + HINT_BELOW, dt, hint_strength)
    update_line("note", note, S.net ~= SOLO and 0.62 or 0.9, dt)
    update_line("corner", corner, CORNER.y, dt, nil, CORNER.x)
end

-- Black screen while the host is loading --------------------------------------

local GIVE_UP_SECONDS = 45

-- Fades to black after the death scene. Ends when the level unloads.
function screen.go_black(head, hint, delay)
    if blackout then
        return
    end
    if S.scene then
        delay = math.max(0, S.scene.till - clock())
    end
    blackout = { at = clock() + (delay or 0), head = head, hint = hint }
end

local function update_blackout(now)
    if not blackout or now < blackout.at then
        return
    end
    local camera = game.camera()
    if not camera then
        return
    end
    if now > blackout.at + GIVE_UP_SECONDS then
        blackout = nil
        camera:StopCameraFade()
        screen.status("The host did not come back")
        return
    end
    if not blackout.on then
        log("screen black: %s / %s", blackout.head, blackout.hint)
    end
    blackout.on = true
    camera:SetManualCameraFade(1.0, { R = 0.0, G = 0.0, B = 0.0, A = 1.0 }, false)
end

local held_black = false

-- Black screen while an opening scene waits for the other players.
local function update_film_cover()
    local wanted = screen.film ~= nil and screen.film.black == true
    local camera = (wanted or held_black) and game.camera()
    if camera and wanted then
        camera:SetManualCameraFade(1.0, { R = 0.0, G = 0.0, B = 0.0, A = 1.0 }, false)
    elseif camera and not blackout then
        camera:StopCameraFade()
    end
    held_black = wanted
end

-- Teammates' names (only shown while looking at them) -------------------------

local NAME_RANGE = 3000

local names = nil
local tags = {} -- player id -> tag
local next_look, scene = 0, false

local function tag_of(player)
    local tag = tags[player.id]
    if not tag then
        local text, slot = new_text(names, "Name" .. player.id, 26, { X = 0.5, Y = 1.0 })
        text:SetShadowOffset({ X = 1.0, Y = 1.0 })
        text:SetShadowColorAndOpacity({ R = 0.0, G = 0.0, B = 0.0, A = 0.8 })
        tag = { text = text, slot = slot, alpha = 0 }
        tags[player.id] = tag
    end
    return tag
end

local function is_looked_at(eye, forward, pawn)
    local l = V.of(location(pawn))
    local half = pawn.CapsuleComponent:GetScaledCapsuleHalfHeight()
    local along = V.dot(V.mix(l, 1, eye, -1), forward)
    if along < 20 or along > NAME_RANGE then
        return false
    end
    local p = V.mix(eye, 1, forward, along)
    local aside = (p[1] - l[1]) ^ 2 + (p[2] - l[2]) ^ 2
    return aside < (half * 0.45 + along * 0.02) ^ 2 and p[3] > l[3] - half * 1.1 and p[3] < l[3] + half * 1.25
end

local function place_tag(tag, pawn)
    -- use the smoothed figure, not the raw pawn position
    local l, at = pawn.ShadowCaster:K2_GetComponentLocation(), {}
    local above = { X = l.X, Y = l.Y, Z = l.Z + pawn.CapsuleComponent:GetScaledCapsuleHalfHeight() * 2.05 }
    local layout = find("/Script/UMG.Default__WidgetLayoutLibrary")
    if layout:ProjectWorldLocationToWidgetPosition(local_pc(), above, at, false) then
        tag.slot:SetPosition({ X = at.X, Y = math.max(at.Y, 60.0) })
    end
end

-- True during films and scenes, when the player has no control.
local function in_a_scene()
    local pc = local_pc()
    local pawn = game.pawn_of(pc)
    if screen.film then
        return true
    end
    return pawn ~= nil
        and not S.local_dead
        and (not pawn.bCanMove or core.address(pc:GetViewTarget()) ~= pawn:GetAddress())
end

local function update_names(now, dt)
    local camera = game.camera()
    if not camera then
        return
    end
    local look = now > next_look
    if look then
        next_look = now + 0.15
        scene = in_a_scene()
    end
    if not names or look and not is_shown(names) then
        names, tags = new_layer(5), {}
        show_layer(names)
    end
    local eye, forward = V.of(camera:GetCameraLocation()), (V.axes(camera:GetCameraRotation()))
    local here = {}
    for _, p in ipairs(players()) do
        if p.pawn and not p.pawn:IsLocallyControlled() then
            local tag = tag_of(p)
            here[p.id] = true
            if look then
                tag.wanted = not scene
                    and S.viewed ~= p.pawn
                    and not S.dead[p.id]
                    and is_looked_at(eye, forward, p.pawn)
                    and local_pc():LineOfSightTo(p.pawn, { X = 0.0, Y = 0.0, Z = 0.0 }, false)
                if tag.wanted and not tag.named then
                    tag.named = true
                    tag.text:SetText(FText(p.ps:GetPlayerName():ToString()))
                end
            end
            local alpha = math.max(0, math.min(1, tag.alpha + (tag.wanted and 6 or -4) * dt))
            if alpha ~= tag.alpha then
                tag.alpha = alpha
                tag.text:SetRenderOpacity(alpha)
            end
            if alpha > 0 then
                place_tag(tag, p.pawn)
            end
        end
    end
    for id, tag in pairs(tags) do
        if not here[id] and tag.alpha > 0 then
            tag.alpha, tag.wanted = 0, false
            tag.text:SetRenderOpacity(0.0)
        end
    end
end

-- Every frame -----------------------------------------------------------------

function screen.tick(now)
    local dt = math.min(now - last_tick, 0.1)
    last_tick = now
    try("black screen", update_blackout, now)
    try("film cover", update_film_cover)
    try("prompts", update_prompts, now, dt)
    if S.net ~= SOLO and not S.travelling then
        try("names", update_names, now, dt)
    end
end

core.on_new_world(function()
    prompts, lines, blackout, names, tags, held_black = nil, {}, nil, nil, {}, false
    next_check = 0
end)

-- The shooter framework puts a name, a health bar and a marker above every teammate. Hiding the component isn't enough,
-- because the framework shows it again whenever a menu or film closes, so it is destroyed one frame later (it is still
-- initializing here). The game does the same when a teammate dies.
hooks.after(
    "/Game/Blueprints/UI/World/BP_PlayerHudInfoWidgetComponent.BP_PlayerHudInfoWidgetComponent_C:ReceiveBeginPlay",
    "hidden overhead bars",
    function(context)
        local bar = context:get()
        bar:SetVisibility(false, false)
        ExecuteInGameThreadAfterFrames(1, function()
            try("overhead bar", function()
                if valid(bar) then
                    bar:K2_DestroyComponent(bar)
                    log("removed an overhead bar")
                end
            end)
        end)
    end,
    true
)

return screen
