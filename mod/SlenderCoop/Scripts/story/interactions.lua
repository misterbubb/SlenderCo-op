-- Shares interactions with objects: generators, windows, fuse boxes, buttons and the like.

local core = require("core")
local game = require("engine.game")
local hooks = require("engine.hooks")
local messages = require("engine.messages")
local chapters = require("story.chapters")
local regroup = require("story.regroup")
local state = require("story.state")
local windows = require("story.windows")

local log, try, S, SOLO, HOST = core.log, core.try, core.S, core.SOLO, core.HOST
local clock, valid, address, short_name = core.clock, core.valid, core.address, core.short_name
local controllers, local_pc, location, distance_squared =
    game.controllers, game.local_pc, game.location, game.distance_squared
local to_host = messages.to_host

-- How to replay an interaction for the others, or nil if not needed. Also checks parent classes.
local function replay_kind(item)
    local class = item:GetClass()
    for _ = 1, 8 do
        if not valid(class) then
            return nil
        end
        local kind = chapters.presses[short_name(class)]
        if kind then
            return kind
        end
        class = class:GetSuperStruct()
    end
end

-- Triggers an interaction on behalf of a player.
local function replay(item, pawn, pc)
    local kind = replay_kind(item)
    item.InteractCount = item.InteractCount + 1
    item:OnItemInteracted(pawn)
    if windows.is_window(item) then
        if S.net == HOST then
            windows.close_for_client(item)
        else
            windows.closed(item)
        end
    elseif kind == "ToggleWindow" then
        item:ToggleWindow()
    elseif type(kind) == "string" then
        state.call(item, kind, pc, nil)
    end
end

-- Actors spawned at runtime have different names on every machine, but the same location.
local function find_item(name, x, y, z)
    local spot, item, nearest = { X = tonumber(x), Y = tonumber(y), Z = tonumber(z) }, nil, 200 * 200
    for _, candidate in ipairs(FindAllOf("Item") or {}) do
        if valid(candidate) and short_name(candidate) == name then
            return candidate
        end
        local distance = valid(candidate) and distance_squared(location(candidate), spot) or nearest
        if distance < nearest and replay_kind(candidate) then
            item, nearest = candidate, distance
        end
    end
    return item
end

local MESSAGE_PATTERN = "^([^|]+)|([-%d]+)|([-%d]+)|([-%d]+)|(%d*)$"

messages.from_host.use = function(rest)
    local name, x, y, z, who = rest:match(MESSAGE_PATTERN)
    local pawn = state.my_pawn() or S.viewed
    if not name or not valid(pawn) then
        return
    end
    local item = find_item(name, x, y, z)
    if not item then
        log("%s was used, but is not here", name)
        return
    end
    state.last_press = { who = tonumber(who), at = clock() }
    log("player %s used %s", who, short_name(item))
    replay(item, pawn, local_pc())
end

local received = {} -- host: { item, who, at }
local current = nil -- interaction in progress: { item, count, text, who }
local consuming = nil -- same, for interactions that consume an item: { item, count, who }

local function before_use(context, sender)
    if S.net == SOLO then
        return
    end
    local item, who = context:get(), state.player_id(sender:get())
    state.last_press = { who = who, at = clock() }
    current = nil
    if S.net == HOST then
        received[#received + 1] = { item = address(item), who = who, at = clock() }
    end
    if S.net == HOST and valid(item.RequiredItemToUse) then
        consuming = { item = item, count = item.InteractCount, who = who }
    end
    if replay_kind(item) then
        local at = location(item)
        local text = string.format("%s|%.0f|%.0f|%.0f|%s", short_name(item), at.X, at.Y, at.Z, tostring(who or ""))
        current = { item = item, count = item.InteractCount, text = text, who = who }
    end
end

-- Interactions that consume an item, such as fueling a generator. If the host refuses it because the item is missing,
-- the client has to be able to try again, since it already looks used there.
local function after_consuming()
    local p = consuming
    consuming = nil
    if not p or not valid(p.item) then
        return
    end
    local used = p.item.InteractCount > p.count
    log(
        "%s %s by player %s",
        short_name(p.item),
        used and "used" or "refused, nothing to use it with,",
        tostring(p.who)
    )
    if not used and p.who and p.who ~= state.my_id() then
        for _, c in ipairs(controllers()) do
            if c.id == p.who then
                messages.to_client(c.pc, "refused|" .. short_name(p.item))
            end
        end
    end
end

messages.from_host.refused = function(name)
    for _, item in ipairs(FindAllOf("Item") or {}) do
        if valid(item) and short_name(item) == name then
            log("the host did not accept the use of %s", name)
            item:ToggleInteractivity(true)
        end
    end
end

-- InteractCount only increases if the interaction was accepted.
local function after_use()
    local p = current
    current = nil
    if p and (not valid(p.item) or p.item.InteractCount > p.count) then
        if S.net == HOST then
            state.broadcast("use|" .. p.text, p.who)
        else
            to_host("pressed|" .. p.text)
            if valid(p.item) and windows.is_window(p.item) then
                windows.closed(p.item)
            end
        end
    end
    try("after paying", after_consuming)
end

RegisterHook("/Script/ProjectX.Item:OnSelected", function(...)
    try("before a press", before_use, ...)
end, function()
    try("after a press", after_use)
end)

-- The host normally hears about a client's interaction through the game itself. But some objects (some generators, the
-- windows in Escape, the camera in The Arrival) destroy their own interaction component when used. Then the game's
-- message arrives without a target and is ignored, so clients also report the interaction themselves.
local MESSAGE_TIMEOUT = 0.4 -- seconds
local DUPLICATE_WINDOW = 3

