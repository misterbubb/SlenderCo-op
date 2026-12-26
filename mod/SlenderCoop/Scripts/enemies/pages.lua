-- Optional harder rules for the page chapters (The Eight Pages and Genesis), which are a lot easier with more players.
-- Selected in the lobby settings:
-- - Slender Man switches between players, and his timer runs faster with every living player.
-- - Dying costs pages: some of the dead player's pages go back to where they were.

local core = require("core")
local game = require("engine.game")
local chapters = require("story.chapters")
local items = require("story.items")
local messages = require("engine.messages")
local screen = require("ui.screen")

local log, try, cfg, S, HOST = core.log, core.try, core.cfg, core.S, core.HOST
local clock, valid, address, short_name, game_library =
    core.clock, core.valid, core.address, core.short_name, core.game_library
local players, location, distance_squared = game.players, game.location, game.distance_squared

local pages = {}

pages.RULES = { "normal", "hard", "nightmare" }

-- stay: min and max seconds before he switches targets
-- clock: extra speed of his timer per additional living player (0.5 = +50%), capped at FASTEST
-- walk: walking speed multiplier
-- lost: pages lost per death
local HARDER = {
    hard = { title = "Hard", stay = { 10, 25 }, clock = 0.5, walk = 1.15, lost = 1 },
    nightmare = { title = "Nightmare", stay = { 6, 15 }, clock = 1.0, walk = 1.3, lost = 2 },
}
local FASTEST = 3
local CLOSE = 3000 -- distance at which the game stops teleporting him and lets him walk
local AUTHORITY = 3 -- ROLE_Authority

local map = nil
local chapter = nil -- entry in chapters.pages, or nil
local entered_at = 0
local announced = false

local function rules()
    return S.net == HOST and chapter and HARDER[cfg.rules] or nil
end

local function score()
    local library = game_library()
    if not valid(library) then
        return 0, math.huge
    end
    return library:GetScore(game.world()), library:GetMaxScore(game.world())
end

-- True once all pages are found in a chapter that ends with Slender Man catching everyone. Being caught is a win from
-- then on.
function pages.is_ending()
    if not chapter or not chapter.ends_when_caught then
        return false
    end
    local found, all = score()
    return all > 0 and found >= all
end

-- Hunting everyone ------------------------------------------------------------

local since = {} -- controller address -> when he picked the current target
local last_hunted = {} -- pawn address -> when he last gave up on this player

-- Returns the next target, or nil to keep the current one, and whether the harder rules are active. Used by
-- enemies/targeting.lua.
function pages.next_target(key, enemy, target, list)
    local r = rules()
    if not r then
        return nil, false
    end
    local now = clock()
    if not target then
        since[key] = nil -- current target is dead
        return nil, true
    end
    since[key] = since[key] or now
    if #list < 2 or now - since[key] < r.stay[1] or target:IsCaught() then
        return nil, true
    end
    -- don't switch while he is about to catch someone
    local chasing = distance_squared(location(enemy), location(target)) < CLOSE * CLOSE
    if chasing and now - since[key] < r.stay[2] then
        return nil, true
    end
    last_hunted[address(target)] = now
    local best, longest = nil, -1
    for _, p in ipairs(list) do
        if address(p) ~= address(target) then
            local waited = now - (last_hunted[address(p)] or entered_at) + math.random()
            if waited > longest then
                best, longest = p, waited
            end
        end
    end
    since[key] = now
    return best, true
end

local ticked = {} -- controller address -> last update
local owed = {} -- controller address -> fraction of a timer tick still owed
local walk = {} -- controller address -> speed we set last

-- Host: twice a second for each Slender Man.
function pages.update_speed(controller, enemy, alive, now)
    local r = rules()
    if not r then
        return
    end
    local key, faster = address(controller), math.min(1 + r.clock * (alive - 1), FASTEST)
    -- The game calls IncrementTeleportTime once a second, and everything he does by timer depends on it. Add the extra
    -- ticks.
    owed[key] = (owed[key] or 0) + math.min(now - (ticked[key] or now), 2) * (faster - 1)
    ticked[key] = now
    while owed[key] >= 1 do
        owed[key] = owed[key] - 1
        controller:IncrementTeleportTime()
    end
    local movement = enemy.CharacterMovement
    local speed = movement.MaxWalkSpeed
    if speed ~= walk[key] then
        -- the game resets the speed with every page
        movement.MaxWalkSpeed = speed * r.walk
        walk[key] = movement.MaxWalkSpeed
        log(
            "%s walks at %.0f instead of %.0f, his clock runs %.1f times as fast",
            short_name(enemy),
            walk[key],
            speed,
            faster
        )
    end
end

-- Losing pages ----------------------------------------------------------------

local WAIT, LONGEST_WAIT = 3, 12 -- seconds until the game has placed the pages
local remaining = nil -- pages still in the woods: { actor, class, place, look, worth }
local found = {} -- collected pages, oldest first: same fields without actor, plus { who }
local scores = {} -- player id -> last known score

local function plain(v)
    return { X = v.X, Y = v.Y, Z = v.Z, W = v.W }
end

-- Index of the drawing on this page.
local function drawing_of(page)
    local material = page.Mesh:GetMaterial(0)
    for i = 1, #page.PossibleMaterials do
        if address(page.PossibleMaterials[i]) == address(material) then
            return i - 1
        end
    end
    return 0
end

