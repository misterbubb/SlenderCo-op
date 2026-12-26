-- State and helpers shared by the story modules.

local core = require("core")
local game = require("engine.game")
local messages = require("engine.messages")
local chapters = require("story.chapters")

local try, S, HOST, clock, valid, address = core.try, core.S, core.HOST, core.clock, core.valid, core.address
local world, players, controllers, local_pc = game.world, game.players, game.controllers, game.local_pc

local state = {
    map = nil, -- name of the current map
    chapter = nil, -- its entry in chapters.list, or nil
    last_press = { who = nil, at = -100 }, -- last interaction of any player
    running_for = nil, -- player who triggered the event that is currently being run for them
    on_enter = function() end, -- set by story/story.lua, called with the name of a new map
}

local tasks = {} -- { at, fn }
local history = {} -- host: all broadcasts so far, for players who join later

-- Delayed calls ---------------------------------------------------------------

function state.later(seconds, fn)
    tasks[#tasks + 1] = { at = clock() + seconds, fn = fn }
end

function state.run_tasks(now)
    for i = #tasks, 1, -1 do
        if now >= tasks[i].at then
            try("story", table.remove(tasks, i).fn)
        end
    end
end

-- Current chapter -------------------------------------------------------------

-- Checks whether the map has changed. Messages can arrive before the next tick, so handlers call this as well.
function state.refresh()
    local w = world()
    local name = w and w:GetFullName():match("([%w_]+)$")
    if name ~= state.map then
        state.map, state.chapter = name, chapters.list[name]
        state.on_enter(name)
    end
end

-- The level script actor.
function state.level_script()
    return game.level_script() or FindFirstOf(state.map .. "_C")
end

-- Calls a Blueprint function by name.
function state.call(object, name, ...)
    -- editor-generated event functions all share this suffix
    if name:find("^BndEvt__") and not name:find("DelegateSignature$") then
        name = name .. "__DelegateSignature"
    end
    return object[name](object, ...)
end

-- Players ---------------------------------------------------------------------

function state.my_id()
    local pc = local_pc()
    return pc and valid(pc.PlayerState) and pc.PlayerState.PlayerId or nil
end

function state.my_pawn()
    return game.pawn_of(local_pc())
end

-- Id of the player who owns this pawn or controller, or nil.
function state.player_id(object)
    local at = address(object)
    if at == 0 then
        return nil
    end
    for _, p in ipairs(players()) do
        if address(p.pawn) == at then
            return p.id
        end
    end
    if address(local_pc()) == at then
        return state.my_id()
    end
    if S.net == HOST then
        for _, c in ipairs(controllers()) do
            if address(c.pc) == at then
                return c.id
            end
        end
    end
end

function state.player(id)
    for _, p in ipairs(players()) do
        if p.id == id then
            return p
        end
    end
end

function state.flashlight_of(pawn)
    local class = core.find(chapters.flashlight)
    local flashlight = valid(class) and pawn.WeaponComponent:GetWeaponFromClass(class, false)
    return valid(flashlight) and flashlight or nil
end

-- Most chapters use characters almost three times normal size, so distances are measured in capsule half heights.
function state.half_height(pawn)
    return pawn.CapsuleComponent:GetScaledCapsuleHalfHeight()
end

-- Messages --------------------------------------------------------------------

-- Host: sends a message to all clients and stores it for players who join later.
function state.broadcast(text, except)
    history[#history + 1] = text
    for _, c in ipairs(controllers()) do
        if not c.is_local and c.id ~= except then
            messages.to_client(c.pc, text)
        end
    end
end

-- Host: repeats all broadcasts for one player. Returns how many there were.
function state.replay(pc)
    for _, text in ipairs(history) do
        messages.to_client(pc, text)
    end
    return #history
end

core.on_new_world(function()
    state.map, state.chapter, state.running_for = nil, nil, nil
    state.last_press = { who = nil, at = -100 }
    tasks, history = {}, {}
end)

return state
