-- Shares pickups and leaves random placement and removal of items to the host.

local core = require("core")
local messages = require("engine.messages")
local chapters = require("story.chapters")
local hooks = require("engine.hooks")

local log, try, valid, short_name = core.log, core.try, core.valid, core.short_name
local S, CLIENT = core.S, core.CLIENT

local items = {}

local AUTHORITY = 3 -- ROLE_Authority
local NAMES_PER_MESSAGE = 25
local UPDATES_PER_SECOND = 10.0

-- Letters and drawings. Everyone reads their own, see story/zones.lua.
local letters = nil -- address -> true

local function is_letter(item)
    if not letters then
        letters = {}
        for _, letter in ipairs(FindAllOf("CollectibleObject") or {}) do
            if valid(letter) then
                letters[letter:GetAddress()] = true
            end
        end
    end
    return letters[item:GetAddress()] == true
end

-- True for actors spawned at runtime: the engine numbers those down from the largest integer.
local function spawned_at_runtime(name)
    return name:find("_2147%d%d%d%d%d%d$") ~= nil
end

-- Host: enables replication for pickups and landmarks, which is off in the original game.
function items.share()
    local changed = 0
    for _, class in ipairs({ "Item", "LandmarkActor" }) do
        for _, item in ipairs(FindAllOf(class) or {}) do
            try("share item", function()
                if item:GetLocalRole() ~= AUTHORITY then
                    return
                end
                if is_letter(item) then
                    if item.bReplicates then
                        item:SetReplicates(false)
                    end
                    return
                end
                if
                    (class == "LandmarkActor" or chapters.placed_later[short_name(item:GetClass())])
                    and not item.bReplicateMovement
                then
                    item:SetReplicateMovement(true)
                end
                if item.bReplicates then
                    return
                end
                item.bAlwaysRelevant = true
                item.NetUpdateFrequency = UPDATES_PER_SECOND -- the default would check every item every frame
                item:SetReplicates(true)
                changed = changed + 1
            end)
        end
    end
    if changed > 0 then
        log("%d item(s) are now shared", changed)
    end
end

-- Item list for new players ---------------------------------------------------

-- Includes hidden items, since the story may reveal them later. Prefix "~": hidden, "!": hidden and without collision.
function items.send_list(pc)
    local list = {}
    for _, item in ipairs(FindAllOf("Item") or {}) do
        if valid(item) and item:GetLocalRole() == AUTHORITY and not is_letter(item) then
            local mark = item.bHidden and (item:GetActorEnableCollision() and "~" or "!") or ""
            list[#list + 1] = mark .. short_name(item)
        end
    end
    messages.to_client(pc, "itemsbegin")
    for i = 1, #list, NAMES_PER_MESSAGE do
        messages.to_client(pc, "items|" .. table.concat(list, ",", i, math.min(i + NAMES_PER_MESSAGE - 1, #list)))
    end
    messages.to_client(pc, "itemsend|" .. #list)
end

local expected = nil -- client: names on the host's list while it is being received

messages.from_host.itemsbegin = function()
    expected = {}
end

messages.from_host.items = function(rest)
    for mark, name in rest:gmatch("([~!]?)([^,]+)") do
        if expected then
            expected[name] = mark
        end
    end
end

messages.from_host.itemsend = function(rest)
    if not expected then
        return
    end
    local matched, hidden, shown = 0, 0, 0
    for _, item in ipairs(FindAllOf("Item") or {}) do
        try("compare item", function()
            local name = short_name(item)
            local mark = expected[name]
            if mark then
                matched = matched + 1
                expected[name] = nil
                if mark ~= "" then
                    item:SetActorHiddenInGame(true)
                    item:SetActorEnableCollision(mark == "~")
                elseif item.bHidden then
                    -- With random placement, a client hides all candidates and waits for updates from the host, which
                    -- were sent before this player joined.
                    shown = shown + 1
                    item:SetActorHiddenInGame(false)
                    item:SetActorEnableCollision(true)
                    item:SetActorTickEnabled(true)
                end
            elseif not spawned_at_runtime(name) and not is_letter(item) and not item.bHidden then
                -- The host doesn't have this item. Items spawned at runtime have different names on every machine, so
                -- leave those alone.
                hidden = hidden + 1
                item:SetActorHiddenInGame(true)
                item:SetActorEnableCollision(false)
            end
        end)
    end
    local missing = {}
    for name in pairs(expected) do
        missing[#missing + 1] = name
    end
    log(
        "items: the host has %s, %d of them here, %d shown, %d extra ones hidden, missing here: %s",
        rest,
        matched,
        shown,
        hidden,
        #missing > 0 and table.concat(missing, ",") or "none"
    )
    expected = nil
end

-- Client: removing local spawners ---------------------------------------------

local HOST_ONLY = {
    "ProjectXAISpawner",
    "BaseSpawningManager",
    "LandmarkSpawningManager",
    "BP_PageRemover_C",
    "BP_DoorWindowRandomizer_Level06_Escape_C",
    "BP_MorgueKeyManager_C",
    "ActorPruningSystem",
}

-- Runs after the map has loaded but before BeginPlay, which on a client waits for the host's game state.
function items.remove_local_spawners()
    local removed = {}
    for _, class in ipairs(HOST_ONLY) do
        for _, actor in ipairs(FindAllOf(class) or {}) do
            try("strip " .. class, function()
                if class == "ActorPruningSystem" and actor:GetLocalRole() ~= AUTHORITY then
                    return -- replicated from the host
                end
                removed[#removed + 1] = short_name(actor)
                actor:K2_DestroyActor()
            end)
        end
    end
    log("left to the host: %s", #removed > 0 and table.concat(removed, " ") or "nothing")
end

-- The Eight Pages: every possible location shows a blank page until the game picks the real ones and hides the rest.
-- Only the host does that, so clients have to hide them here. `false`: don't place a page.
function items.clear_blank_pages()
    local places = FindAllOf("LandmarkActor") or {}
    for _, place in ipairs(places) do
        if valid(place) then
            place:ManagePage(false)
        end
    end
    if #places > 0 then
        log("blank pages cleared away at %d place(s)", #places)
    end
end

-- Level scripts can still spawn local enemies on a client. Real enemies come from the host. Figures in scenes are the
-- exception, because every machine plays its own scenes.
function items.remove_local_enemies()
    for _, character in ipairs(FindAllOf("ProjectXCharacter") or {}) do
        try("local enemy", function()
            if chapters.scene_figures[short_name(character:GetClass())] then
                if character:GetLocalRole() ~= AUTHORITY and not character.bHidden then
                    character:SetActorHiddenInGame(true)
                    character:SetActorEnableCollision(false)
                end
                return
            end
            -- a dead player's pawn has no controller here either, so never touch player pawns
            if
                character:GetLocalRole() == AUTHORITY
                and not character:IsPlayerControlled()
                and not character:GetFullName():find("Survivor")
            then
                log("removing %s, it only exists here", short_name(character))
                character:K2_DestroyActor()
            end
        end)
    end
end

-- A client can't destroy a replicated actor, so hide letters once they have been read.
hooks.after(
    "/Game/Blueprints/Slender/Gameplay/Collectibles/BP_BaseCollectible.BP_BaseCollectible_C:FinishExamining",
    "read letters",
    function(context)
        local letter = context:get()
        if S.net == CLIENT and valid(letter) then
            letter:SetActorHiddenInGame(true)
            letter:SetActorEnableCollision(false)
        end
    end
)

core.on_new_world(function()
    expected, letters = nil, nil
end)

return items
