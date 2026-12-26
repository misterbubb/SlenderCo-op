-- Player deaths, the team wipe and restart, and winning Genesis.

local core = require("core")
local game = require("engine.game")
local messages = require("engine.messages")
local screen = require("ui.screen")
local travel = require("session.travel")
local death_scene = require("players.death_scene")
local spectator = require("players.spectator")
local targeting = require("enemies.targeting")
local pages = require("enemies.pages")
local lobby = require("session.lobby")
local kate = require("enemies.kate")
local monsters = require("enemies.monsters")

local native, N, log, try, cfg, S, HOST = core.native, core.N, core.log, core.try, core.cfg, core.S, core.HOST
local clock, valid, address, full_name = core.clock, core.valid, core.address, core.full_name
local local_pc, pawn_of, players, controllers, controller_of, location, distance_squared =
    game.local_pc,
    game.pawn_of,
    game.players,
    game.controllers,
    game.controller_of,
    game.location,
    game.distance_squared
local go_black = screen.go_black

local deaths = {}

local wipe_at = nil
local won_at = nil -- chapter won: time to return to the menu
local complete_since = nil -- when the last page was found

-- Local player ----------------------------------------------------------------

local function begin_spectating(with_scene)
    if S.local_dead then
        return
    end
    S.local_dead = true
    local pc = local_pc()
    local mine = address(pc and pc.PlayerState)
    for _, p in ipairs(players()) do
        if address(p.ps) == mine then
            S.dead[p.id] = true
        end
    end
    targeting.reset_catch_gates()
    if with_scene then
        try("death scene", death_scene.play)
    end
    spectator.start()
    try("no more black", monsters.clear_fade)
end

-- Host ------------------------------------------------------------------------

local had_body = {} -- player id -> when they last had a pawn
local notified_caught = {} -- player id -> client was told about being caught
local out_of_sanity = {} -- player id -> since when
local has_own_ending = {} -- player id -> chapter has its own ending for losing all sanity

local function check_wipe(id)
    if wipe_at or won_at or S.travelling then
        return
    end
    local total, dead = 0, 0
    for _, c in ipairs(controllers()) do
        total = total + 1
        if S.dead[c.id] then
            dead = dead + 1
        end
    end
    log("deaths: %d of %d", dead, total)
    if total > 0 and dead >= total then
        wipe_at = clock() + cfg.wipe_delay_seconds
        messages.to_all_clients("wipe")
        go_black("Everyone was caught", "Restarting the chapter", 1.0)
    else
        pages.on_death(id)
    end
end

local function kill(c, why, with_scene)
    S.dead[c.id] = true
    log("player %d died: %s", c.id, why)
    messages.to_all_clients("died|" .. c.id)
    if c.is_local then
        begin_spectating(with_scene)
    else
        messages.to_client(c.pc, "youdied|" .. (with_scene and 1 or 0))
    end
    if c.pawn then
        native(N.CLEAR_REDIRECTS)
        if S.viewed == c.pawn then
            spectator.stop()
        end
        c.pawn:K2_DestroyActor()
    end
    targeting.reset_catch_gates()
end

-- Genesis ends with Slender Man catching the player who has all pages. That counts as a win for everyone.
local WON = "Every page was found"

local function win()
    log("the chapter is won")
    won_at = clock() + cfg.wipe_delay_seconds
    for _, c in ipairs(controllers()) do
        if not S.dead[c.id] then
            kill(c, "the end of the chapter", true)
        end
    end
    messages.to_all_clients("won")
    go_black(WON, "Back to the menu", 1.0)
end

function deaths.mark(c, why, with_scene)
    if S.dead[c.id] or won_at then
        return
    elseif pages.is_ending() then
        log("player %d: %s, with all pages found", c.id, why)
        win()
        return
    end
    kill(c, why, with_scene)
    check_wipe(c.id)
end

function kate.on_kill(c)
    if not S.dead[c.id] and c.pawn and valid(c.pawn) then
        deaths.mark(c, "killed by Kate")
    end
end

function monsters.on_kill(c)
    deaths.mark(c, "taken by the tentacles", true)
end

-- The ending only triggers for the host's own player. If they are already dead it would never happen, so force it after
-- a while.
local ENDING_TIMEOUT = 15 -- seconds; the game itself takes 3 to 5, plus the scene

local function check_ending()
    if won_at or S.travelling or not pages.is_ending() then
        complete_since = nil
        return
    end
    complete_since = complete_since or clock()
    if clock() - complete_since > ENDING_TIMEOUT then
        log("all pages are found, but nobody was taken")
        win()
    end
end

