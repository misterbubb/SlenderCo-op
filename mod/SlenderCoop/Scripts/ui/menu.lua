-- The Multiplayer pages in the main menu and the Co-op page in the pause menu, built from the game's own widgets.

local core = require("core")
local game = require("engine.game")
local screen = require("ui.screen")
local travel = require("session.travel")
local steam = require("session.steam")
local lobby = require("session.lobby")
local ping = require("session.ping")
local regroup = require("story.regroup")
local pages = require("enemies.pages")

local log, try, cfg, load_config, S = core.log, core.try, core.cfg, core.load_config, core.S
local SOLO, HOST, CLIENT, clock, valid, short_name, prop =
    core.SOLO, core.HOST, core.CLIENT, core.clock, core.valid, core.short_name, core.prop
local find = core.find
local world, local_pc, players = game.world, game.local_pc, game.players
local status = screen.status

local menu = {
    actions = {}, -- button address -> click handler
    done = {}, -- menus that already have our button
    count = 0,
    next = 0,
    fails = 0,
    live_lines = {},
    set = { link = "steam", address = "127.0.0.1:7777" }, -- saved settings
}
menu.BTN = "/Game/Blueprints/UI/Buttons/W_Button.W_Button_C"
menu.HOLDER = "/Game/Blueprints/UI/Slender/W_Sub_MenuHolder.W_Sub_MenuHolder_C"
menu.TEXT = "/Game/Blueprints/UI/Menus/W_TextElement.W_TextElement_C"
menu.CLICK = menu.BTN .. ":BndEvt__btn_Button_K2Node_ComponentBoundEvent_3_OnButtonClickedEvent__DelegateSignature"
menu.BACK = menu.HOLDER
    .. ":BndEvt__W_Sub_MenuHolder_W_Sub_BackButton_K2Node_ComponentBoundEvent_0_OnButtonPressed__DelegateSignature"

-- Saved settings --------------------------------------------------------------

local CHOICES_FILE = core.path("menu_settings.lua")

local function load_choices()
    local ok, saved = pcall(dofile, CHOICES_FILE)
    -- no settings saved yet
    if not ok or type(saved) ~= "table" then
        return
    end
    if saved.link == "ip" or saved.link == "steam" then
        menu.set.link = saved.link
    end
    if type(saved.address) == "string" then
        menu.set.address = saved.address
    end
    if math.type(saved.players) == "integer" and saved.players >= 2 and saved.players <= 4 then
        core.menu_choices.max_players = saved.players
    end
    for _, name in ipairs({ "everyone_votes", "show_ping" }) do
        if type(saved[name]) == "boolean" then
            core.menu_choices[name] = saved[name]
        end
    end
    for _, name in ipairs(pages.RULES) do
        if saved.rules == name then
            core.menu_choices.rules = name
        end
    end
    load_config()
end
load_choices()

function menu.save()
    local file = io.open(CHOICES_FILE, "w")
    if not file then
        log("could not write menu_settings.lua")
        return
    end
    file:write(
        string.format(
            "-- written by the in-game Multiplayer menu\nreturn { link = %q, address = %q, players = %d, everyone_votes = %s, show_ping = %s, rules = %q }\n",
            menu.set.link,
            menu.set.address,
            cfg.max_players,
            tostring(cfg.everyone_votes),
            tostring(cfg.show_ping),
            cfg.rules
        )
    )
    file:close()
end

-- Widgets ---------------------------------------------------------------------

local CENTRED = 1 -- text
local FILL = 0 -- widgets

function menu.make(path)
    return find("/Script/UMG.Default__WidgetBlueprintLibrary"):Create(world(), core.load(path), local_pc())
end

function menu.plain(kind, owner)
    menu.count = menu.count + 1
    return StaticConstructObject(
        find("/Script/UMG." .. kind),
        owner.WidgetTree,
        FName(string.format("SlenderCoop_%s_%d", kind, menu.count))
    )
end

function menu.button(label, fn)
    local b = menu.make(menu.BTN)
    if menu.style then
        b.Style = menu.style
    end
    b:SetText(FText(label))
    menu.actions[b:GetAddress()] = fn
    return b
end

-- A line of text in the game's plain font, centered. Use this for numbers: the handwriting font used for buttons and
-- titles has no readable digits.
function menu.label(text, size, strength)
    local t = menu.make(menu.TEXT)
    t.Font.Size = size
    t.Justification = CENTRED
    t.AutoWrap = true
    t:SetRenderOpacity(strength or 0.6)
    t["Set Text"](t, FText(text), false, false)
    return t
end

