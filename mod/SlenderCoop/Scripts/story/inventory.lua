-- Shared pickups, and what happens to the items and the score of players who die or leave.

local core = require("core")
local game = require("engine.game")
local state = require("story.state")

local log, S, valid, short_name = core.log, core.S, core.valid, core.short_name
local world, players, local_pc = game.world, game.players, game.local_pc

local inventory = {}

-- Host: twice a second.
function inventory.share_pickups()
    local living = game.living_pawns()
    for _, path in ipairs(state.chapter.pickups or {}) do
        local class = core.find(path)
        local found, without = false, {}
        for _, pawn in ipairs(valid(class) and living or {}) do
            if pawn.InventorySystem:HasItem(class) then
                found = true
            else
                without[#without + 1] = pawn
            end
        end
        for _, pawn in ipairs(found and without or {}) do
            pawn.InventorySystem:Create(class:GetCDO(), 1)
            log("%s for player %s too", short_name(class), tostring(state.player_id(pawn)))
        end
    end
    if state.chapter.flashlight then
        local found, without = false, {}
        for _, pawn in ipairs(living) do
            if state.flashlight_of(pawn) then
                found = true
            else
                without[#without + 1] = pawn
            end
        end
        for _, pawn in ipairs(found and without or {}) do
            pawn:EquipFlashlight()
            log("a flashlight for player %s too", tostring(state.player_id(pawn)))
        end
    end
end

-- Items and score of players who die or leave ---------------------------------

local carried = {} -- player id -> { [class path] = count }
local crew = {} -- player id -> { seen }
local team_score = 0

-- Host: there are exactly as many gas cans as generators, so hand over those of dead or missing players.
local function hand_over_supplies(present)
    for _, path in ipairs(state.chapter.supplies or {}) do
        local class = core.find(path)
        local heir = nil
        for _, p in ipairs(valid(class) and players() or {}) do
            if p.pawn and not S.dead[p.id] then
                heir = heir or p
                carried[p.id] = carried[p.id] or {}
                local count = p.pawn.InventorySystem:GetItemCountForClass(class)
                if count ~= (carried[p.id][path] or 0) then
                    log("player %d carries %d x %s", p.id, count, short_name(class))
                    carried[p.id][path] = count
                end
            end
        end
        for id, bag in pairs(heir and carried or {}) do
            local count = bag[path] or 0
            if count > 0 and (S.dead[id] or not present[id]) then
                bag[path] = 0
                heir.pawn.InventorySystem:Create(class:GetCDO(), count)
                log("player %d takes over %d x %s of player %d", heir.id, count, short_name(class), id)
            end
        end
    end
end

-- Host: pages and generators count per player, so a player who leaves would take their score along. Keep it with the
-- host, and don't count it twice if the player comes back and the engine restores their score.
local GONE_AFTER = 1.5 -- seconds

local function keep_score(present, now)
    local library = core.find("/Script/ProjectX.Default__ProjectXGameplayStatics")
    local pc = local_pc()
    local mine = pc and pc.PlayerState
    if not valid(library) or not valid(mine) then
        return
    end
    local total = library:GetScore(world())
    for id, p in pairs(present) do
        if not crew[id] then
            local score = p.ps.Score
            if score > 0 and next(crew) and total > team_score then
                mine:SetScore(mine.Score - math.min(score, total - team_score))
                log("player %d came back with a score of %.0f, it is not counted twice", id, score)
            end
            crew[id] = {}
        end
        crew[id].seen = now
    end
    local someone_missing = false
    for id, member in pairs(crew) do
        if not present[id] then
            someone_missing = true
            if now - member.seen > GONE_AFTER then
                crew[id] = nil
                if total < team_score then
                    log("player %d left with a score of %.0f, the host keeps it", id, team_score - total)
                    mine:SetScore(mine.Score + team_score - total)
                end
                total = library:GetScore(world())
                someone_missing = false
            end
        end
    end
    if not someone_missing then
        team_score = total
    end
end

-- Host: some chapters only check the score of the host's player, so move everyone's score there. The team total stays
-- the same.
local function move_score_to_host(present)
    local mine = present[state.my_id()]
    for id, p in pairs(mine and present or {}) do
        local score = p.ps.Score
        if id ~= mine.id and score > 0 then
            p.ps:SetScore(0.0)
            mine.ps:SetScore(mine.ps.Score + score)
            log("%.0f thing(s) closed by player %d count for the host", score, id)
        end
    end
end

-- Host: twice a second.
function inventory.keep_belongings(now)
    local present = {}
    for _, p in ipairs(players()) do
        present[p.id] = p
    end
    hand_over_supplies(present)
    if state.chapter.counts_for_host then
        move_score_to_host(present)
    end
    keep_score(present, now)
end

core.on_new_world(function()
    carried, crew, team_score = {}, {}, 0
end)

return inventory
