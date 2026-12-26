-- Hooks for Blueprint functions. These only exist once their Blueprint is loaded, so every hook waits for that.

local core = require("core")
local game = require("engine.game")
local profiler = require("dev.profiler")

local log, try, valid, S = core.log, core.try, core.valid, core.S
local local_pc = game.local_pc

local hooks = {}

local waiting = {}

local function install(hook)
    local broken = false
    RegisterHook(hook.path, function(...)
        if broken then
            return
        end
        local ok, problem = profiler.measure(hook.what, pcall, hook.fn, ...)
        if not ok then
            broken = true
            log("%s is off: %s", hook.what, tostring(problem))
        end
    end)
    log("%s: hook installed", hook.what)
end

-- Looking up a Blueprint that isn't loaded costs about 5 ms. Most Blueprints arrive with a level, so all pending hooks
-- are checked while the loading screen is up, and only one at a time after that.
local WHILE_LOADING = { 0, 0.5, 1, 2 } -- seconds after the level loaded
local ONE_EVERY = 15
local level, round, next_single = nil, 1, 0

-- Runs fn(context, ...) after the Blueprint function `path`. With `load` the Blueprint is loaded right away, for
-- functions that must not be missed the first time.
function hooks.after(path, what, fn, load)
    waiting[#waiting + 1] = { path = path, what = what, fn = fn, load = load, new = true }
end

local function look_for(index)
    local hook = waiting[index]
    hook.new = false
    if valid(StaticFindObject(hook.path)) then
        table.remove(waiting, index)
        try("hook " .. hook.what, install, hook)
    end
end

function hooks.tick(now)
    if S.level_loaded_at ~= level then
        level, round, next_single = S.level_loaded_at, 1, now + ONE_EVERY
    end
    local all = WHILE_LOADING[round] and now - level >= WHILE_LOADING[round]
    if all then
        round = round + 1
    end
    local loaded = false
    for i = #waiting, 1, -1 do
        local hook = waiting[i]
        local just_loaded = hook.load and not loaded and local_pc() ~= nil
        if just_loaded then
            hook.load, loaded = false, true -- one per tick, loading takes a moment
            LoadAsset((hook.path:gsub("_C:.*$", "")))
        end
        if all or just_loaded or hook.new then
            look_for(i)
        end
    end
    if #waiting > 0 and now > next_single then
        next_single = now + ONE_EVERY
        table.insert(waiting, 1, table.remove(waiting)) -- rotate the queue
        look_for(1)
    end
end

return hooks