-- A text field on a dark background. The game's own entry widget belongs to an unused server browser and isn't loaded
-- in the menu.
function menu.entry_box(text, hint)
    local e = menu.plain("EditableText", menu.holder)
    try("entry style", function()
        e.WidgetStyle.Font = menu.make(menu.TEXT).Font
        e.WidgetStyle.Font.Size = 24
        local c = e.WidgetStyle.ColorAndOpacity
        c.SpecifiedColor.R, c.SpecifiedColor.G, c.SpecifiedColor.B, c.SpecifiedColor.A = 1.0, 1.0, 1.0, 1.0
        c.ColorUseRule = 0
    end)
    e:SetHintText(FText(hint))
    e:SetText(FText(text))
    local frame = menu.plain("Border", menu.holder)
    try("entry plate", function()
        frame:SetBrushColor({ R = 0.05, G = 0.05, B = 0.05, A = 0.85 })
        frame:SetPadding({ Left = 14.0, Top = 6.0, Right = 14.0, Bottom = 6.0 })
        frame:SetVerticalAlignment(2)
    end)
    frame:SetContent(e)
    return e, frame
end

function menu.row(box, widget, height)
    local s = menu.plain("SizeBox", menu.holder)
    if height then
        s:SetHeightOverride(height)
    end
    s:SetWidthOverride(675.0)
    s:SetContent(widget)
    local slot = box:AddChild(s)
    pcall(function()
        slot:SetPadding({ Left = 0.0, Top = 3.0, Right = 0.0, Bottom = 3.0 })
    end)
    return widget
end

function menu.add_button(box, height, label, fn)
    menu.row(box, menu.button(label, fn), height)
end

-- Sets the small text at the bottom of the page.
function menu.set_note(text)
    if text ~= menu.note and valid(menu.note_text) then
        menu.note = text
        menu.note_text["Set Text"](menu.note_text, FText(text), false, false)
    end
end

-- Registers a label that is refreshed regularly. `words` returns its current text.
function menu.live_line(label, words)
    table.insert(menu.live_lines, { label = label, words = words, shown = words() })
end

local function refresh_lines()
    for _, line in ipairs(menu.live_lines) do
        local now = line.words()
        if now ~= line.shown and valid(line.label) then
            line.shown = now
            line.label["Set Text"](line.label, FText(now), false, false)
        end
    end
end

function menu.show_message(text)
    log("menu: %s", text)
    menu.set_note(text)
end

-- Hosting and joining ---------------------------------------------------------

function menu.host()
    local problem = lobby.open(menu.set.link)
    if problem then
        menu.show_message(problem)
    else
        menu.go("lobby")
    end
end

-- Joins a host's lobby, or their running game if there is no lobby.
function menu.join(address, who)
    if S.net ~= SOLO then
        status(S.net == HOST and "You are hosting. Return to the main menu first" or "Leave this game first")
    elseif game.in_main_menu() then
        lobby.join(address, { who = who, direct = true })
        if lobby.role() then
            menu.show("joining")
        end
    else
        lobby.join_from_chapter(address, who)
    end
end

-- Something that loads a chapter was clicked while in a lobby. Start Game always means the first chapter, which isn't
-- meant as a vote, so it just opens the lobby page.
function menu.chapter_clicked(class)
    local start = valid(menu.anchor_menu) and prop(menu.anchor_menu, "btn_start")
    local from_start = valid(start) and menu.clicked == start:GetAddress()
    menu.clicked = nil
    if not from_start then
        lobby.pick(class)
        try("close the chapter page", menu.leave_chapter_page)
    end
    menu.show("lobby")
end

-- Same as the Back button of the chapter selection.
function menu.leave_chapter_page()
    for _, class in ipairs({ "W_SubMenu_ChapterSelect_C", "W_SubMenu_ExtendedChapterSelect_C" }) do
        for _, page in ipairs(FindAllOf(class) or {}) do
            if valid(page) and page:GetFullName():find("/Engine/Transient", 1, true) and page:IsWidgetActive() then
                page:OnMenuBack()
                log("closed the chapter page")
                return
            end
        end
    end
    log("no chapter page to close")
end

-- Reacts to lobby events.
function lobby.on_event(what, reason)
    if what == "joined" then
        menu.show("lobby")
    elseif what == "following" then
        menu.show("following")
    elseif what == "starting" or what == "stopped" then
        -- the lobby page shows the countdown itself
        if menu.page ~= "lobby" then
            status(what == "starting" and "%s is about to start" or "The start was called off", reason)
        end
    elseif menu.page then
        menu.go("root", reason)
    elseif reason then
        status("%s", reason)
    end
end

-- Handles an accepted Steam invite.
function menu.accept(text)
    local address, id = steam.parse(text)
    if not address then
        log("ignored an invite that is not ours: %q", text)
        return
    end
    if id == steam.my_id then
        log("ignored an invite to myself")
        return
    end
    local who = "the host"
    for _, f in ipairs(steam.friends()) do
        if f.id == id then
            who = f.name
        end
    end
    log("invite accepted: %s (%s)", address, who)
    menu.join(address, who)
end

-- Pages -----------------------------------------------------------------------
-- Each page function fills `box` and returns the title and the small text at the bottom.