-- The game ends the run at zero sanity, but only checks the local player.
local function check_sanity(c)
    if c.pawn.Sanity > 0 then
        out_of_sanity[c.id] = nil
        return
    end
    out_of_sanity[c.id] = out_of_sanity[c.id] or clock()
    local patience = c.is_local and 2 or 0.1 -- the game handles the local player itself
    if has_own_ending[c.id] or clock() - out_of_sanity[c.id] < patience then
        return
    end
    if c.pawn:ShouldGameOver() then
        deaths.mark(c, "no sanity left", true)
    else
        has_own_ending[c.id] = true
        log("player %d has no sanity left, this chapter has its own ending for that", c.id)
        if not c.is_local then
            c.pawn:CustomGameOver()
        end
    end
end

-- Losing the pawn for any reason counts as a death, and dead players stay dead until the restart.
local function watch_body(c)
    if S.dead[c.id] then
        if c.pawn then
            log("player %d was given a new body while dead, removing it", c.id)
            native(N.CLEAR_REDIRECTS)
            c.pawn:K2_DestroyActor()
        end
    elseif c.pawn then
        had_body[c.id] = clock()
        local caught = c.pawn:IsCaught()
        if caught and not notified_caught[c.id] and not c.is_local then
            messages.to_client(c.pc, "caught")
        end
        notified_caught[c.id] = caught or nil
        check_sanity(c)
    elseif had_body[c.id] and clock() - had_body[c.id] > 0.25 and not S.travelling then
        deaths.mark(c, "their body is gone")
    end
end

-- When a player disconnects, the pawn stays behind and keeps using the player's controller, which crashes the game as
-- soon as that is garbage collected. So remove abandoned pawns.
local last_pawns = {} -- player id -> { pawn, name, since }
local ABANDONED_AFTER = 0.5 -- seconds

local function remove_abandoned_pawns(present)
    local connected, in_use = {}, {}
    for _, c in ipairs(present) do
        connected[c.id], in_use[address(c.pawn)] = true, true
        if c.pawn then
            local b = last_pawns[c.id]
            if not b or b.pawn ~= c.pawn then
                last_pawns[c.id] = { pawn = c.pawn, name = full_name(c.pawn) }
            end
            last_pawns[c.id].since = nil
        end
    end
    for id, b in pairs(last_pawns) do
        if not connected[id] then
            b.since = b.since or clock()
            if clock() - b.since > ABANDONED_AFTER then
                last_pawns[id] = nil
                -- compare the name too, the address may have been reused
                if valid(b.pawn) and full_name(b.pawn) == b.name and not in_use[address(b.pawn)] then
                    log("player %d has left, removing their pawn", id)
                    native(N.CLEAR_REDIRECTS)
                    if S.viewed == b.pawn then
                        spectator.stop()
                    end
                    b.pawn:K2_DestroyActor()
                end
            end
        end
    end
end

-- Ten times a second.
function deaths.tick()
    if S.net ~= HOST then
        return
    end
    for _, c in ipairs(controllers()) do
        try("watch body", watch_body, c)
    end
    if not S.travelling then
        try("bodies left behind", remove_abandoned_pawns, controllers())
    end
    try("ending", check_ending)
    if wipe_at and clock() > wipe_at then
        wipe_at = nil
        travel.host_restart()
    end
    if won_at and clock() > won_at then
        won_at = math.huge
        lobby.leave_chapter(travel.level_address("LI_MainMenu_C"), 1, 1)
    end
end

messages.from_client.dead = function(_, player_state)
    local c = controller_of(player_state)
    if c then
        deaths.mark(c, "reported by the client")
    end
end

-- Client ----------------------------------------------------------------------

function deaths.report_own_death(with_scene)
    if S.local_dead then
        return
    end
    messages.to_host("dead")
    begin_spectating(with_scene)
end

messages.from_host.youdied = function(rest)
    begin_spectating(rest == "1")
end

messages.from_host.died = function(rest)
    S.dead[tonumber(rest) or -1] = true
    targeting.reset_catch_gates()
end

messages.from_host.wipe = function()
    go_black("Everyone was caught", "Waiting for the host to restart", 1.0)
end

messages.from_host.won = function()
    go_black(WON, "Back to the menu", 1.0)
end

-- The game only turns a caught player's view towards the enemy on the machine that detected the catch, i.e. the host.
messages.from_host.caught = function()
    local me = pawn_of(local_pc())
    if not me or me:IsCaught() then
        return
    end
    local catcher, best = nil, math.huge
    for _, enemy in ipairs(FindAllOf("BP_ProjectXAI_C") or {}) do
        if valid(enemy) and not enemy.bHidden then
            local d = distance_squared(location(enemy), location(me))
            if d < best then
                catcher, best = enemy, d
            end
        end
    end
    if catcher then
        me:SetCaught(catcher)
    end
end

core.on_new_world(function()
    wipe_at, won_at, complete_since = nil, nil, nil
    had_body, notified_caught, out_of_sanity, has_own_ending, last_pawns = {}, {}, {}, {}, {}
end)

return deaths
