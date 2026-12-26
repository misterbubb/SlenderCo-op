-- Progress carried between chapters: difficulty, chapters completed this session and the last checkpoint. Chapters read
-- it on startup, so clients need the host's values before they load.

local core = require("core")
local game = require("engine.game")

local log, try, S, SOLO, valid = core.log, core.try, core.S, core.SOLO, core.valid
local world, game_instance, game_library = game.world, game.game_instance, core.game_library

local progress = {}

local CHAPTERS = { "01", "02", "03", "04", "05", "06", "07", "08", "09", "10", "99" }

local function level_info(number)
    return core.load(string.format("/Game/Maps/Slender/LevelInfo/LI_Level%s.LI_Level%s_C", number, number))
end

local function settings()
    return core.find("/Script/ProjectX.Default__SaveManager")
end

-- Serializes the progress for the clients.
-- `restart`: include the current checkpoint
-- `finished`: number of a chapter that has just been completed; the game itself only records it while loading the next
-- one
function progress.describe(restart, finished)
    local gi, done = game_instance(), {}
    for _, number in ipairs(CHAPTERS) do
        if gi and (number == finished or gi:HasLevelBeenCompletedThisSession(level_info(number))) then
            done[#done + 1] = number
        end
    end
    local checkpoint = restart and game_library():GetCheckpointTag(world()):ToString() or "None"
    return string.format("%d|%s|%s", settings():GetDifficulty(), checkpoint, table.concat(done, ","))
end

local own_difficulty = nil -- the player's own setting, restored later

function progress.apply(text)
    local difficulty, checkpoint, done = text:match("^(%d+)|([^|]*)|([%d,]*)$")
    local gi = game_instance()
    if not difficulty or not gi then
        return
    end
    try("difficulty", function()
        own_difficulty = own_difficulty or settings():GetDifficulty()
        settings():SetDifficulty(tonumber(difficulty))
    end)
    try("checkpoint", function()
        game_library():SetCheckpointTag(world(), FName(checkpoint))
    end)
    try("finished chapters", function()
        gi:ClearSessionCompletedLevels()
        for number in done:gmatch("%d+") do
            gi:SetSessionCompletedLevel(level_info(number))
        end
    end)
    log(
        "from the host: difficulty %s, checkpoint %s, finished %s",
        difficulty,
        checkpoint,
        done ~= "" and done or "nothing"
    )
end

-- Chapter number from a level class name, e.g. "05".
function progress.number(level_class)
    return level_class and level_class:match("^LI_Level(%d+)_C$")
end

-- Restores the player's own difficulty after leaving a co-op game.
function progress.tick()
    if own_difficulty and S.net == SOLO and not S.want_connected and not S.joining and valid(settings()) then
        settings():SetDifficulty(own_difficulty)
        own_difficulty = nil
    end
end

return progress
