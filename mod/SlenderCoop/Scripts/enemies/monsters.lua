-- Charlie's variants and the tentacles. The game runs their attacks on every machine and always against "player 0", so
-- touching one player hit everybody. Here every machine only handles its own player.

local core = require("core")
local game = require("engine.game")
local chapters = require("story.chapters")
local hooks = require("engine.hooks")
local messages = require("engine.messages")
local victims = require("enemies.victims")

local native, N, log, try, S, HOST, CLIENT = core.native, core.N, core.log, core.try, core.S, core.HOST, core.CLIENT
local clock, valid, address, short_name, prop = core.clock, core.valid, core.address, core.short_name, core.prop
local local_pc, pawn_of = game.local_pc, game.pawn_of

local monsters = {
    on_kill = function() end, -- set by players/deaths.lua
}

local PERSONAL = 2 -- zone kind, see coop.c
local active = {} -- monsters currently in the level
local logged = {} -- address -> true, already logged

local function find_monsters()
    active = {}
    for _, class in ipairs(chapters.monsters[game.map_name()] or {}) do
        for _, monster in ipairs(FindAllOf(class) or {}) do
            if valid(monster) then
                active[#active + 1] = monster
                if not logged[address(monster)] and class ~= "BP_Tentacle_C" then
                    log("%s is here, everyone only meets it for themselves", short_name(monster))
                end
                logged[address(monster)] = true
            end
        end
    end
end

local function is_listed(monster)
    local name = short_name(monster:GetClass())
    for _, class in ipairs(chapters.monsters[game.map_name()] or {}) do
        if class == name then
            return true
        end
    end
    return false
end

-- Registers them with the native helper. Has to be repeated whenever story/zones.lua resets all zones.
function monsters.register()
    for _, monster in ipairs(active) do
        if valid(monster) then
            native(N.ZONE, PERSONAL, address(monster))
        end
    end
end

-- Water monster ---------------------------------------------------------------

-- It sends "player 0" back to the start of the water. It is only active on the host, so the host works out who was
-- caught, and that client then plays the attack for its own player.
local WATER_MONSTER = "BP_WaterMonster_C"
local RUN = "/Game/Art/Characters/Slender/Charlie/Animations/charlie_Run_Forward_Sound.charlie_Run_Forward_Sound"
local foreign_scare_until = 0 -- until then, scare images on this screen belong to a teammate's attack

local function on_water_attack(monster)
    if S.net ~= HOST then
        return
    end
    local nearest, best = nil, math.huge
    for _, c in ipairs(game.controllers()) do
        local d = c.pawn and not S.dead[c.id] and game.distance_squared(game.location(monster), game.location(c.pawn))
            or best
        if d < best then
            nearest, best = c, d
        end
    end
    if not nearest then
        return
    end
    log("the monster in the water has caught player %d", nearest.id)
    victims.set(monster, nearest.pawn, 1.5)
    if not nearest.is_local then
        foreign_scare_until = clock() + 1
        messages.to_client(nearest.pc, "splash|")
    end
end

messages.from_host.splash = function()
    local monster, back = FindFirstOf(WATER_MONSTER), game.find_tagged("startoverwater")
    if valid(monster) and back and pawn_of(local_pc()) then
        monster.StartOverPoint, monster.bIsActive = back, true
        monster:Attack()
        monster.bIsActive = false
    end
end

-- Host: half a second after an attack the game kills "player 0". That has to be the local player, no matter whom the
-- monster was chasing.
hooks.after("/Game/Blueprints/AI/Classes/Charlie/BP_Charlie.BP_Charlie_C:Attack", "Charlie's attack", function(context)
    local me, monster = pawn_of(local_pc()), context:get()
    if short_name(monster:GetClass()) == WATER_MONSTER then
        on_water_attack(monster)
    end
    if not is_listed(monster) then
        return
    end
    log("%s attacks the player at this PC", short_name(monster))
    if S.net == HOST and me then
        victims.set(monster, me, 1.5)
    end
end)

-- Scare images ----------------------------------------------------------------

local IMAGE_SECONDS = 1.0 -- seconds; the game shows them for 0.25
local shown_since = {} -- name -> when it was first seen, or false once removed

-- The images are removed by the monster that spawned them, which may already be gone. In single-player the level
-- restarts at that point.
local function clear_scare_images(now)
    for _, widget in ipairs(FindAllOf("W_CharlieImages_C") or {}) do
        local name = short_name(widget)
        if valid(widget) and shown_since[name] == nil then
            shown_since[name] = now
        end
        local max_age = now < foreign_scare_until and 0 or IMAGE_SECONDS
        if valid(widget) and shown_since[name] and now - shown_since[name] >= max_age then
            shown_since[name] = false
            widget:RemoveFromParent()
            log("removed the images of a scare")
        end
    end
end

-- Tentacle grab ---------------------------------------------------------------

-- In The Arrival a grab holds the player for six seconds and then fades the screen to black. Death only follows from
-- the loss of sanity, which only works for the local player. A teammate's grab also runs on this machine: it shows the
-- tentacles as a dark box behind them and fades our screen as well.
local GRAB_SECONDS = 5.5 -- seconds; just before the fade to black
local GRAB_FUNCTION =
    "/Game/Blueprints/Gameplay/PlayerClasses/BP_ProjectXCharacter_Survivor_%s.BP_ProjectXCharacter_Survivor_%s_C:TentacleGrab"
local DEADLY_MAP = "Level05_TheArrival" -- in Memories the grab is the regular ending

local fade_pending = false -- the local player was grabbed, the screen may turn black
local new_grabs = {} -- new grabs: { pawn, own }
local dies_at = {} -- host: player id -> time of death

local function process_grabs()
    local list = new_grabs
    new_grabs = {}
    for _, g in ipairs(list) do
        if valid(g.pawn) then
            if g.own then
                fade_pending = game.map_name() == DEADLY_MAP
            else
                core.find("/Script/ProjectX.Default__Interpolator"):ClearInterpolatorsForObject(g.pawn)
                for _, name in ipairs({ "TentacleMonster", "TentacleMonster1" }) do
                    local tentacles = prop(g.pawn, name)
                    if valid(tentacles) then
                        tentacles:SetVisibility(false, false)
                    end
                end
            end
        end
    end
end

local function schedule_death(id)
    if S.net == HOST and game.map_name() == DEADLY_MAP and not dies_at[id] and not S.dead[id] then
        dies_at[id] = clock() + GRAB_SECONDS
        log("the tentacles hold player %d", id)
    end
end

for _, map in ipairs({ "Level05_TheArrival", "Level07_Memories" }) do
    hooks.after(GRAB_FUNCTION:format(map, map), "grip of the tentacles", function(context)
        local pawn = context:get()
        local own = address(pawn) == address(pawn_of(local_pc()))
        new_grabs[#new_grabs + 1] = { pawn = pawn, own = own }
        for _, p in ipairs(game.players()) do
            if address(p.pawn) == address(pawn) then
                schedule_death(p.id)
            end
        end
        if own and S.net == CLIENT then
            messages.to_host("gripped|")
        end
    end)
end

messages.from_client.gripped = function(_, player_state)
    local c = game.controller_of(player_state)
    if c then
        schedule_death(c.id)
    end
end

local function finish_grabs(now)
    for _, c in ipairs(next(dies_at) and game.controllers() or {}) do
        if dies_at[c.id] and now > dies_at[c.id] then
            dies_at[c.id] = nil
            monsters.on_kill(c)
        end
    end
end

-- Clears the game's fade to black, which would also cover the spectator view.
function monsters.clear_fade()
    if fade_pending then
        fade_pending = false
        core.find("/Script/ProjectX.Default__ProjectXGameViewportClient"):GetViewportClient(game.world()):ClearFade()
    end
end

-- Clients: movement animations ------------------------------------------------

local MIN_SPEED = 30 -- units per second
local ANIMATED = { BP_CharlieField_C = true, BP_Charlie_Cellar_C = true } -- flag only set on the host

local function animate(monster)
    if not ANIMATED[short_name(monster:GetClass())] then
        return
    end
    local v, animation = monster:GetVelocity(), monster.Mesh:GetAnimInstance()
    if valid(animation) then
        animation.Moving = v.X * v.X + v.Y * v.Y > MIN_SPEED * MIN_SPEED
    end
end

local water_monster_runs = false

local function animate_water_monster()
    local monster = FindFirstOf(WATER_MONSTER)
    if not valid(monster) then
        return
    end
    local v = monster:GetVelocity()
    local runs = v.X * v.X + v.Y * v.Y > MIN_SPEED * MIN_SPEED
    if runs ~= water_monster_runs then
        water_monster_runs = runs
        if runs then
            monster.Mesh:PlayAnimation(core.load(RUN), true)
        else
            monster.Mesh:Stop()
        end
    end
end

-- Ten times a second.
function monsters.fast_tick(now)
    try("grip of the tentacles", process_grabs)
    if now < foreign_scare_until then
        try("pictures of a scare", clear_scare_images, now)
    end
    if S.net ~= CLIENT then
        try("end of a grip", finish_grabs, now)
        return
    end
    for _, monster in ipairs(active) do
        if valid(monster) then
            try("a monster's legs", animate, monster)
        end
    end
    if game.map_name() == "Level10" then
        try("a monster's legs", animate_water_monster)
    end
end

-- Twice a second.
function monsters.tick(now)
    if not chapters.monsters[game.map_name()] then
        return
    end
    find_monsters()
    monsters.register()
    try("pictures of a scare", clear_scare_images, now)
end

core.on_new_world(function()
    active, logged, shown_since, new_grabs, dies_at = {}, {}, {}, {}, {}
    fade_pending, water_monster_runs, foreign_scare_until = false, false, 0
end)

return monsters
