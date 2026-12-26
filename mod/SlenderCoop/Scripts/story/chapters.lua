-- Story data for each chapter. All names are the game's own.
--
-- events: functions of the level script that have to run once on every machine, no matter which player triggers them.
-- Attributes:
--   gather    teleport everyone to the player who triggered it, because a scene starts or the story only continues
--   there
--   shuts     a door or path closes behind the player: like gather, but also makes sure nobody is left on the other
--   side
--   waits     hold the event until everyone is inside, see story/door_gates.lua
--               door, inner     the door and which side of it is inside (1 = to its right)
--               init, closed    suffixes of the variables of the script's "do once" node
--               trigger         the script checks whether this trigger still exists instead
--   once      name of the trigger to disable afterwards (the game leaves it enabled)
--   freeze    the local player can't move during it
--   needs     only counts if the function was called with this argument: "flashlight" or true
--   apart     move players apart afterwards, they would stand inside each other
--   pressed   called by a door or button, with the controller of the player who used it
--   darkens   kills the flashlight of the player who triggered it; should affect everyone
--   posture   forces that player "down" into a crouch or "up" again; should affect everyone
--   slows     slows down time for that player, which must not affect teammates
--
-- pickups, flashlight: once one player has it, everyone gets it
-- supplies: consumable items; everyone carries their own, and a teammate inherits them when a player dies or leaves
-- chosen_item: script variable with a randomly chosen item
-- own_light: doorsteps where the lighting of the chapter changes for the player who crosses them
-- scenes: level sequences and their length in seconds; opening = the chapter starts with it
-- indoors: triggers that hide the landscape, only for the player who walks through them
-- counts_for_host: the script only checks the score of the host's player
-- charlie_after: Charlie spawns with whichever of these events happens first

local chapters = {}

local PICKUPS = "/Game/Blueprints/Slender/Gameplay/PickUps/"
local COLLECTIBLES = "/Game/Blueprints/Slender/Gameplay/Collectibles/"

local function asset(folder, name)
    return folder .. name .. "." .. name .. "_C"
end

