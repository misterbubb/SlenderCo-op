-- The windows in Escape. The game opens five random windows on every machine, and using one only toggles it, so windows
-- that start out different stay different. Here the host's selection is used, and clients track the target state of
-- each window.

local core = require("core")
local game = require("engine.game")
local messages = require("engine.messages")

local log, try, S, HOST, CLIENT = core.log, core.try, core.S, core.HOST, core.CLIENT
local clock, valid, short_name, prop = core.clock, core.valid, core.short_name, core.prop

local windows = {}

local MAP, CLASS, HOUSE =
    "Level06_Escape", "BP_InteractableWindow_Level06_Escape_C", "BP_DoorWindowRandomizer_Level06_Escape_C"
local PRESSED = "BndEvt__BP_InteractableWindow_Level06_Escape_InteractableComponent_K2Node_ComponentBoundEvent_0_ActorSelectedSignature"
    .. "__DelegateSignature"
local OPENING_TIME = 2 -- seconds; gives the house time to open its windows

local should_be_open = nil -- client: name -> should this window be open
local opened_at, shared = nil, false -- host

function windows.is_window(item)
    return short_name(item:GetClass()) == CLASS
end

-- Makes a closed window unusable.
local function disable(window)
    window.SC_Wind_Outside:FadeOut(1.0, 0.0, 0)
    local button = prop(window, "InteractableComponent")
    if valid(button) then
        button:K2_DestroyComponent(window)
    end
end

local closing = {} -- name -> true while a window is closing that must not become usable again

-- Client: toggles a window if it isn't in its target state. Skipped while it is moving. The game re-enables the button
-- after every movement, so disable it again where needed.
local function update(window)
    local name = short_name(window)
    local wanted = should_be_open[name]
    if wanted == nil or window.bIsAnimating then
        return
    end
    if window.WindowClosed == wanted then
        log("%s %s, as at the host's", name, wanted and "opens" or "closes")
        window:ToggleWindow()
        closing[name] = not wanted
    elseif closing[name] then
        closing[name] = nil
        if valid(prop(window, "InteractableComponent")) then
            window:ToggleInteractivity(false)
        end
    end
end

-- Called when a window was closed, by us or by a teammate.
function windows.closed(window)
    if S.net ~= CLIENT then
        return
    end
    should_be_open = should_be_open or {}
    should_be_open[short_name(window)] = false
    disable(window)
    try("window", update, window)
end

-- Host: a client closed this window, but the game's own message didn't arrive. The game counts closed windows and doors
-- for the host's player only, so close it in their name.
function windows.close_for_client(window)
    if window.WindowClosed or window.bIsAnimating then
        log("%s is closed already", short_name(window))
        return
    end
    window[PRESSED](window, game.local_pc(), nil)
end

local function find_all()
    local list = {}
    for _, window in ipairs(FindAllOf(CLASS) or {}) do
        if valid(window) then
            list[#list + 1] = window
        end
    end
    return list
end

messages.from_host.windows = function(rest)
    local wanted, count = {}, 0
    for name in rest:gmatch("[^,]+") do
        wanted[name] = true
    end
    should_be_open = should_be_open or {}
    for _, window in ipairs(find_all()) do
        local name, wind = short_name(window), window.SC_Wind_Outside
        local is_open = wanted[name] == true
        count = count + (is_open and 1 or 0)
        if should_be_open[name] == nil then
            should_be_open[name] = is_open
            if valid(prop(window, "InteractableComponent")) then
                window:ToggleInteractivity(is_open)
            end
            if not is_open then
                wind:FadeOut(0.1, 0.0, 0)
            elseif not wind:IsPlaying() then
                wind:FadeIn(0.5, 1.0, 0.0, 0)
            end
            update(window)
        end
    end
    log("windows: %d stand open at the host's", count)
end

-- Host: shares which windows are open. Sent once, and again to every player who joins later.
local function share_selection(tell, now)
    if shared then
        return
    end
    local house = FindFirstOf(HOUSE)
    local list = valid(house) and house.RandomOpenWindows
    if not list or #list == 0 then
        return
    end
    opened_at = opened_at or now
    if now - opened_at < OPENING_TIME then
        return
    end
    local names = {}
    for i = 1, #list do
        names[i] = short_name(list[i])
    end
    shared = true
    tell("windows|" .. table.concat(names, ","))
end

-- Twice a second. `tell` sends to all clients, including those who join later.
function windows.tick(tell)
    if game.map_name() ~= MAP then
        return
    end
    if S.net == HOST then
        share_selection(tell, clock())
    elseif should_be_open then
        for _, window in ipairs(find_all()) do
            update(window)
        end
    end
end

core.on_new_world(function()
    should_be_open, opened_at, shared, closing = nil, nil, false, {}
end)

return windows
