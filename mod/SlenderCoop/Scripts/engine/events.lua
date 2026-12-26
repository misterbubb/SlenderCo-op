-- Handles events from the native helper: level changes, restarts, game overs and on-screen texts.

local core = require("core")
local game = require("engine.game")
local messages = require("engine.messages")
local travel = require("session.travel")
local deaths = require("players.deaths")
local kate = require("enemies.kate")
local chapters = require("story.chapters")
local lobby = require("session.lobby")
local menu = require("ui.menu")
local cutscenes = require("story.cutscenes")
local status = require("ui.screen").status

local native, N, EVENT, log, try, S, HOST = core.native, core.N, core.EVENT, core.log, core.try, core.S, core.HOST
local CLIENT, clock, address, game_library = core.CLIENT, core.clock, core.address, core.game_library
local world, local_pc, players, controllers = game.world, game.local_pc, game.players, game.controllers

local events = {}

-- On-screen texts -------------------------------------------------------------

local TEXTS = {
    [0] = { name = "notice", show = "DisplayScreenNotice" },
    [1] = { name = "goal", show = "SetCurrentGoal" },
    [2] = { name = "dialogue", show = "DisplayScreenDialogue" },
}
local shown = {} -- text -> when it was last shown here

local function read_text(slot, length)
    local parts = {}
    for offset = 0, length - 1, 32 do
        parts[#parts + 1] = string.pack("<i8i8i8i8", native(N.TEXT, slot, offset))
    end
    return table.concat(parts):sub(1, length)
end

-- Texts that only concern one player (from their own pawn or weapon) are not shared.
local function is_personal(source, text)
    for _, words in ipairs(chapters.private_words) do
        if text:find(words, 1, true) then
            return true
        end
    end
    for _, p in ipairs(players()) do
        if address(p.pawn) == source then
            return true
        end
    end
    for _, weapon in ipairs(FindAllOf("WeaponInstance") or {}) do
        if weapon:GetAddress() == source then
            return true
        end
    end
    return false
end

local function on_text(kind, source, slot, length)
    local name, text = TEXTS[kind].name, read_text(slot, length)
    shown[name .. text] = clock()
    if S.net == HOST and not is_personal(source, text) then
        messages.to_all_clients("text|" .. name .. "|" .. text)
    end
end

messages.from_host.text = function(rest)
    local name, text = rest:match("^(%w+)|(.*)$")
    for _, kind in pairs(TEXTS) do
        if kind.name == name then
            -- already shown by the local level script
            if clock() - (shown[name .. text] or -100) < 10 then
                return
            end
            shown[name .. text] = clock()
            local library = game_library()
            library[kind.show](library, world(), FText(text))
        end
    end
end

-- Levels and game over --------------------------------------------------------

local function on_level(level, absolute, completed)
    local class = travel.level_at(level)
    if lobby.is_open() and not travel.is_menu(class) then
        menu.chapter_clicked(class)
    elseif class == "LI_Level99Menu_C" and S.net == HOST then
        -- the Prologue's secret leads to a single-player menu whose only purpose is to start the haunted house
        travel.host_travel(travel.level_address("LI_Level99_C"), 1, 0)
    elseif S.net == CLIENT and travel.is_menu(class) and (completed == 1 or class ~= "LI_MainMenu_C") then
        status("The story ends here. Waiting for the host")
    elseif travel.is_menu(class) then
        lobby.leave_chapter(level, absolute, completed)
    elseif S.net == CLIENT then
        log("ignored a change to %s, the host moves everyone", tostring(class))
    else
        travel.host_travel(level, absolute, completed)
    end
end

local function on_restart()
    if S.net ~= CLIENT then
        travel.host_restart()
    end
end

local function on_game_over(controller, with_scene, killed)
    if S.net == CLIENT then
        if address(local_pc()) == controller then
            deaths.report_own_death(with_scene)
        end
        return
    end
    for _, c in ipairs(controllers()) do
        if c.pc:GetAddress() == controller then
            try("Kate after a kill", kate.after_kill)
            deaths.mark(c, killed and "killed" or "game over", with_scene)
        end
    end
end

local function handle(kind, a, b, c, d)
    if kind == EVENT.LEVEL then
        on_level(a, b, c)
    elseif kind == EVENT.RESTART then
        on_restart()
    elseif kind == EVENT.GAME_OVER then
        on_game_over(a, b == 1, d == 1)
    elseif kind == EVENT.TEXT then
        on_text(a, b, c, d)
    elseif kind == EVENT.BACK then
        cutscenes.vote()
    end
end

-- Every frame.
function events.tick()
    while true do
        local kind, a, b, c, d = native(N.POLL)
        if not kind or kind == 0 then
            return
        end
        try("event", handle, kind, a, b, c, d)
    end
end

core.on_new_world(function()
    shown = {}
end)

return events