menu.pages = {}
menu.parent = { join = "root", joining = "join", settings = "lobby" }

local function link_name()
    return menu.set.link == "steam" and "Steam friends" or "Direct IP"
end

function menu.pages.root(box)
    menu.add_button(box, 76.0, "Host a Lobby", menu.host)
    menu.add_button(box, 76.0, "Join a Lobby", function()
        menu.go("join")
    end)
    menu.add_button(box, 54.0, "Connection: " .. link_name(), function()
        menu.set.link = menu.set.link == "steam" and "ip" or "steam"
        menu.save()
        menu.go("root")
    end)
    return "Multiplayer",
        menu.set.link == "steam" and "Play the story together, up to 4 players"
            or "Friends join with your IP address, UDP port 7777"
end

-- Opens one of the game's own menu pages. A chapter clicked there comes back as a vote, see lobby.pick.
local function open_game_page(name)
    return function()
        local b = valid(menu.anchor_menu) and prop(menu.anchor_menu, name)
        log("menu opens %s", name)
        b:ForceButtonClicked()
    end
end

-- The player list on the left. It sits next to the buttons, not above them, so buttons don't move when someone joins.
local ON_THE_LEFT, MOUSE_GOES_THROUGH = 1, 3
local OUTWARDS = 150.0 -- how far the list and the picture extend beyond the page, to fit long chapter names

