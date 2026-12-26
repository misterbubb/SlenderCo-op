-- Messages between players, sent through the unused text chat of the underlying shooter framework.
--
-- messages.from_host.<verb> = function(rest)                    received by clients
-- messages.from_client.<verb> = function(rest, player_state)    received by the host

local core = require("core")
local game = require("engine.game")
local hooks = require("engine.hooks")

local log, try, valid = core.log, core.try, core.valid
local local_pc, controllers = game.local_pc, game.controllers

local messages = { from_host = {}, from_client = {} }

local PREFIX = "~SC1~"
local FREQUENT = { me = true, rec = true } -- too frequent to log

function messages.to_client(pc, text)
    local ps = pc.PlayerState
    if valid(ps) then
        try("message to client", function()
            ps:Client_SendMessage(PREFIX .. text, nil, 0)
        end)
    end
end

function messages.to_all_clients(text)
    for _, c in ipairs(controllers()) do
        if not c.is_local then
            messages.to_client(c.pc, text)
        end
    end
end

function messages.to_host(text)
    local pc = local_pc()
    local ps = pc and pc.PlayerState
    -- while connecting there is only a plain engine PlayerState, which can't send messages
    if valid(ps) and not ps:GetFullName():find("^PlayerState ") then
        try("message to host", function()
            ps:Server_SendMessage(PREFIX .. text, nil, 0)
        end)
    end
end

local function listen(function_name, handlers, sender)
    RegisterHook("/Script/ProjectX.ProjectXPlayerState:" .. function_name, function(context, message)
        try("message", function()
            local text = message:get():ToString()
            if text:sub(1, #PREFIX) ~= PREFIX then
                return
            end
            local verb, rest = text:sub(#PREFIX + 1):match("^(%w+)|?(.*)$")
            if not FREQUENT[verb] then
                log("message from %s: %s|%s", sender, tostring(verb), tostring(rest))
            end
            local handler = handlers[verb]
            if handler then
                handler(rest, context:get())
            end
        end)
    end)
end
listen("Server_SendMessage", messages.from_client, "client")
listen("Client_SendMessage", messages.from_host, "host")

-- The game prints chat messages on screen. Nothing else uses the chat, so the box is simply emptied.
hooks.after("/Game/Blueprints/UI/Vivox/W_ChatBox.W_ChatBox_C:MessageReceived", "hidden chat", function(context)
    local box = context:get()
    box:SetRenderOpacity(0.0)
    box.ChatScrollBox:ClearChildren()
end, true)

return messages
