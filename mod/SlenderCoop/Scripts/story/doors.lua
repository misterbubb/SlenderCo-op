-- Door states. The host decides whether a door is open, closed or locked. The game replicates doors used by players,
-- but not those changed by the story.

local core = require("core")
local messages = require("engine.messages")

local log, try, valid, prop, short_name, clock = core.log, core.try, core.valid, core.prop, core.short_name, core.clock

local doors = {}

local PER_MESSAGE = 20
local LOOK_AGAIN = 10 -- seconds between rebuilding the list of doors
local STATE_NAMES = { [0] = "closed", [1] = "open", [2] = "open the other way", [3] = "locked" }

local known, listed_at = {}, -100 -- { actor, name }
local last_state = {} -- host: name -> last shared state

local function all()
    if clock() - listed_at > LOOK_AGAIN then
        known, listed_at = {}, clock()
        for _, door in ipairs(FindAllOf("Door") or {}) do
            if valid(door) then
                known[#known + 1] = { actor = door, name = short_name(door) }
            end
        end
    end
    return known
end

local function send(list, tell)
    for i = 1, #list, PER_MESSAGE do
        tell("doors|" .. table.concat(list, ";", i, math.min(i + PER_MESSAGE - 1, #list)))
    end
end

-- Host: twice a second.
function doors.share()
    local changes = {}
    for _, door in ipairs(all()) do
        if valid(door.actor) then
            local state = door.actor:GetState()
            if last_state[door.name] and last_state[door.name] ~= state then
                changes[#changes + 1] = door.name .. ":" .. state
                log("door %s is %s", door.name, STATE_NAMES[state] or state)
            end
            last_state[door.name] = state
        end
    end
    send(changes, messages.to_all_clients)
end

-- Host: sends the state of all doors to a new player. Some doors start at a random angle.
function doors.send_list(pc)
    local list = {}
    for _, door in ipairs(all()) do
        try("list door", function()
            local entry = door.name .. ":" .. door.actor:GetState()
            if prop(door.actor, "bHasRandomStartingOrientation") == true then
                entry = string.format("%s:%.1f", entry, door.actor.DoorHinge.RelativeRotation.Yaw)
            end
            list[#list + 1] = entry
        end)
    end
    send(list, function(text)
        messages.to_client(pc, text)
    end)
end

messages.from_host.doors = function(rest)
    local by_name = {}
    for _, door in ipairs(all()) do
        by_name[door.name] = door.actor
    end
    for name, state, yaw in rest:gmatch("([^:;]+):(%d+):?([^;]*)") do
        local door = by_name[name]
        if valid(door) then
            try("door", function()
                state = tonumber(state)
                if door:GetState() ~= state then
                    door:SetState(nil, state, false)
                end
                if yaw ~= "" then
                    local hinge = door.DoorHinge
                    local turn = hinge.RelativeRotation
                    hinge:K2_SetRelativeRotation(
                        { Pitch = turn.Pitch, Yaw = tonumber(yaw), Roll = turn.Roll },
                        false,
                        {},
                        false
                    )
                end
            end)
        end
    end
end

core.on_new_world(function()
    known, listed_at, last_state = {}, -100, {}
end)

return doors
