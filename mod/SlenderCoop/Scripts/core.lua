-- Shared foundation: the native helper, logging, settings, session state and a few helpers for Unreal objects.
local core = {}

core.VERSION = "1.0.0"

local SEPARATOR = package.config:sub(1, 1)
-- Windows needs backslashes here
local SCRIPT_DIR = debug.getinfo(1, "S").source:match("^@?(.*[\\/])"):gsub("/", SEPARATOR)
local MOD_DIR = SCRIPT_DIR .. ".." .. SEPARATOR

function core.path(...)
    return MOD_DIR .. table.concat({ ... }, SEPARATOR)
end

-- Native helper (see native/coop.c) -------------------------------------------

local native, load_error = package.loadlib(core.path("native", "coop_native.dll"), "coop")
core.native = native

-- Commands of the native helper. The numbers must match the OP_ enum in coop.c.
core.N = {
    INSTALL = 0, -- patch the game; returns 1 if every address matched
    MODE = 1, -- 0 single-player, 1 host, 2 client
    POLL = 2, -- next queued event, see core.EVENT
    LOAD_LEVEL = 3, -- load a chapter through the game's own function, optionally as a listen server
    CLEAR_REDIRECTS = 4, -- drop all "player 0" redirects
    REDIRECT = 5, -- make one enemy see a different player as "player 0"
    STATS = 6,
    FALLBACK_PLAYER = 8, -- stand-in for "player 0" while the local player is dead
    FRAME_FLAG = 9, -- read and set a Blueprint's hidden "do once" flag
    DROP_EFFECTS = 10, -- clear a dangling pointer to a screen effect
    FOCUSED = 11, -- is this game window in the foreground
    TEXT = 12, -- fetch the text of a TEXT event
    TEAM = 13, -- pawns that can't damage each other
    KEEP = 14, -- actors that Blueprints are not allowed to destroy
    LOADING = 16, -- minimum loading screen time in milliseconds
    CLIENT_CLOCK = 17, -- client timestamp of a player's last movement
    ZONE = 18, -- objects with special co-op rules, see story/zones.lua
    OWN_PAWN = 19, -- the local player's pawn
    FILM_GATE = 46, -- block films for this many milliseconds; returns how often the game asked for one
    FILM_WIDGET = 47, -- the film being shown; Escape turns into a skip vote
    MICROSECONDS = 48, -- high-resolution clock
    SOUNDS = 51, -- attenuation settings for teammates' sounds
    MATES = 52, -- pawns of the other players
    CO_OP_COUNTS = 53, -- counters for the log
    SWAP_POINTER = 54, -- replace a pointer if it holds the expected value; returns 1 on success
}
core.EVENT = { LEVEL = 1, RESTART = 2, GAME_OVER = 3, TEXT = 4, BACK = 5 }

local native_status, process_id = -999, 0
if native then
    native_status, process_id = native(core.N.INSTALL)
end
core.ready = native_status == 1

-- Logging (one file per game process) -----------------------------------------

local started = os.clock()
local log_file =
    io.open(core.path("logs", string.format("coop_%s_%d.log", os.date("%Y%m%d_%H%M%S"), process_id or 0)), "w")
local role = "solo"

-- Seconds since startup, as shown in the log.
function core.log_time()
    return os.clock() - started
end

function core.set_role(name)
    role = name
end

function core.log(format, ...)
    local ok, text = pcall(string.format, format, ...)
    local line = string.format(
        "[%8.2f][%s] %s",
        os.clock() - started,
        role,
        ok and text or (tostring(format) .. " <bad format>")
    )
    if log_file then
        log_file:write(line, "\n")
        log_file:flush()
    end
    print("[SlenderCoop] " .. line .. "\n")
end
local log = core.log

local error_counts = {}

-- Calls fn(...) and logs errors instead of raising them. Repeated errors are only logged now and then.
function core.try(what, fn, ...)
    local result = table.pack(pcall(fn, ...))
    if result[1] then
        return table.unpack(result, 2, result.n)
    end
    local message = tostring(result[2])
    local key = what .. message
    local count = (error_counts[key] or 0) + 1
    error_counts[key] = count
    if count <= 3 or count % 500 == 0 then
        log("ERROR #%d in %s: %s", count, what, message)
    end
    return nil
end

-- Settings --------------------------------------------------------------------

-- Defaults for anything missing from config.lua.
local DEFAULTS = {
    max_players = 4,
    wipe_delay_seconds = 4,
    loading_screen_seconds = 3,
    slender_retarget_seconds = 20,
    slender_isolation_weight = 1.0,
    auto_snapshot = true,
    everyone_votes = true, -- false = the host picks the chapter
    rules = "normal", -- "normal", "hard" or "nightmare", see targeting/pages.lua
    show_ping = true,
}
core.cfg = {}
core.menu_choices = {} -- set in the Multiplayer menu, overrides config.lua