local function find_pages(now)
    local _, all = score()
    local list = {}
    for _, page in ipairs(FindAllOf(chapter.class) or {}) do
        if valid(page) and not page.bHidden and page:GetLocalRole() == AUTHORITY then
            local at = page:GetTransform()
            list[#list + 1] = {
                actor = page,
                class = page:GetClass(),
                place = {
                    Rotation = plain(at.Rotation),
                    Translation = plain(at.Translation),
                    Scale3D = plain(at.Scale3D),
                },
                look = drawing_of(page),
                worth = page.ScoreGainedOnPickUp,
            }
        end
    end
    if #list == all or now - entered_at > LONGEST_WAIT then
        remaining = list
        log("%d pages in the woods, %.0f to find", #list, all)
    end
end

local function find_scorer()
    local who = nil
    for _, p in ipairs(players()) do
        if p.ps.Score > (scores[p.id] or 0) then
            who = p.id
        end
        scores[p.id] = p.ps.Score
    end
    return who
end

local picked = {} -- picked up, but not yet matched to a player's score

local function watch_pages()
    for i = #remaining, 1, -1 do
        local page = remaining[i]
        if not valid(page.actor) or page.actor.bHidden then
            table.remove(remaining, i)
            page.actor = nil
            picked[#picked + 1] = page
        end
    end
    local who = find_scorer()
    if who then
        for _, page in ipairs(picked) do
            page.who = who
            found[#found + 1] = page
            log("player %d has found a page, %d left", who, #remaining)
        end
        picked = {}
    end
end

-- Drawings are assigned locally on every machine, so this has to be repeated for a page that comes back.
local function draw(x, y, look)
    for _, page in ipairs(chapter and FindAllOf(chapter.class) or {}) do
        if valid(page) and not page.bHidden then
            local l = location(page)
            if math.abs(l.X - x) < 50 and math.abs(l.Y - y) < 50 then
                page:SetMaterialIndex(look)
            end
        end
    end
end

local pending_drawings = {} -- { at, x, y, look }

local function draw_later(x, y, look)
    pending_drawings[#pending_drawings + 1] = { at = clock() + 1.5, x = x, y = y, look = look }
end

messages.from_host.page = function(rest)
    local x, y, look = rest:match("^(-?%d+)|(-?%d+)|(%d+)$")
    if x then
        draw_later(tonumber(x), tonumber(y), math.tointeger(tonumber(look)))
    end
end

local function put_back(page)
    local statics = core.find("/Script/Engine.Default__GameplayStatics")
    local actor = statics:BeginDeferredActorSpawnFromClass(game.world(), page.class, page.place, 1, nil, 0)
    actor.ScoreGainedOnPickUp = page.worth
    statics:FinishSpawningActor(actor, page.place, 0)
    page.actor, page.who = actor, nil
    remaining[#remaining + 1] = page
    local at = location(actor)
    log("a page is back at (%.0f,%.0f,%.0f), worth %s", at.X, at.Y, at.Z, tostring(actor.ScoreGainedOnPickUp))
    draw_later(at.X, at.Y, page.look)
    messages.to_all_clients(string.format("page|%.0f|%.0f|%d", at.X, at.Y, page.look))
end

local LOST_TEXT = { "A page is back in the woods", "Two pages are back in the woods" }

-- Host: a player died while others are still alive.
function pages.on_death(id)
    local r = rules()
    if not r or not remaining or pages.is_ending() then
        return
    end
    local own, state = {}, nil
    for i, page in ipairs(found) do
        if page.who == id then
            own[#own + 1] = i
        end
    end
    for _, p in ipairs(players()) do
        if p.id == id then
            state = p.ps
        end
    end
    local count = state and math.min(r.lost, #own, math.floor(state.Score)) or 0
    if count < 1 then
        log("player %d had no page to lose", id)
        return
    end
    local before, worth = score(), 0
    for n = 1, count do
        -- latest pages first; going backwards keeps the other indices valid
        local page = table.remove(found, own[#own - n + 1])
        put_back(page)
        worth = worth + math.max(page.worth, 1)
    end
    state:SetScore(math.max(state.Score - worth, 0))
    scores[id] = state.Score
    items.share()
    log("player %d loses %d page(s), the team has %.0f instead of %.0f", id, count, score(), before)
    screen.status(LOST_TEXT[count])
    messages.to_all_clients("say|" .. LOST_TEXT[count])
end

-- Tick ------------------------------------------------------------------------

local ANNOUNCE = 10 -- seconds; gives everyone time to load

local function announce(r)
    local text = r.title .. ": he hunts everyone, and dying costs pages"
    screen.status(text)
    messages.to_all_clients("say|" .. text)
end

-- Twice a second.
function pages.tick(now)
    for i = #pending_drawings, 1, -1 do
        local page = pending_drawings[i]
        if now > page.at then
            table.remove(pending_drawings, i)
            try("draw a page", draw, page.x, page.y, page.look)
        end
    end
    if S.travelling then
        return
    end
    local name = game.map_name()
    if name ~= map then
        map, chapter, entered_at, announced = name, chapters.pages[name], now, false
        if chapter then
            log("collecting pages, the rules are %s", S.net == HOST and cfg.rules or "the host's")
        end
    end
    local r = rules()
    if not r then
        return
    end
    if not announced and now - entered_at > ANNOUNCE then
        announced = true
        announce(r)
    end
    if remaining then
        try("pages", watch_pages)
    elseif now - entered_at > WAIT then
        try("look for pages", find_pages, now)
    end
end

core.on_new_world(function()
    map, chapter, remaining = nil, nil, nil
    found, scores, picked, pending_drawings = {}, {}, {}, {}
    since, last_hunted, ticked, owed, walk = {}, {}, {}, {}, {}
end)

return pages