local function about_player(p, voting)
    local about = {}
    if p.host then
        about[#about + 1] = "host"
    end
    if p.me then
        about[#about + 1] = "you"
    end
    if p.ping then
        about[#about + 1] = ping.words(p.ping)
    end
    if voting then
        about[#about + 1] = p.vote and "votes " .. travel.chapter_name(p.vote) or "no vote yet"
    end
    return #about > 0 and table.concat(about, ", ") or " "
end

local function show_players(area, voting)
    local list, side = lobby.players(), menu.plain("VerticalBox", menu.holder)
    local function line(text, size, strength, below)
        local label = menu.label(text, size, strength)
        label.Justification = 0
        label.TextBlock_21:SetJustification(0)
        side:AddChild(label):SetPadding({ Left = 0.0, Top = 0.0, Right = 0.0, Bottom = below })
        return label
    end
    line(string.format("%d of %d players", #list, lobby.max()), 17, 0.45, 12.0)
    for i, p in ipairs(list) do
        line(lobby.short(p.name), 24, (p.vote or not voting) and 0.85 or 0.5, 0.0)
        local function about()
            return about_player(lobby.players()[i] or p, voting)
        end
        menu.live_line(line(about(), 16, 0.45, 12.0), about)
    end
    side:SetVisibility(MOUSE_GOES_THROUGH)
    local slot = area:AddChildToOverlay(side)
    slot:SetHorizontalAlignment(ON_THE_LEFT)
    slot:SetPadding({ Left = -OUTWARDS, Top = 0.0, Right = 0.0, Bottom = 0.0 })
end

-- The picture of a chapter at the given width, or nil if there is none.
local function picture_of(class, width)
    return try("chapter picture", function()
        local texture = class and travel.chapter_picture(class)
        if not texture then
            return nil
        end
        local image, frame = menu.plain("Image", menu.holder), menu.plain("SizeBox", menu.holder)
        image:SetBrushFromTexture(texture, false)
        image:SetRenderOpacity(0.9)
        frame:SetWidthOverride(width)
        frame:SetHeightOverride(width * texture:Blueprint_GetSizeY() / texture:Blueprint_GetSizeX())
        frame:SetContent(image)
        frame:SetVisibility(MOUSE_GOES_THROUGH)
        return frame
    end)
end

local MIDDLE, ON_THE_RIGHT = 2, 3

-- Large and centered, for pages without other content.
local function show_picture(box, class)
    local frame = picture_of(class, 380.0)
    if frame then
        local slot = box:AddChild(frame)
        try("picture place", function()
            slot:SetHorizontalAlignment(MIDDLE)
            slot:SetPadding({ Left = 0.0, Top = 8.0, Right = 0.0, Bottom = 8.0 })
        end)
    end
end

-- The leading chapter on the right. In a tie, all leading chapters are listed with their names.
local PICTURE_WIDTHS = { 250.0, 190.0, 150.0, 125.0 }
local ALL_OF_IT = 600.0

local function show_leading(area)
    local _, _, leading = lobby.votes()
    local side = menu.plain("VerticalBox", menu.holder)
    for _, class in ipairs(leading) do
        local picture = picture_of(class, PICTURE_WIDTHS[#leading] or PICTURE_WIDTHS[4])
        if picture then
            side:AddChild(picture):SetHorizontalAlignment(MIDDLE)
        end
        if #leading > 1 then
            side:AddChild(menu.label(travel.chapter_name(class), 16, 0.6))
                :SetPadding({ Left = 0.0, Top = 2.0, Right = 0.0, Bottom = 10.0 })
        end
    end
    side:SetVisibility(MOUSE_GOES_THROUGH)
    local slot = area:AddChildToOverlay(side)
    slot:SetHorizontalAlignment(ON_THE_RIGHT)
    -- negative padding, so the picture doesn't affect the height of the page
    slot:SetPadding({ Left = 0.0, Top = 8.0, Right = -OUTWARDS, Bottom = -ALL_OF_IT })
end

local function start_label()
    local _, _, leading = lobby.votes()
    if #leading == 1 then
        return "Start " .. travel.chapter_name(leading[1])
    end
    return #leading > 1 and "Start (a tie)" or "Start"
end

function menu.pages.lobby(page)
    if not lobby.is_open() then
        return menu.pages.root(page)
    end
    local voting, hosting = lobby.everyone_votes(), lobby.role() == "host"
    menu.watch, menu.watch_every = function()
        return lobby.revision
    end, 0
    menu.live_note = menu.lobby_note
    -- two overlapping layers: the buttons in the center and the players on the left
    local area, box = menu.plain("Overlay", menu.holder), menu.plain("VerticalBox", menu.holder)
    page:AddChild(area)
    area:AddChildToOverlay(box):SetHorizontalAlignment(FILL)
    -- votes no longer matter during the countdown, and there is no space for them next to the picture
    show_players(area, voting and not lobby.starting())
    if lobby.starting() then
        show_picture(box, (lobby.starting()))
        if hosting then
            menu.add_button(box, 68.0, "Cancel", lobby.cancel_start)
        end
        return "Lobby", menu.lobby_note()
    end
    show_leading(area)
    if hosting then
        menu.add_button(box, 68.0, start_label(), function()
            local missing = lobby.start()
            if missing then
                menu.show_message(missing)
                menu.hold_note = clock() + 4
            end
        end)
    end
    if hosting or voting then
        menu.add_button(box, 60.0, voting and "Vote for a Chapter" or "Pick a Chapter", open_game_page("btn_chapter"))
        local extended = prop(menu.anchor_menu, "btn_extended_chapters")
        if valid(extended) and valid(extended:GetParent()) then
            menu.add_button(box, 60.0, "Extended Chapters", open_game_page("btn_extended_chapters"))
        end
    end
    if steam.kind == "steam" then
        menu.add_button(box, 54.0, "Invite Friends", function()
            menu.parent.invite = "lobby"
            menu.go("invite")
        end)
    end
    if hosting then
        menu.add_button(box, 54.0, "Lobby Settings", function()
            menu.go("settings")
        end)
    end
    menu.add_button(box, 54.0, hosting and "Close Lobby" or "Leave Lobby", function()
        lobby.leave()
    end)
    return "Lobby", menu.lobby_note()
end

-- The small text of the lobby page, including the countdown.
function menu.lobby_note()
    local class, seconds = lobby.starting()
    if class then
        return seconds > 0 and string.format("%s starts in %d", travel.chapter_name(class), seconds)
            or travel.chapter_name(class) .. " is starting"
    end
    local list, voting, hosting = lobby.players(), lobby.everyone_votes(), lobby.role() == "host"
    local _, voted, leading = lobby.votes()
    if #list == 1 and hosting then
        return steam.kind == "steam"
                and "Waiting for friends. Invite them, or they join through Steam or your IP address"
            or "Waiting for friends. They join with your IP address, UDP port 7777"
    elseif not voting then
        if #leading == 0 then
            return hosting and "Pick a chapter, then start it when everyone is here" or "The host picks the chapter"
        end
        return hosting and "Start it when everyone is ready"
            or "Waiting for the host to start " .. travel.chapter_name(leading[1])
    elseif voted == #list and #leading > 1 then
        return hosting and "A tie. Start picks one of them at random"
            or "A tie. One of them is picked at random when the host starts"
    elseif voted == #list then
        return hosting and "Everyone has voted" or "Everyone has voted. Waiting for the host to start"
    end
    return string.format("%d of %d have voted. The most votes win, a tie is settled at random", voted, #list)
end

local NUMBERS = { [2] = "two", [3] = "three", [4] = "four" }

local RULES_NOTE = {
    normal = "The Eight Pages and Genesis are as easy or hard as the game makes them",
    hard = "The Eight Pages and Genesis: he hunts everyone, and dying costs a page",
    nightmare = "The Eight Pages and Genesis: he hunts everyone, faster, and dying costs two pages",
}

local function next_in(list, value)
    for i, name in ipairs(list) do
        if name == value then
            return list[i % #list + 1]
        end
    end
    return list[1]
end

function menu.pages.settings(box)
    menu.add_button(box, 60.0, "Players: up to " .. NUMBERS[cfg.max_players], function()
        core.menu_choices.max_players = cfg.max_players >= 4 and 2 or cfg.max_players + 1
        load_config()
        menu.save()
        menu.go("settings")
    end)
    menu.add_button(box, 60.0, "Chapter: " .. (cfg.everyone_votes and "everyone votes" or "the host picks"), function()
        core.menu_choices.everyone_votes = not cfg.everyone_votes
        load_config()
        menu.save()
        menu.go("settings")
    end)
    menu.add_button(box, 60.0, "Page Chapters: " .. cfg.rules, function()
        core.menu_choices.rules = next_in(pages.RULES, cfg.rules)
        load_config()
        menu.save()
        menu.go("settings")
    end)
    return "Lobby Settings", RULES_NOTE[cfg.rules]
end

function menu.pages.joining()
    return "Join a Lobby", "Looking for " .. (lobby.who() or "the host") .. "..."
end

function menu.pages.following(box)
    menu.watch, menu.watch_every = function()
        return lobby.following ~= nil or S.want_connected
    end, 0.5
    if not menu.watch() then
        return menu.pages.root(box)
    end
    if lobby.following then
        menu.ahead = lobby.following.chapter
    end
    show_picture(box, menu.ahead)
    menu.add_button(box, 60.0, "Cancel", function()
        lobby.following = nil
        travel.stop_joining()
        menu.go("root")
    end)
    return "Joining", "The host is loading. This takes a moment"
end

function menu.scroller(box, height)
    local sb = menu.plain("ScrollBox", menu.holder)
    menu.row(box, sb, height)
    return sb
end

function menu.hosts()
    local out = {}
    for _, f in ipairs(steam.friends()) do
        if f.here then
            steam.request_presence(f.id)
            local address, id = steam.parse(steam.rich_presence(f.id, "connect"))
            local state, where, count = steam.rich_presence(f.id, "slendercoop"):match("^(%w+)|(.-)|(.*)$")
            if address and state then
                out[#out + 1] = {
                    name = f.name,
                    id = id,
                    address = address,
                    text = string.format("%s - %s (%s)", f.name, where, count),
                }
            end
        end
    end
    return out
end

function menu.pages.join(box)
    steam.init()
    local hosts = menu.hosts()
    menu.watch = function()
        local t = {}
        for _, h in ipairs(menu.hosts()) do
            t[#t + 1] = h.text
        end
        return table.concat(t, "\n")
    end
    menu.row(box, menu.label(#hosts > 0 and "Friends hosting now" or "No Steam friends are hosting right now", 20))
    if #hosts > 0 then
        local list = menu.scroller(box, math.min(#hosts, 5) * 62.0)
        for _, h in ipairs(hosts) do
            menu.add_button(list, 56.0, h.text, function()
                menu.join(h.address, h.name)
            end)
        end
    end
    menu.row(box, menu.label("Or join by address", 20))
    local e, frame = menu.entry_box(menu.typed or menu.set.address, "IP address")
    menu.entry = e
    menu.row(box, frame, 56.0)
    menu.add_button(box, 68.0, "Join Address", function()
        local t = e:GetText():ToString():gsub("%s", "")
        if not t:match("^[%w%.%-]+$") and not t:match("^[%w%.%-]+:%d+$") then
            menu.show_message("That does not look like an address. Example: 203.0.113.7:7777")
            return
        end
        if not t:find(":", 1, true) then
            t = t .. ":7777"
        end
        menu.set.address = t
        menu.save()
        menu.join(t)
    end)
    return "Join a Lobby", "Friends who host with Steam show up here by themselves"
end

function menu.pages.invite(box)
    if steam.kind ~= "steam" then
        menu.row(box, menu.label("This game is open by IP address. Friends join with your address, UDP port 7777.", 20))
        return "Invite Friends", ""
    end
    local guest = S.net == CLIENT or lobby.role() == "member"
    local connect_text = "-slendercoop=" .. (guest and S.last_address or string.format("steam.%d:7777", steam.my_id))
    local list = steam.friends()
    menu.add_button(box, 60.0, "Open Steam's Invite Window", function()
        steam.open_invite_window(connect_text)
        menu.show_message("If nothing opens, Steam's overlay is off. Use the list below")
    end)
    if #list == 0 then
        menu.row(box, menu.label("No Steam friends are online", 20))
    end
    local sb = #list > 0 and menu.scroller(box, math.min(#list, 8) * 62.0)
    for i = 1, math.min(#list, 60) do
        local f, b = list[i], nil
        b = menu.button(f.name .. (f.here and " (in the game)" or f.state ~= 1 and " (away)" or ""), function()
            local sent = steam.invite(f.id, connect_text)
            log("invite to a friend: %s", sent and "sent" or "refused by Steam")
            b:SetText(FText((sent and "Invited " or "Could not invite ") .. f.name))
        end)
        menu.row(sb, b, 56.0)
    end
    return "Invite Friends", "They need the co-op mod installed too"
end

local function party_line(p)
    if not valid(p.ps) then
        return " "
    end
    local ms = ping.of(p)
    return p.ps:GetPlayerName():ToString()
        .. (S.dead[p.id] and "  (dead)" or "")
        .. (ms and "  " .. ping.words(ms) or "")
end

function menu.pages.party(box)
    local me = local_pc()
    local mine = me and valid(me.PlayerState) and me.PlayerState.PlayerId
    for _, p in ipairs(players()) do
        local function words()
            return party_line(p)
        end
        menu.live_line(menu.row(box, menu.label(words(), 24, 0.85)), words)
    end
    -- helps players who got lost or are stuck behind a closed door
    for _, p in ipairs(players()) do
        if p.id ~= mine and not S.dead[p.id] then
            menu.add_button(box, 54.0, "Go to " .. lobby.short(p.ps:GetPlayerName():ToString()), function()
                local problem = regroup.go_to(p.id)
                if problem then
                    menu.show_message(problem)
                else
                    prop(menu.anchor_menu, "btn_Resume"):ForceButtonClicked()
                end
            end)
        end
    end
    menu.add_button(box, 68.0, "Invite Friends", function()
        menu.parent.invite = "party"
        menu.go("invite")
    end)
    menu.add_button(box, 54.0, "Ping on screen: " .. (cfg.show_ping and "on" or "off"), function()
        core.menu_choices.show_ping = not cfg.show_ping
        load_config()
        menu.save()
        menu.go("party")
    end)
    return "Co-op", S.net == HOST and "You are hosting" or "You are in a friend's game"
end

-- Navigation ------------------------------------------------------------------

-- `note` replaces the small text of the page, e.g. for an error message.
function menu.go(page, note)
    if not valid(menu.box) then
        return
    end
    local entry = menu.actions
    menu.actions, menu.watch, menu.watch_every, menu.live_note, menu.hold_note, menu.entry = {}, nil, 2, nil, 0, nil
    menu.live_lines = {}
    for a, f in pairs(entry) do
        if menu.keep[a] then
            menu.actions[a] = f
        end
    end
    menu.box:ClearChildren()
    local moved = menu.page ~= page
    menu.page = page
    local ok, title, own_note = pcall(menu.pages[page], menu.box)
    if not ok then
        log("ERROR on menu page %s: %s", page, tostring(title))
        title, own_note = "Multiplayer", "Part of this page could not be loaded. See the log"
    end
    menu.note = note or own_note or ""
    menu.note_text = menu.row(menu.box, menu.label(menu.note, 18))
    menu.holder:SetCategory(FText(title))
    menu.seen = menu.watch and menu.watch()
    if moved then
        log("menu page: %s", page)
    end
end

-- Shows a page, and opens the panel if needed.
function menu.show(page)
    if menu.page then
        menu.go(page)
    elseif valid(menu.anchor_menu) and menu.anchor then
        menu.open(menu.anchor_menu, menu.anchor, page)
    end
end

-- The lobby stays open when its page is closed, so the other menus can be used.
function menu.back()
    if menu.page == "joining" then
        lobby.leave()
        menu.go("join")
        return
    end
    if menu.page == "following" then
        lobby.following = nil
        travel.stop_joining()
    end
    local up = menu.parent[menu.page]
    if up then
        menu.go(up)
    else
        menu.close()
    end
end

function menu.close()
    if valid(menu.holder) then
        menu.holder:RemoveFromParent()
    end
    if valid(menu.hidden) then
        menu.hidden:SetVisibility(menu.hidden_was or 4)
    end
    menu.holder, menu.box, menu.hidden, menu.page, menu.watch, menu.note_text, menu.entry =
        nil, nil, nil, nil, nil, nil, nil
    menu.live_note, menu.live_lines = nil, {}
end

-- Opens the panel inside the current menu widget in place of its button column, so the game's background and input
-- handling stay intact.
function menu.open(widget, anchor_button, page)
    if menu.page then
        menu.close()
    end
    local child, canvas = anchor_button, anchor_button:GetParent()
    while valid(canvas) and valid(canvas:GetParent()) do
        child, canvas = canvas, canvas:GetParent()
    end
    menu.holder = menu.make(menu.HOLDER)
    menu.holder.MainSpacePaddingValue = 1.0
    local slot = canvas:AddChildToCanvas(menu.holder)
    slot:SetAnchors({ Minimum = { X = 0.0, Y = 0.0 }, Maximum = { X = 1.0, Y = 1.0 } })
    slot:SetOffsets({ Left = 0.0, Top = 0.0, Right = 0.0, Bottom = 0.0 })
    slot:SetZOrder(50)
    menu.box = menu.plain("VerticalBox", menu.holder)
    menu.holder.Content_Menu:SetContent(menu.box)
    menu.hidden, menu.hidden_was, menu.owner = child, child:GetVisibility(), widget
    menu.hidden:SetVisibility(1)
    menu.go(page)
    pcall(function()
        menu.holder:Animate_Appearance()
    end)
end

-- Inserts `new` right after `button`. Unreal can only append children, so everything below is removed and added again.
function menu.insert_after(button, new)
    local item, col = button, button:GetParent()
    while valid(col) and not col:GetFullName():find("^VerticalBox ") do
        item, col = col, col:GetParent()
    end
    if not valid(col) then
        error("no button column")
    end
    if item:GetAddress() ~= button:GetAddress() then -- in the pause menu every button has its own ScaleBox
        local sc = StaticConstructObject(find("/Script/UMG.ScaleBox"), new.WidgetTree, FName("SlenderCoop_Scale"))
        sc:SetStretch(item.Stretch)
        local s, like = sc:SetContent(new), button.Slot
        pcall(function()
            s:SetHorizontalAlignment(like.HorizontalAlignment)
            s:SetVerticalAlignment(like.VerticalAlignment)
        end)
        new = sc
    end
    local function look(w)
        local s = w.Slot
        return {
            w = w,
            h = s.HorizontalAlignment,
            v = s.VerticalAlignment,
            rule = s.Size.SizeRule,
            value = s.Size.Value,
            pad = { Left = s.Padding.Left, Top = s.Padding.Top, Right = s.Padding.Right, Bottom = s.Padding.Bottom },
        }
    end
    local after, found = {}, false
    for i = 0, col:GetChildrenCount() - 1 do
        local w = col:GetChildAt(i)
        if found then
            after[#after + 1] = look(w)
        end
        if w:GetAddress() == item:GetAddress() then
            found = true
        end
    end
    local mine = look(item)
    mine.w = new
    for _, x in ipairs(after) do
        col:RemoveChild(x.w)
    end
    table.insert(after, 1, mine)
    for _, x in ipairs(after) do
        local s = col:AddChildToVerticalBox(x.w)
        s:SetSize({ Value = x.value, SizeRule = x.rule })
        s:SetPadding(x.pad)
        s:SetHorizontalAlignment(x.h)
        s:SetVerticalAlignment(x.v)
    end
    return #after
end

-- Hooks clicks on our buttons.
function menu.hooks()
    if menu.hooked then
        return
    end
    menu.hooked = true
    local function queue(ctx)
        local a = ctx:get():GetAddress()
        menu.clicked = a
        -- run on the next frame, because the action may destroy the clicked button
        if menu.actions[a] then
            menu.todo = menu.actions[a]
        end
    end
    core.load(menu.BTN)
    core.load(menu.HOLDER)
    RegisterHook(menu.CLICK, function(ctx)
        try("menu click", queue, ctx)
    end)
    RegisterHook(menu.BACK, function(ctx)
        try("menu back", function()
            if valid(menu.holder) and ctx:get():GetAddress() == menu.holder:GetAddress() then
                menu.todo = menu.back
            end
        end)
    end)
end

-- Adds our button to one of the game's menus.
function menu.attach(widget, anchor, label, page, styled_like)
    menu.done[widget:GetAddress()] = true
    menu.hooks()
    menu.style = (styled_like or anchor).Style
    local b = menu.make(menu.BTN)
    b.Style = menu.style
    b:SetText(FText(label))
    local a = b:GetAddress()
    menu.keep = { [a] = true }
    menu.actions[a] = function()
        menu.open(widget, anchor, lobby.is_open() and "lobby" or page)
    end
    local moved = menu.insert_after(anchor, b)
    menu.anchor_menu, menu.anchor, menu.own_button = widget, anchor, b
    log("added the %s button to %s (%d buttons placed)", label, short_name(widget), moved)
end

-- The main menu while in a lobby ----------------------------------------------
-- While in a lobby, Start Game opens the lobby page and the chapter selection casts votes, so both are renamed and our
-- own button is hidden. The original texts are restored afterwards.

local VISIBLE, COLLAPSED = 0, 1

local original_texts = {} -- button address -> original text
local chapter_page = nil -- the game's chapter selection page

local function chapter_button_text()
    if lobby.everyone_votes() then
        return "Vote for a Chapter"
    end
    return lobby.role() == "host" and "Pick a Chapter" or nil
end

-- Sets a button text, or restores the original if `words` is nil. Compares with the actual text, because the game
-- resets it whenever a page opens.
local function set_button_text(button, words)
    if not valid(button) then
        return
    end
    local key, now = button:GetAddress(), button["Label Text"]:ToString()
    original_texts[key] = original_texts[key] or now
    words = words or original_texts[key]
    if now ~= words then
        button:SetText(FText(words))
    end
end

local function set_chapter_page_title(words)
    if not valid(chapter_page) then
        for _, page in ipairs(FindAllOf("W_SubMenu_ChapterSelect_C") or {}) do
            if valid(page) and page:GetFullName():find("/Engine/Transient", 1, true) then
                chapter_page = page
            end
        end
    end
    local holder = valid(chapter_page) and chapter_page.W_Sub_MenuHolder
    if not valid(holder) then
        return
    end
    words = words or holder.DisplayedTitle:ToString()
    if holder.txt_category.Text:ToString() ~= words then
        holder:SetCategory(FText(words))
    end
end

function menu.update_main_menu()
    local open = lobby.is_open()
    if not open and not menu.shows_lobby then
        return
    end
    local words = open and chapter_button_text() or nil
    set_button_text(prop(menu.anchor_menu, "btn_start"), open and "Lobby" or nil)
    set_button_text(prop(menu.anchor_menu, "btn_chapter"), words)
    set_chapter_page_title(words)
    if open ~= menu.shows_lobby and valid(menu.own_button) then
        menu.own_button:SetVisibility(open and COLLAPSED or VISIBLE)
    end
    menu.shows_lobby = open
end

-- Finding the game's menus ----------------------------------------------------

-- Finds a visible menu that doesn't have our button yet.
function menu.find(class, anchor)
    for _, m in ipairs(FindAllOf(class) or {}) do
        if valid(m) and not menu.done[m:GetAddress()] then
            local b = prop(m, anchor)
            if valid(b) and valid(b:GetParent()) then
                return m, b
            end
        end
    end
end
-- Every frame -----------------------------------------------------------------

local MAX_FAILS = 3

local function attach_button(...)
    local ok, problem = pcall(menu.attach, ...)
    if not ok then
        menu.fails = menu.fails + 1
        log("ERROR: the menu button could not be added: %s", tostring(problem))
    end
    return ok
end

local function update_in_main_menu()
    if valid(menu.anchor_menu) then
        return
    end
    local widget, chapter_button = menu.find("W_SubMenu_Main_C", "btn_chapter")
    if not widget then
        return
    end
    -- directly below Start Game, in the normal button style (Extended Chapters uses its own green one)
    local start = prop(widget, "btn_start")
    local anchor = valid(start) and valid(start:GetParent()) and start or chapter_button
    if attach_button(widget, anchor, "Multiplayer", "root", chapter_button) and lobby.resume() then
        menu.show(lobby.role() == "host" and "lobby" or "joining")
    end
end

local function update_in_game()
    if not valid(menu.anchor_menu) and clock() > (menu.next_find or 0) then
        menu.next_find = clock() + 1.5
        local widget, resume_button = menu.find("W_SlenderEscMenu_C", "btn_Resume")
        if widget then
            attach_button(widget, resume_button, "Co-op", "party")
        end
    elseif menu.page and valid(menu.anchor_menu) and not menu.anchor_menu:IsWidgetActive() then
        menu.close() -- the pause menu was closed while our panel was open
    end
end

-- Rebuilds the open page when the state it shows has changed.
local function refresh_page()
    if not menu.watch or clock() <= (menu.next_watch or 0) then
        return
    end
    menu.next_watch = clock() + menu.watch_every
    if menu.watch() ~= menu.seen then
        if valid(menu.entry) then
            menu.typed = menu.entry:GetText():ToString()
        end
        menu.go(menu.page)
    end
end

local function update_labels()
    if menu.live_note and clock() > math.max(menu.hold_note, menu.next_note or 0) then
        menu.next_note = clock() + 0.1
        try("lobby note", function()
            menu.set_note(menu.live_note())
        end)
    end
    if #menu.live_lines > 0 and clock() > (menu.next_lines or 0) then
        menu.next_lines = clock() + 0.5
        try("live lines", refresh_lines)
    end
    if valid(menu.anchor_menu) and clock() > (menu.next_update or 0) and game.in_main_menu() then
        menu.next_update = clock() + 0.1
        try("main menu in a lobby", menu.update_main_menu)
    end
end

function menu.tick()
    if menu.todo then
        local action = menu.todo
        menu.todo = nil
        try("menu action", action)
    end
    update_labels()
    if clock() < menu.next then
        return
    end
    -- everything below only runs twice a second
    menu.next = clock() + 0.5
    try("steam", steam.tick)
    if not world() or S.travelling then
        return
    end
    if steam.invited and clock() - S.level_loaded_at > 3 and local_pc() then
        local invite = steam.invited
        steam.invited = nil
        try("invite", menu.accept, invite)
    end
    if menu.fails >= MAX_FAILS then
        return
    end
    if game.in_main_menu() then
        update_in_main_menu()
    elseif S.net ~= SOLO then
        update_in_game()
    end
    refresh_page()
end

local function forget()
    for _, name in ipairs({
        "anchor_menu",
        "anchor",
        "own_button",
        "holder",
        "box",
        "hidden",
        "page",
        "watch",
        "live_note",
        "note_text",
    }) do
        menu[name] = nil
    end
    menu.entry, menu.todo, menu.shows_lobby, menu.live_lines = nil, nil, false, {}
    original_texts, chapter_page = {}, nil
    menu.actions, menu.done, menu.keep, menu.fails = {}, {}, {}, 0
end

core.on_new_world(forget)

return menu
