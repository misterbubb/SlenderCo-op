-- Trigger zones and objects that need co-op rules: the native helper answers "is this the local player?" differently
-- for them.

local core = require("core")
local game = require("engine.game")
local monsters = require("enemies.monsters")
local chapters = require("story.chapters")

local native, N, log, try, S, HOST = core.native, core.N, core.log, core.try, core.S, core.HOST
local valid, prop, address, short_name = core.valid, core.prop, core.address, core.short_name

local zones = {}

local ZONE = { FORGET = 0, SHARED = 1, PERSONAL = 2, PRESS_FOR_YOURSELF = 3 } -- see coop.c
local next_update, updates = -100, 0
local switchable = {} -- { thing, zone }, see chapters.lua

-- Registers all zones with the native helper.
local function mark(now)
    if now < next_update then
        return
    end
    -- most of them exist from the start, so check less often later
    updates = updates + 1
    next_update = now + (updates < 4 and 3 or 20)
    native(N.ZONE, ZONE.FORGET, 0)
    switchable = {}
    for class, zone in pairs(chapters.with_a_zone) do
        for _, thing in ipairs(FindAllOf(class) or {}) do
            if valid(thing) and valid(prop(thing, zone)) then
                switchable[#switchable + 1] = { thing = thing, zone = zone }
            end
        end
    end
    for _, class in ipairs(chapters.shared_zones) do
        for _, zone in ipairs(FindAllOf(class) or {}) do
            native(N.ZONE, ZONE.SHARED, address(zone))
        end
    end
    for _, class in ipairs(chapters.personal_zones) do
        for _, zone in ipairs(FindAllOf(class) or {}) do
            native(N.ZONE, ZONE.PERSONAL, address(zone))
        end
    end
    monsters.register()
    -- letters and drawings: everyone reads their own, without opening them on other screens
    if S.net == HOST then
        for _, letter in ipairs(FindAllOf("CollectibleObject") or {}) do
            local button = valid(letter) and letter.InteractableComponent
            if valid(button) then
                native(N.ZONE, ZONE.PRESS_FOR_YOURSELF, address(button))
            end
        end
    end
end

-- Some objects switch off when any player leaves their zone. Switch them back on if another player is still inside.
local function keep_switched_on()
    for _, w in ipairs(switchable) do
        local zone = valid(w.thing) and prop(w.thing, w.zone)
        local button = valid(zone) and prop(w.thing, "InteractableComponent")
        if valid(button) and not button:IsActive() then
            for _, p in ipairs(game.players()) do
                -- after use the game disables the zone, so nothing overlaps it any more
                if p.pawn and not S.dead[p.id] and zone:IsOverlappingActor(p.pawn) then
                    button:SetActive(true, false)
                    log("%s stays switched on for player %d", short_name(w.thing), p.id)
                    break
                end
            end
        end
    end
end

-- Twice a second.
function zones.tick(now)
    try("zones", mark, now)
    native(N.OWN_PAWN, address(game.pawn_of(game.local_pc())))
    try("switches", keep_switched_on)
end

core.on_new_world(function()
    switchable, next_update, updates = {}, -100, 0
    native(N.ZONE, ZONE.FORGET, 0)
    native(N.OWN_PAWN, 0)
end)

return zones
