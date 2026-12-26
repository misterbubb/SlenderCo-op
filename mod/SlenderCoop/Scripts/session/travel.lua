-- Moves all players between chapters, and handles joining and rejoining a host.

local core = require("core")
local game = require("engine.game")
local messages = require("engine.messages")
local screen = require("ui.screen")
local progress = require("session.progress")
local steam = require("session.steam")

local native, N, log, try, S, SOLO, clock = core.native, core.N, core.log, core.try, core.S, core.SOLO, core.clock
local address, find = core.address, core.find
local world, game_instance, local_pc, controllers = game.world, game.game_instance, game.local_pc, game.controllers
local status, go_black = screen.status, screen.go_black

local travel = {}

local MAPS = {
    LI_Level01_C = "Level01_Prologue",
    LI_Level02_C = "Level02_TheEightPages",
    LI_Level03_C = "Level03_IntoTheAbyss",
    LI_Level04_C = "Level04_Flashback",
    LI_Level05_C = "Level05_TheArrival",
    LI_Level06_C = "Level06_Escape",
    LI_Level07_C = "Level07_Memories",
    LI_Level08_C = "Level08_Homestead",
    LI_Level09_C = "Level09_Genesis",
    LI_Level10_C = "Level10",
    LI_Level99_C = "Level99_Haunted",
}
local MENUS = { LI_MainMenu_C = true, LI_WelcomeScreen_C = true, LI_Level99Menu_C = true }

function travel.is_menu(level_class)
    return MENUS[level_class] == true
end

function travel.is_chapter(level_class)
    return MAPS[level_class] ~= nil
end

local function level_info(class)
    return core.load(string.format("/Game/Maps/Slender/LevelInfo/%s.%s", class:gsub("_C$", ""), class))
end

function travel.level_address(class)
    return address(level_info(class))
end

-- Pictures from the game's chapter selection.
local PICTURES = {
    LI_Level01_C = "prologue",
    LI_Level02_C = "eightpages",
    LI_Level03_C = "abyss",
    LI_Level04_C = "flashback",
    LI_Level05_C = "arrival",
    LI_Level06_C = "escape",
    LI_Level07_C = "memories",
    LI_Level08_C = "homestead",
    LI_Level09_C = "genesis",
    LI_Level10_C = "nightmare",
}

-- Returns a texture, or nil if the chapter has none.
function travel.chapter_picture(class)
    local name = PICTURES[class]
    return name
            and core.load(string.format("/Game/Art/Slender/LevelIcons/revealed/levelicon_%s.levelicon_%s", name, name))
        or nil
end

local names = {}

-- Localized chapter name.
function travel.chapter_name(class)
    if not names[class] then
        local name = try("chapter name", function()
            level_info(class) -- make sure it is loaded
            local defaults =
                find(string.format("/Game/Maps/Slender/LevelInfo/%s.Default__%s", class:gsub("_C$", ""), class))
            return defaults:GetMapHumanReadableNameText():ToString()
        end)
        names[class] = name and name ~= "" and name or MAPS[class]:gsub("^Level%d+_?", ""):gsub("(%l)(%u)", "%1 %2")
    end
    return names[class]
end

-- Class name for a level address reported by the native helper.
function travel.level_at(level_address)
    if level_address == 0 then
        return nil
    end
    -- second pass bypasses the cache of failed lookups
    for _, again in ipairs({ false, true }) do
        for _, set in ipairs({ MAPS, MENUS }) do
            for class in pairs(set) do
                local level =
                    find(string.format("/Game/Maps/Slender/LevelInfo/%s.%s", class:gsub("_C$", ""), class), again)
                if address(level) == level_address then
                    return class
                end
            end
        end
    end
    return nil
end
local level_at = travel.level_at

function travel.current_level()
    local gi = game_instance()
    return gi and address(gi:GetCurrentLevel()) or 0
end

-- Loads a level through the game's own function. With `listen`, other players can join.
function travel.load_level(level_address, absolute, completed, listen)
    local w = world()
    if not w then
        return
    end
    log(
        "loading %s, absolute=%d completed=%d open to others=%d",
        tostring(level_at(level_address)),
        absolute,
        completed,
        listen
    )
    native(N.LOAD_LEVEL, w:GetAddress(), level_address, absolute, completed, listen)