chapters.list = {
    Level01_Prologue = { -- Prologue
        events = {
            { "BndEvt__Level01_Event_PlayPrologueCredits_K2Node_ActorBoundEvent_0_OnTriggered" },
            { "BndEvt__Level01_Event_ReachedHouse_K2Node_ActorBoundEvent_5_OnTriggered" },
            { "OnFlashlightAdded", needs = "flashlight" },
            { "BndEvt__Level01_Prologue_TriggerBox_2_K2Node_ActorBoundEvent_13_ActorBeginOverlapSignature" },
            { "BndEvt__Level01_Prologue_BP_PickUp_Page_Level01_K2Node_ActorBoundEvent_7_OnPickedUp" },
            { "BndEvt__Level01_BP_Door_Room14_Locked_K2Node_ActorBoundEvent_2_DoorEventSignature" },
            { "BndEvt__Level01_BP_Collect_KateJournal_2_K2Node_ActorBoundEvent_3_OnFinishedExamining" },
        },
        pickups = { asset(PICKUPS, "BP_PickUp_Key_Level1") },
        flashlight = true,
        charlie_after = { 4, 5 },
        chosen_item = "ChosenKey", -- chosen by the host, hidden until someone finds the flashlight
        own_light = {
            "BndEvt__Level01_Prologue_BP_InteriorVolume_Slender2_K2Node_ActorBoundEvent_8_ActorBeginOverlapSignature",
            "BndEvt__Level01_Prologue_BP_InteriorVolume_Slender2_K2Node_ActorBoundEvent_9_ActorEndOverlapSignature",
            "BndEvt__Level01_Prologue_BP_InteriorVolume_Slender_2_K2Node_ActorBoundEvent_4_ActorBeginOverlapSignature",
            "BndEvt__Level01_Prologue_BP_InteriorVolume_Slender_2_K2Node_ActorBoundEvent_6_ActorEndOverlapSignature",
        },
    },
    Level03_IntoTheAbyss = { -- Into the Abyss
        events = {
            {
                "BndEvt__Level03_IntoTheAbyss_CheckpointTriggerVolume_K2Node_ActorBoundEvent_14_ActorBeginOverlapSignature",
            },
            {
                "BndEvt__Level03_IntoTheAbyss_DoorSlamTrigger_K2Node_ActorBoundEvent_6_ActorBeginOverlapSignature",
                shuts = true,
                waits = { door = "BP_DoorBase_2", inner = 1, init = "_2", closed = "" },
            },
            {
                "BndEvt__Level03_IntoTheAbyss_DoorSlamTrigger2_K2Node_ActorBoundEvent_11_ActorBeginOverlapSignature",
                shuts = true,
                waits = { door = "BP_DoorBase2", inner = -1, init = "_4", closed = "_1" },
            },
            { "BndEvt__Level03_BP_ElevatorPanel_2_K2Node_ActorBoundEvent_5_OnTryButton", needs = true, gather = true },
        },
        indoors = {
            triggers = {
                "BndEvt__Level03_IntoTheAbyss_TerrainOff_K2Node_ActorBoundEvent_15_ActorBeginOverlapSignature",
                "BndEvt__Level03_IntoTheAbyss_CheckpointTriggerVolume_K2Node_ActorBoundEvent_14_ActorBeginOverlapSignature",
            },
            hidden = { "Landscape_New" },
            tag = "skybox",
        },
        supplies = { asset(PICKUPS, "BP_PickUp_Gas_Level03") }, -- hardcore: six cans for six generators
    },
    Level04_Flashback = { -- Flashback
        pickups = { asset(COLLECTIBLES, "BP_Collect_VHS"), asset(COLLECTIBLES, "BP_Collect_Homestead") },
    },
    Level05_TheArrival = { -- The Arrival
        events = {
            {
                "BndEvt__Level05_RockslideTrigger_K2Node_ActorBoundEvent_1_ActorBeginOverlapSignature",
                shuts = true,
                waits = { init = "_3", closed = "_5" },
            },
            {
                "BndEvt__Level05_DoorCloseTrigger_K2Node_ActorBoundEvent_0_ActorBeginOverlapSignature",
                shuts = true,
                waits = { door = "BP_DoorBase3_6", inner = 1, init = "_9", closed = "_9" },
            },
            { "BndEvt__Level05_TheArrival_BP_Collect_Nikon_2_K2Node_ActorBoundEvent_4_OnInteractedWith" },
            {
                "BndEvt__Level05_TheArrival_SlamDoorShutBehindPlayer_K2Node_ActorBoundEvent_5_ActorBeginOverlapSignature",
                shuts = true,
                waits = { door = "BP_DoorBase8", inner = -1, init = "_2", closed = "_3" },
            },
            { "OnPlayerAttacked", apart = true },
            { "BndEvt__Level05_TheArrival_BP_Door_Locked_Level05_2_K2Node_ActorBoundEvent_3_DoorEventSignature" },
            {
                "BndEvt__Level05_TheArrival_KillFlashlight_K2Node_ActorBoundEvent_10_ActorBeginOverlapSignature",
                darkens = true,
            },
            { "BndEvt__Level05_TheArrival_BP_Collect_CharlesJournal_2_K2Node_ActorBoundEvent_13_OnFinishedExamining" },
            { "BndEvt__Level05_TheArrival_BP_Collect_EnvelopeMystery_2_K2Node_ActorBoundEvent_14_OnFinishedExamining" },
            { "BndEvt__Level05_TheArrival_BP_KateCrying_2_K2Node_ActorBoundEvent_9_StartEndingSequence" },
        },
        pickups = { asset(PICKUPS, "BP_PickUp_Key_Level05") },
        scenes = { { "Cin_TheArrival_End", ends = 16.03 } },
    },
    Level06_Escape = { -- Escape
        counts_for_host = true,
        events = {
            { "EnableEndingEvent" },
            {
                "BndEvt__Level06_Escape_EndScene_K2Node_ActorBoundEvent_0_ActorBeginOverlapSignature",
                gather = true,
                freeze = true,
                once = "EndScene",
            },
        },
        scenes = { { "Cin_map01_KateSketches", ends = 9.90, opening = true } },
    },
    Level07_Memories = { -- Memories
        events = {
            { "OnPickedUp_Train0" },
            { "OnPickedUp_Train1" },
            { "OnPickedUp_Train2" },
            { "OnPickedUp_Train3" },
            { "CaughtPlayer" },
        },
    },
    Level08_Homestead = { -- Homestead
        events = {
            { "GasCanPickedUp" },
            { "BndEvt__Level08_Homestead_BP_Interact_Winch_3_K2Node_ActorBoundEvent_2_OnInteractedWith" },
            { "BndEvt__Level08_Homestead_BP_Interact_CellarFuseBox_2_K2Node_ActorBoundEvent_2_OnInteractedWith" },
            { "BndEvt__Level08_Homestead_BP_Interact_CellarFuseBox2_K2Node_ActorBoundEvent_3_OnInteractedWith" },
            {
                "BndEvt__Level08_Homestead_ChapelEntryTrigger_K2Node_ActorBoundEvent_4_ActorBeginOverlapSignature",
                shuts = true,
                waits = { door = "BP_Door_Chapel_Front", inner = -1, trigger = "ChapelEntryTrigger" },
            },
            { "BndEvt__Level08_Homestead_BP_Collect_Doll_3_K2Node_ActorBoundEvent_6_OnPickedUp" },
            { "BndEvt__Level08_Homestead_BP_Collect_Train_2_K2Node_ActorBoundEvent_9_OnPickedUp" },
            { "BndEvt__Level08_Homestead_BP_Collect_Train1_2_K2Node_ActorBoundEvent_10_OnPickedUp" },
            { "BndEvt__Level08_Homestead_BP_Collect_Train2_2_K2Node_ActorBoundEvent_11_OnPickedUp" },
            { "BndEvt__Level08_Homestead_BP_Collect_Train3_2_K2Node_ActorBoundEvent_13_OnPickedUp" },
            { "BndEvt__Level08_Homestead_BP_Collect_Train4_2_K2Node_ActorBoundEvent_14_OnPickedUp" },
            {
                "BndEvt__Level08_Homestead_LockChapelTrigger_K2Node_ActorBoundEvent_5_ActorBeginOverlapSignature",
                shuts = true,
                waits = { door = "BP_Door_Chapel_Breakdown", inner = -1, trigger = "LockChapelTrigger" },
            },
            { "BndEvt__Level08_SmallBarnGoal_K2Node_ActorBoundEvent_12_ActorBeginOverlapSignature" },
            { "BndEvt__Level08_Homestead_CharlieBreakoutTrigger_K2Node_ActorBoundEvent_16_ActorBeginOverlapSignature" },
            { "BndEvt__Level08_Homestead_HouseHoleTriggerVolume_K2Node_ActorBoundEvent_1_ActorBeginOverlapSignature" },
            {
                "BndEvt__Level08_Homestead_HouseCharlieChaseTrigger_K2Node_ActorBoundEvent_7_ActorBeginOverlapSignature",
            },
            {
                "BndEvt__Level08_Homestead_ChaseEnd_K2Node_ActorBoundEvent_15_ActorBeginOverlapSignature",
                gather = true,
                once = "ChaseEnd",
            },
        },
        pickups = { asset(PICKUPS, "BP_PickUp_Gas_Level08"), asset(PICKUPS, "BP_PickUp_Key_Level08") },
        scenes = { { "Cin_Homestead_End", ends = 11.10 } },
    },
    Level10 = { -- Hospital
        events = {
            { "BndEvt__Level10_BP_Pickup_Flashlight_NormalScale_K2Node_ActorBoundEvent_13_OnInteractedWith" },
            {
                "BndEvt__Level10_SlamFrontDoors_K2Node_ActorBoundEvent_7_ActorBeginOverlapSignature",
                shuts = true,
                waits = { door = "BP_Door_Sliding_2", inner = 1, init = "_26", closed = "_27" },
            },
            { "BrokenButton", pressed = true },
            { "BndEvt__Level10_BP_DoorBase_BonusLevel_2_K2Node_ActorBoundEvent_32_DoorEventSignature" },
            {
                "BndEvt__Level10_TriggerBox_2_K2Node_ActorBoundEvent_21_ActorBeginOverlapSignature",
                shuts = true,
                waits = { door = "BP_DoorBase_BonusLevel_Generic_C_5", inner = 1, init = "", closed = "" },
            },
            {
                "BndEvt__Level10_TriggerBox_7_K2Node_ActorBoundEvent_25_ActorBeginOverlapSignature",
                shuts = true,
                posture = "down",
            },
            {
                "BndEvt__Level10_TriggerBox2_K2Node_ActorBoundEvent_1_ActorBeginOverlapSignature",
                gather = true,
                posture = "up",
                darkens = true,
            },
            { '"Spawn" Wall', pressed = true, shuts = true },
            {
                "BndEvt__Level10_TriggerBox_9_K2Node_ActorBoundEvent_24_ActorBeginOverlapSignature",
                shuts = true,
                waits = { init = "_11", closed = "_11" },
            },
            { "BndEvt__Level10_TriggerBox_3_K2Node_ActorBoundEvent_17_ActorBeginOverlapSignature" },
            { "MorgueKeys", pressed = true },
            { "Door+FX", pressed = true },
            {
                "BndEvt__Level10_TriggerBox_4_K2Node_ActorBoundEvent_23_ActorBeginOverlapSignature",
                shuts = true,
                waits = { door = "BP_DoorBase_BonusLevel_Generic_C_3", inner = -1, init = "_1", closed = "_1" },
            },
            {
                "BndEvt__Level10_TriggerBox_6_K2Node_ActorBoundEvent_19_ActorBeginOverlapSignature",
                shuts = true,
                waits = { door = "BP_DoorBase_BonusLevel_Generic_C_23", inner = -1, init = "_6", closed = "_6" },
            },
            {
                "BndEvt__Level10_TriggerBox_8_K2Node_ActorBoundEvent_27_ActorBeginOverlapSignature",
                shuts = true,
                waits = { door = "BP_DoorBase_BonusLevel_Generic_C_31", inner = -1, init = "_14", closed = "_16" },
            },
            {
                "BndEvt__Level10_TriggerBox_10_K2Node_ActorBoundEvent_22_ActorBeginOverlapSignature",
                shuts = true,
                waits = { door = "BP_DoorBase_BonusLevel_Generic_C_25", inner = -1, init = "_7", closed = "_7" },
            },
            {
                "BndEvt__Level10_TriggerBox_11_K2Node_ActorBoundEvent_20_ActorBeginOverlapSignature",
                shuts = true,
                waits = { init = "_8", closed = "_9" },
            },
            { "DoorAreaCloset", pressed = true },
            { "OnSelected_Event", pressed = true },
            { "OnSelected_Event_0", pressed = true },
            { "BloodRoomClear", pressed = true },
            {
                "BndEvt__Level10_TriggerBox_UAID_A036BCACE87F89A801_1430820724_K2Node_ActorBoundEvent_5_ActorBeginOverlapSignature",
                shuts = true,
                waits = { door = "BP_DoorBase_BonusLevel3_2", inner = 1, init = "_24", closed = "_25" },
            },
            { "BuildBasementTension", pressed = true },
            { "SecondTime", pressed = true },
            { "BndEvt__Level10_BasementBoxTrigger_K2Node_ActorBoundEvent_10_ActorBeginOverlapSignature" },
            { "SecurityOverride", pressed = true },
            { "BndEvt__Level10_ElevatorTrigger_K2Node_ActorBoundEvent_14_ActorBeginOverlapSignature" },
            {
                "BndEvt__Level10_TriggerVolume_1_K2Node_ActorBoundEvent_2_ActorBeginOverlapSignature",
                shuts = true,
                darkens = true,
                slows = true,
            },
            { "BndEvt__Level10_TriggerVolume_2_K2Node_ActorBoundEvent_16_ActorBeginOverlapSignature", gather = true },
            {
                "BndEvt__Level10_MenuTrigger_K2Node_ActorBoundEvent_11_ActorBeginOverlapSignature",
                gather = true,
                once = "MenuTrigger",
            },
        },
        pickups = { asset(PICKUPS, "BP_PickUp_Key_Level10"), asset(PICKUPS, "BP_PickUp_Key_Level10_Morgue") },
        scenes = {
            { "LevelSequenceActor_UAID_A036BCACE87F28A901_1408447708", ends = 14.76, opening = true },
            { "LevelSequenceActor_UAID_A036BCACE87F2EA801_2075067717", ends = 12.75 },
            { "LevelSequenceActor_UAID_A036BCACE87FEAA801_1469742796", ends = 31.00 },
        },
        flashlight = true,
    },
    Level99_Haunted = { -- Haunted House
        events = {
            { "FoundYou" },
        },
    },
}

