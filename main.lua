pluginPath = debug.getinfo(1).source:gsub("\\", "/"):match("(.+)/main.lua")

logger = require("logManager")
local config = require("config")
logger.setEnableDebugging(MP.Get(MP.Settings.Debug) or config.debug or false)
local http = require("http")
local authManager = require("voice.authManager")
local audioManager = require("voice.audioManager")
local apiManager = require("voice.apiManager")
local updateManager = require("updateManager")
local consoleManager = require("consoleManager")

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
        logger.error(logger.format("Invalid server key provided.", "red") .. " Please set the 'key' variable in the \"" .. coloredPath .. "\" file.")
        return false
    end

    local authenticated, retry = authManager.auth(serverKey)
    if not authenticated then
        logger.error(logger.format("Failed to authenticate with the Beam Voice service.", "red"))
        if retry then audioManager.scheduleReauth() end
        return false
    end

    if not audioManager.init() then
        logger.error(logger.format("Failed to initialize the audio manager.", "red"))
        audioManager.scheduleReauth()
        return false
    end

    audioManager.serviceReady()
    return true
end

function reauthenticateServer()
    audioManager.disable("Reconnecting to the audio node to apply the updated configuration...",
        "Voice chat is restarting to apply new settings...")
    return authenticateServer()
end

-- key/distance/audio live in the auth token, so applying them means reconnecting
-- keyed, so a hot reload of this file replaces it
config.onChange({ "key", "distance", "audio" }, function(changedPaths)
    local coloredPaths = {}
    for i, path in ipairs(changedPaths) do coloredPaths[i] = logger.format(path, "purple") end
    logger.info("Change(s) to " .. table.concat(coloredPaths, ", ") .. " need a reconnection to the audio node, applying them now...")
    if reauthenticateServer() then
        logger.info("Reconnected to the audio node, all changes applied.")
    else
        logger.error("Automatic reconnection failed. Fix the issue above, then save the config again or run " .. logger.format("voice reauth", "cyan") .. ".")
    end
end, "reauth")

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
            return logger.format("Audio Manager is currently disabled.", "red") .. " Run " .. logger.format("voice doctor", "cyan") .. " to see why."
        end
    end

    if cmd == "voice players" then
        return consoleManager.players()
    end

    if cmd == "voice doctor" then
        return consoleManager.doctor()
    end

    if cmd == "voice version" then
        local client, clientOk = updateManager.describeClient()
        return logger.format(updateManager.describe(), "cyan") .. "\n" .. logger.format(client, clientOk and "cyan" or "red")
    end

    local updateArg = cmd:match("^voice update%s*(%a*)$")
    if updateArg then
        if updateArg ~= "" and updateArg ~= "check" and updateArg ~= "force" then
            return "Usage: voice update [check|force]"
        end
        return updateManager.run(updateArg)
    end

    if cmd:sub(1, 5) == "voice" then
        return "BeamVoice commands: voice status, voice players, voice doctor, voice reauth, voice version, voice update [check|force]"
    end
end
MP.RegisterEvent("onConsoleInput", "BeamVoiceOnConsoleInputHandler")

-- Event Handlers
function BeamVoiceOnChatMessageHandler(player_id, _, message)
    if message == "/vc" or message == "/voice" then
        if not audioManager.isPlayerAuthenticated(player_id) then
            audioManager.requestJoin(player_id)
        else
            local success = audioManager.removePlayer(player_id, "left")
            if success then
                MP.SendChatMessage(player_id, messagePrefix .. "You just left the voice chat !")
            else
                MP.SendChatMessage(player_id, messagePrefix .. "Failed to leave the voice chat.")
            end
        end
        return 1
    end
end

-- before the auth, so they answer while the voice chat is down
apiManager.init()
joinMessageManager.init()
MP.RegisterEvent("onChatMessage", "BeamVoiceOnChatMessageHandler")
MP.RegisterEvent("onPlayerDisconnect", "BeamVoicePlayerDisconnectHandler")

logger.info("Starting " .. logger.format(updateManager.describe(), "cyan"))
local checked, client, clientOk = pcall(updateManager.describeClient)
if not checked then
    logger.error("Could not check the BeamVoice client mod: " .. tostring(client))
elseif not clientOk then
    logger.error(logger.format(client, "red"))
end
updateManager.startChecks()

-- a reload while up keeps the running login when the auth fails
if not authenticateServer() and not audioManager.isLoggedIn() then
    logger.error(logger.format("Server authentication failed, the voice chat is disabled.", "red") .. " Fix the issue above, then save the config again or run " .. logger.format("voice reauth", "cyan") .. ".")
end