end

-- Returns to the main menu, like the pause menu does. `finished`: the chapter was completed.
function travel.to_menu(finished)
    S.armed, S.want_connected = false, false
    travel.load_level(travel.level_address("LI_MainMenu_C"), 0, finished and 1 or 0, 0)
end

local TRAVEL_TIMEOUT = 20
local travel_since = 0

-- Host: tells all clients to follow, then loads the level.
-- `restart`: reload the same chapter from its checkpoint
-- `on_their_way`: number of players who will join after loading
function travel.host_travel(level_address, absolute, completed, restart, on_their_way)
    if S.travelling then
        return
    end
    S.travelling, travel_since = true, clock()
    local class = level_at(level_address)
    local map = "/Game/Maps/Slender/" .. (MAPS[class] or MAPS.LI_Level01_C)
    local clients = 0
    local finished = completed == 1 and progress.number(level_at(travel.current_level())) or nil
    messages.to_all_clients("setup|" .. progress.describe(restart, finished))
    messages.to_all_clients("travel")
    for _, c in ipairs(controllers()) do
        if not c.is_local then
            clients = clients + 1
            try("ClientTravel", function()
                c.pc:ClientTravel(map, 2, false, { A = 0, B = 0, C = 0, D = 0 })
            end)
        end
    end
    S.expected_players = math.max(clients, on_their_way or 0) + 1
    steam.open_tunnel()
    log("host travels to %s, %d client(s) told to follow", tostring(class), clients)
    -- wait a few frames so the message gets out before the server shuts down
    ExecuteInGameThreadAfterFrames(clients > 0 and 4 or 1, function()
        try("travel", travel.load_level, level_address, absolute, completed, 1)
    end)
end

function travel.host_restart()
    local level = travel.current_level()
    if level ~= 0 then
        travel.host_travel(level, 1, 0, true)
    end
end

messages.from_host.setup = progress.apply

messages.from_host.travel = function()
    go_black("Loading", "Waiting for the host")
end

-- Joining ---------------------------------------------------------------------

local MAX_TRIES = 5
local PATIENCE = 40 -- seconds; the engine itself gives up after about 25 and returns to the main menu
local tries, retry_at, asked_at = 0, nil, 0
local expected = false -- we know there is a host, so a single failure is not final

local function connect()
    local pc = local_pc()
    if not pc then
        return
    end
    S.want_connected, S.joining = true, true
    tries, retry_at, asked_at = tries + 1, nil, clock()
    log("connecting to %s (try %d)", S.last_address, tries)
    local where = S.last_address
    if where:find("^steam%.") then
        where = steam.tunnel_to(where)
        if not where then
            travel.stop_joining()
            status("Steam is not answering")
            return
        end
    end
    pc:ClientTravel(where, 0, false, { A = 0, B = 0, C = 0, D = 0 })
end

-- `host_expected`: we come from a lobby, so there should be a host at this address.
function travel.join(where, host_expected)
    S.last_address, tries, expected = where, 0, host_expected == true
    connect()
end

function travel.stop_joining()
    S.want_connected, S.joining, retry_at = false, false, nil
end

function travel.connected()
    S.joining, tries, retry_at, expected = false, 0, nil, true
end

function travel.connection_lost()
    log("lost the host, will try to rejoin")
    retry_at = clock() + 3
end

local function not_reached()
    S.joining = false
    if expected and tries < MAX_TRIES then
        log("no answer")
        retry_at = clock() + 3
        return
    end
    log("nobody answers at %s", S.last_address)
    travel.stop_joining()
    status(expected and "Could not reach the host" or "Nobody answers at that address. Is the lobby open?")
end

function travel.tick(now)
    if S.travelling and now - travel_since > TRAVEL_TIMEOUT then
        S.travelling = false
        log("travel timed out")
    end
    if S.net ~= SOLO or not S.want_connected then
        return
    end
    if S.joining then
        if game.in_main_menu() and S.level_loaded_at > asked_at + 0.5 or now - asked_at > PATIENCE then
            not_reached()
        end
    elseif retry_at and now > retry_at then
        status("Trying to reach the host again")
        connect()
    end
end

return travel