chapters.flashlight = "/Game/Blueprints/Weapons/Slender/BP_WeaponInstanceFlashlight.BP_WeaponInstanceFlashlight_C"

-- Interactions that have to be repeated for the other players (the game only tells the user and the host). Derived
-- classes count too. The value is an additional function to call with the user's controller, for objects that do their
-- work there.
local PRESS = "BndEvt__%s_InteractableComponent_K2Node_ComponentBoundEvent_0_ActorSelectedSignature__DelegateSignature"
chapters.presses = {
    BP_InteractableGenerator_C = true,
    BP_InteractableGenerator_Master_C = true,
    BP_ElevatorPanel_C = true,
    BP_Interact_AnsweringMachine_C = true,
    BP_Interact_PlayablePiano_C = true,
    BP_Interact_RadioMusic_C = true,
    BP_Interact_Winch_C = true,
    BP_Collect_Bear_C = true,
    BP_Evidence_C = true,
    BP_Collect_Nikon_C = PRESS:format("BP_Collect_Nikon"),
    BP_Interact_CellarFuseBox_C = PRESS:format("BP_Interact_CellarFuseBox"),
    BP_Interact_GasGenerator_C = PRESS:format("BP_Interact_Lock"), -- sic, copied from the lock by the developers
    BP_Interact_Lock_C = PRESS:format("BP_Interact_Lock"),
    BP_InteractableWindow_C = "ToggleWindow",
}