function core.load_config()
    local ok, from_file = pcall(dofile, core.path("config.lua"))
    if not ok or type(from_file) ~= "table" then
        log("config.lua has an error, using the standard settings: %s", tostring(from_file))
        from_file = {}
    end
    for name, default in pairs(DEFAULTS) do
        local value = core.menu_choices[name]
        if value == nil then
            value = from_file[name]
        end
        if value == nil then
            value = default
        end
        core.cfg[name] = value
    end
end

-- Session state shared by all modules -----------------------------------------

core.SOLO, core.HOST, core.CLIENT = 0, 1, 2
core.S = {
    net = core.SOLO,
    armed = false, -- the next chapter is opened for co-op
    joining = false,
    want_connected = false, -- keep trying to (re)connect to last_address
    last_address = nil,
    lobby = nil, -- { count } while in a lobby
    travelling = false,
    expected_players = 1, -- host: number of players expected in this chapter
    level_loaded_at = 0,

    dead = {}, -- player id -> true
    local_dead = false,
    viewed = nil, -- pawn and id of the player being spectated
    viewed_id = nil,
    scene = nil, -- the death scene while it is playing
}

local on_new_world = {}

-- Runs fn whenever a level unloads, so modules can drop references into it.
function core.on_new_world(fn)
    on_new_world[#on_new_world + 1] = fn
end

function core.forget_world()
    local S = core.S
    S.dead, S.local_dead, S.viewed, S.viewed_id, S.scene, S.travelling = {}, false, nil, nil, nil, false
    for _, fn in ipairs(on_new_world) do
        core.try("forget world", fn)
    end
end

-- Unreal helpers --------------------------------------------------------------

function core.clock()
    return os.clock()
end

local function valid(object)
    if object == nil then
        return false
    end
    local ok, result = pcall(function()
        return object:IsValid()
    end)
    return ok and result == true
end
core.valid = valid

function core.address(object)
    return valid(object) and object:GetAddress() or 0
end

function core.full_name(object)
    return valid(object) and object:GetFullName() or "none"
end

function core.short_name(object)
    return valid(object) and (object:GetFullName():match("([^%.:/]+)$") or "?") or "none"
end

-- Reads a property that may not exist on this object.
function core.prop(object, name)
    local ok, value = pcall(function()
        return object[name]
    end)
    if ok then
        return value
    end
end

local found, missed, tails = {}, {}, {}
local MISS_SECONDS = 5 -- a failed lookup costs about 5 ms, so don't repeat it right away

-- UE4SS's IsValid() only checks that some object lives at that address. After garbage collection it can be a different
-- one, and passing it to the engine crashes the game, so compare the name as well.
local function still_the_same(object, path)
    tails[path] = tails[path] or path:match("([^%.:/]+)$"):lower()
    return valid(object) and object:GetFName():ToString():lower() == tails[path]
end

-- Finds an object by path. The result may be invalid if the game hasn't loaded it. Pass `now` to skip the cache of
-- failed lookups.
function core.find(path, now)
    local object = found[path]
    if object and not still_the_same(object, path) then
        object, found[path] = nil, nil
    end
    if not object and (now or os.clock() > (missed[path] or 0)) then
        object = StaticFindObject(path)
        found[path] = valid(object) and object or nil
        missed[path] = not found[path] and os.clock() + MISS_SECONDS or nil
    end
    return object
end

-- Returns the offsets of the named properties of a class or function. One pass for all of them, since level scripts
-- have thousands.
function core.property_offsets(struct, names)
    local wanted, found = {}, {}
    for _, name in ipairs(names) do
        wanted[name] = true
    end
    struct:ForEachProperty(function(property)
        local name = property:GetFName():ToString()
        if wanted[name] then
            found[name], wanted[name] = property:GetOffset_Internal(), nil
            if next(wanted) == nil then
                return true -- stops the iteration (returning false would raise an error in UE4SS)
            end
        end
    end)
    return found
end

-- Like core.find, but loads the asset if needed. Also works for Blueprint classes ("..._C").
function core.load(path)
    local object = core.find(path)
    if not valid(object) then
        LoadAsset((path:gsub("_C$", "")))
        object = core.find(path, true)
    end
    if not valid(object) then
        error("not found in the game: " .. path)
    end
    return object
end

function core.engine_class(name)
    return core.find("/Script/Engine." .. name)
end

function core.system_library()
    return core.find("/Script/Engine.Default__KismetSystemLibrary")
end

function core.game_library()
    return core.find("/Script/ProjectX.Default__ProjectXGameplayStatics")
end

function core.is_focused()
    return native(core.N.FOCUSED) == 1
end

log("SlenderCoop %s, native status %s (1 = good), pid %s", core.VERSION, tostring(native_status), tostring(process_id))
if not native then
    log("native helper did not load: %s", tostring(load_error))
end
core.load_config()

return core
