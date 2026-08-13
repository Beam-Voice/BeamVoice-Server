pluginPath = debug.getinfo(1).source:gsub("\\", "/"):match("(.+)/main.lua")

logger = require("logManager")
local config = require("config")
logger.setEnableDebugging(MP.Get(MP.Settings.Debug) or config.debug or false)
local http = require("http")
local authManager = require("voice.authManager")
local audioManager = require("voice.audioManager")
local apiManager = require("voice.apiManager")
local gcManager = require("voice.gcManager")

local joinMessageManager = require("voice.joinMessageManager")

-- Variables
local audioNode = "" -- Audio Node url
serverMap = (MP.Get(MP.Settings.Map) or "/levels/gridmap_v2/info.json"):gsub('/levels/', ''):gsub('/info.json', '')
messagePrefix = "^r[^6^lBeamVoice^r] "

-- Auth Process
function authenticateServer()
    local serverKey = config.key or ""
    if serverKey == "" or not authManager.isValidUUIDv4(serverKey) then
        local coloredPath = logger.format("configs/BeamVoice.toml", "purple")
        logger.error(logger.format("Invalid server key provided.", "red") .. " Please set the 'key' variable in the \"" .. coloredPath .. "\" file. Shutting down the plugin...")
        return false
    end

    if not authManager.auth(serverKey) then
        logger.error(logger.format("Failed to authenticate with the Beam Voice service. Shutting down the plugin...", "red"))
        return false
    end

    if not audioManager.init() then
        logger.error(logger.format("Failed to initialize the audio manager.", "red"))
        return false
    end

    if not apiManager.init() then
        logger.error(logger.format("Failed to initialize the API manager.", "red"))
        return false
    end

    if not gcManager.init() then
        logger.error(logger.format("Failed to initialize the Group Chat manager.", "red"))
        return false
    end
    return true
end

function reauthenticateServer()
    audioManager.disable("Reconnecting to the audio node to apply the updated configuration...",
        "Voice chat is restarting to apply new settings...")
    return authenticateServer()
end

-- key/distance/audio live in the auth token, so applying them means reconnecting
config.onChange({ "key", "distance", "audio" }, function(changedPaths)
    local coloredPaths = {}
    for i, path in ipairs(changedPaths) do coloredPaths[i] = logger.format(path, "purple") end
    logger.info("Change(s) to " .. table.concat(coloredPaths, ", ") .. " need a reconnection to the audio node, applying them now...")
    if reauthenticateServer() then
        logger.info("Reconnected to the audio node, all changes applied.")
    else
        logger.error("Automatic reconnection failed. Fix the issue above, then save the config again or run " .. logger.format("voice reauth", "cyan") .. ".")
    end
end)

if not authenticateServer() then
    logger.error(logger.format("Server authentication failed. Shutting down the plugin.", "red"))
    return false
end
joinMessageManager.init()

-- Event Handlers
function BeamVoiceOnChatMessageHandler(player_id, _, message)
    if message == "/vc" or message == "/voice" then
        if not audioManager.isPlayerAuthenticated(player_id) then
            local success, token = audioManager.authPlayer(player_id)
            if success then
                MP.SendChatMessage(player_id, messagePrefix .. "You just joined the voice chat !")
                MP.TriggerClientEvent(player_id, "BeamVoice_openLink", "https://audio.beamvoice.net/?token=" .. token)
            end
        else
            local success = audioManager.removePlayer(player_id)
            if success then
                MP.SendChatMessage(player_id, messagePrefix .. "You just left the voice chat !")
            else
                MP.SendChatMessage(player_id, messagePrefix .. "Failed to leave the voice chat.")
            end
        end
        return 1
    end
end
MP.RegisterEvent("onChatMessage", "BeamVoiceOnChatMessageHandler")

function BeamVoiceOnConsoleInputHandler(cmd)
    if cmd:sub(1, 5) ~= "voice" then
        return nil
    end

    if cmd == "voice reauth" then
        if reauthenticateServer() then
            return logger.format("Re-authentication successful!", "green")
        else
            return logger.format("Re-authentication failed. Please check the server key and your connection to the Beam Voice service.", "red")
        end
    end

    if cmd == "voice status" then
        if audioManager.isLoggedIn() then
            return logger.format("Audio Manager is currently enabled.", "green")
        else
            return logger.format("Audio Manager is currently disabled.", "red")
        end
    end
end
MP.RegisterEvent("onConsoleInput", "BeamVoiceOnConsoleInputHandler")