local function on_missed_use(name, x, y, z, player_state)
    local c, item = game.controller_of(player_state), find_item(name, x, y, z)
    if not c or not item or not valid(c.pawn) then
        log("%s was pressed by a guest, but is not here", name)
        return
    end
    for i = #received, 1, -1 do
        local seen = received[i]
        if clock() - seen.at > DUPLICATE_WINDOW + MESSAGE_TIMEOUT then
            table.remove(received, i)
        elseif seen.item == address(item) and seen.who == c.id then
            return
        end
    end
    if valid(item.RequiredItemToUse) then
        log("%s: a press of player %d did not arrive, it costs something and stays unused", name, c.id)
        messages.to_client(c.pc, "refused|" .. short_name(item))
        return
    end
    log("%s: a press of player %d did not arrive, done here", name, c.id)
    state.last_press = { who = c.id, at = clock() }
    replay(item, c.pawn, c.pc)
    state.broadcast(string.format("use|%s|%s|%s|%s|%d", name, x, y, z, c.id), c.id)
end

messages.from_client.pressed = function(rest, player_state)
    local name, x, y, z = rest:match(MESSAGE_PATTERN)
    if name then
        state.later(MESSAGE_TIMEOUT, function()
            on_missed_use(name, x, y, z, player_state)
        end)
    end
end

-- Some doors and buttons are not items but have their own function for each class.
local function close_permanently(door, _, who)
    door.Interactable:Deactivate()
    door.SC_Wind_Outside:FadeOut(1.0, 0.0, 0)
    regroup.closed_between(door, who)
end

local function use_button(button, fn)
    state.call(button, fn, local_pc(), nil)
end

local SELECTED = "BndEvt__%s_K2Node_ComponentBoundEvent_0_ActorSelectedSignature__DelegateSignature"
local DOORS = "/Game/Blueprints/Slender/Gameplay/EnvironmentInteractables/Doors/"
local OBJECTS = {
    {
        DOORS,
        "BP_Door_Main_Level06_Escape",
        SELECTED:format("BP_Door_Main_Level06_Escape_Interactable"),
        close_permanently,
    },
    {
        DOORS,
        "BP_Door_Room_Level06_Escape",
        SELECTED:format("BP_Door_Main_Level06_Escape_Interactable"),
        close_permanently,
    },
    {
        "/Game/Blueprints/Gameplay/TestBlueprints/",
        "BP_SecurityButton_Placeholder",
        SELECTED:format("BP_SecurityButton_Placeholder_Interactable"),
        use_button,
    },
}

for kind, p in ipairs(OBJECTS) do
    hooks.after(p[1] .. p[2] .. "." .. p[2] .. "_C:" .. p[3], p[2], function(context, sender)
        local who = state.player_id(sender:get())
        state.last_press = { who = who, at = clock() }
        if S.net == HOST then
            state.broadcast(string.format("push|%d|%s|%s", kind, short_name(context:get()), tostring(who or "")), who)
            if p[4] == close_permanently and who then
                regroup.closed_between(context:get(), who)
            end
        end
    end)
end

messages.from_host.push = function(rest)
    local kind, name, who = rest:match("^(%d+)|([^|]+)|(%d*)$")
    local p = OBJECTS[tonumber(kind)]
    for _, thing in ipairs(p and FindAllOf(p[2] .. "_C") or {}) do
        if valid(thing) and short_name(thing) == name then
            p[4](thing, p[3], tonumber(who))
        end
    end
end

core.on_new_world(function()
    received, current, consuming = {}, nil, nil
end)