-- Objects that can only be used while a player stands in a zone. The game disables them as soon as any player leaves
-- it. The value is the name of the zone component.
chapters.with_a_zone =
    { BP_ElevatorPanel_C = "ActivationBox", BP_InteractableWindow_C = "InteractableActivationTrigger" }

-- Objects that need a different answer to "is this the local player?", see coop.c.
chapters.shared_zones = { "BP_SlenderYardClear_C", "BP_KateCrying_C" } -- triggered by one player, affects everyone
chapters.personal_zones = { "BP_InteriorVolume_Slender_C", "BP_SicknessVolume_C" } -- only affect the player inside

-- Characters in scenes that every machine plays on its own.
chapters.scene_figures = { BP_Chaser_TheArrivalBasement_C = true, BP_SlenderMan_EscapeFinalCutscene_C = true }

-- Monsters whose attack only concerns the player they touch, see enemies/monsters.lua. The Charlie in the hall of The
-- Arrival is not included, because his attack takes everyone into the house.
chapters.monsters = {
    Level05_TheArrival = { "BP_Charlie_TheArrivalInvisibleMonster_C", "BP_Tentacle_C" },
    Level07_Memories = { "BP_Tentacle_C" },
    Level08_Homestead = { "BP_CharlieField_C", "BP_ChapelCharlie_C", "BP_Charlie_Cellar_C" },
    Level10 = {}, -- the water monster is handled separately
}

-- Chapters in which the player is a different character (Charlie), so teammates keep the chapter's own model.
chapters.own_figure = { Level07_Memories = true }

-- Texts the level script shows in response to a key press. Only for the player who pressed it.
chapters.private_words = { "You don't have a flashlight" }

-- Items that are moved to a random location after the chapter has started.
chapters.placed_later = { BP_InteractableGenerator_Master_C = true, BP_PickUp_Gas_Level03_C = true }

-- Chapters that open with a scene on the player pawn. The game would play it again for every teammate who spawns.
chapters.openings = { "Level01_Prologue", "Level03_IntoTheAbyss", "Level06_Escape", "Level08_Homestead" }

-- Page chapters, see enemies/pages.lua. In Genesis, Slender Man catching the player after the last page is the winning
-- ending.
chapters.pages = {
    Level02_TheEightPages = { class = "BP_PickUp_TheEightPages_C" },
    Level09_Genesis = { class = "BP_PickUp_Genesis_C", ends_when_caught = true },
}

return chapters
