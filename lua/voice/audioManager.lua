local http = require("http")

local authManager = require("voice.authManager")
local positionsManager = require("voice.positionsManager")
local speakingManager = require("voice.speakingManager")
local inputManager = require("voice.inputManager")
local gcManager = require("voice.gcManager")
local presenceManager = require("voice.presenceManager")
local accessManager = require("voice.accessManager")
local eventManager = require("voice.eventManager")
local asyncHttp = require("impl.asyncHttp")
local setTimeout = require("impl.setTimeout")
local socket = require("libs.socket")

local M = {}

-- Variables
local positionsHttpClient = nil
local positionsHttpUrl = nil
local loggedIn = false
local announcedUp = false
local pendingReauth = nil -- the scheduled retry, dropped once the service is up
local downReason = nil -- why the voice chat went down, for voice doctor
local downAt = 0
local epoch = 0 -- +1 on every successful node /auth
local positionsRequest = nil -- { seq, epoch, sentAt } of the last /positions request
local positionsRoundTrip = nil -- seconds, last successful /positions request
local joinAttempts = {} -- [player_id] = time of the last join attempt
local accessUnsynced = {} -- [player_id] = true while the node may have missed the last access change
local lastPositionsReply = 0
local maxFailureSeconds = 5
local reauthAfterSeconds = 60
local maxReauthAfterSeconds = 300
local reauthDelaySeconds = reauthAfterSeconds -- doubles after each failed retry
local positionsTimeoutSeconds = 5
local joinCooldownSeconds = 3
local lastPositionsSend = 0
local pollIntervalMs = 25
local positionsTimer = "BeamVoiceInternal:positionsTimer"

-- Helpers
local function toStr(v)
    if type(v) == "table" then return Util.JsonEncode(v) end
    if type(v) == "string" then return v end
    return tostring(v)
end

-- Functions
local function exitVoice(player_id, reason)
    if not positionsManager.existsPlayer(player_id) then return false end
    positionsManager.markChanged(player_id)
    speakingManager.removePlayer(player_id)
    presenceManager.removePlayer(player_id)
    gcManager.removeMembership(player_id)
    positionsManager.removePlayer(player_id)
    inputManager.removePlayer(player_id)
    accessUnsynced[player_id] = nil

    -- the node drops timed out players by itself
    local success = true
    if loggedIn and reason ~= "timeout" and reason ~= "serviceDown" then
        local headers = {
            ["Authorization"] = "Bearer " .. authManager.getToken()
        }

        local response, code
        success, response, code = http.post("http://" .. authManager.getServerInfos().http_url .. "/leave", headers, {
            playerid = player_id
        })

        if success then
            logger.info("Player " .. logger.format(MP.GetPlayerName(player_id), "cyan") .. " left the voice chat.")
        else
            logger.error("Failed to remove player " .. logger.format(MP.GetPlayerName(player_id), "cyan") .. " from the audio node: " .. (toStr(response) or "No response") .. logger.format(" (HTTP " .. tostring(code) .. ")", "red"))
        end
    end

    eventManager.emit("playerLeftVoice", player_id, reason)
    return success
end

local function resetVoiceState()
    inputManager.reset()
    gcManager.reset()
    for _, player_id in ipairs(positionsManager.getPlayerIds()) do
        exitVoice(player_id, "serviceDown")
    end
    positionsManager.clearPositions()
    presenceManager.clear()
    speakingManager.clear()
end

local function goDown()
    loggedIn = false
    downAt = socket.gettime()
    if announcedUp then
        announcedUp = false
        eventManager.emit("serviceStateChanged", false, epoch)
    end
    resetVoiceState()
end

local function serviceReady()
    announcedUp = true
    pendingReauth = nil
    downReason = nil
    reauthDelaySeconds = reauthAfterSeconds
    eventManager.emit("serviceStateChanged", true, epoch)
end

local function loginAudioNode()
    local headers = {
        ["Authorization"] = "Bearer " .. authManager.getToken()
    }

    logger.debug("Logging in to the audio node...")

    local success, response, code = http.post("http://" .. authManager.getServerInfos().http_url .. "/auth", headers, {})

    if success then
        -- the node starts its interval at /auth
        lastPositionsSend = socket.gettime()
        epoch = epoch + 1
        authManager.setNodeFeatures(type(response) == "table" and response.features or nil)
        resetVoiceState()
        logger.info(logger.format("Logged in to the audio node successfully!", "green"))
        MP.SendChatMessage(-1, messagePrefix .. "^bVoice chat is enabled on this server! Use ^6/vc ^bto join the voice chat.")
        loggedIn = true
        return true
    end

    logger.error(logger.format("Failed to log in to the audio node: " .. (toStr(response) or "No response") .. " (HTTP " .. code .. ")", "red"))
    if type(code) == "number" then
        downReason = "the audio node refused the login: " .. (type(response) == "table" and response.error or toStr(response)) .. " (HTTP " .. code .. ")"
    else
        downReason = "the audio node did not answer the login (" .. tostring(code) .. ")"
    end
    return false
end

local function logoutAudioNode()
    if not loggedIn then return true end

    local headers = {
        ["Authorization"] = "Bearer " .. authManager.getToken()
    }

    logger.debug("Logging out of the audio node...")

    local success, response, code = http.post("http://" .. authManager.getServerInfos().http_url .. "/shutdown", headers, {})

    if success then
        logger.info(logger.format("Successfully logged out of the audio node!", "green"))
        return true
    end

    logger.error(logger.format("Failed to log out of the audio node: " .. (toStr(response) or "No response") .. " (HTTP " .. code .. ")", "red"))
    return false
end

local function disableAudioManager(logMessage, chatMessage)
    logger.warning(logMessage or "Disabling Audio Manager due to previous errors...")
    MP.SendChatMessage(-1, messagePrefix .. "^c" .. (chatMessage or "Voice chat has been temporarily disabled due to issues."))
    MP.CancelEventTimer(positionsTimer)
    if positionsHttpClient then
        positionsHttpClient:close()
        positionsHttpClient = nil
    end
    inputManager.stop()
    goDown()
    return true
end

-- a full auth, the auth server may hand out another node
local function scheduleReauth()
    if loggedIn or pendingReauth then return end
    local pending = {}
    pendingReauth = pending
    local delay = reauthDelaySeconds
    pending.dueAt = socket.gettime() + delay
    reauthDelaySeconds = math.min(delay * 2, maxReauthAfterSeconds)
    logger.info(logger.format("Will try to re-auth the audio manager after a cooldown of " .. delay .. " seconds...", "yellow"))
    setTimeout(delay * 1000, function()
        if pendingReauth ~= pending then return end
        pendingReauth = nil
        if loggedIn then return end
        logger.info(logger.format("Re-enabling audio manager after cooldown...", "green"))
        authenticateServer()
    end)
end

local function authPlayer(player_id, access)
    if not loggedIn then return false end

    positionsManager.addPlayer(player_id)

    local headers = {
        ["Authorization"] = "Bearer " .. authManager.getToken()
    }

    -- nil when BeamMP has no identifiers for the player (guest)
    local identifiers = MP.GetPlayerIdentifiers(player_id)

    local success, response, code = http.post("http://" .. authManager.getServerInfos().http_url .. "/join", headers, {
        playerid = player_id,
        beammp_id = (identifiers and identifiers.beammp) or -1,
        name = MP.GetPlayerName(player_id),
        map = serverMap,
        access = access == "listen" and "listen" or nil
    })

    if success and response and type(response.token) == "string" then
        logger.info("Player " .. logger.format(MP.GetPlayerName(player_id), "cyan") .. " joined the voice chat!")
        positionsManager.markChanged(player_id)
        presenceManager.addPlayer(player_id, authManager.hasFeature("presence"))
        eventManager.emit("playerJoinedVoice", player_id)
        return true, response.token
    end

    positionsManager.removePlayer(player_id)
    if code == 400 then
        logger.warning("Player " .. logger.format(MP.GetPlayerName(player_id), "cyan") .. " failed to join the voice chat: " .. (response and response.error or "Unknown error"))
        MP.SendChatMessage(player_id, messagePrefix .. "^cYou are already in the voice chat!")
        return false
    end

    if code == 403 and response and response.error == "Server full" then
        logger.warning("Player " .. logger.format(MP.GetPlayerName(player_id), "cyan") .. " failed to join the voice chat: Server is full")
        MP.SendChatMessage(player_id, messagePrefix .. "^cThe voice chat is currently full. Please try again later.")
        return false
    end

    logger.error("Failed to authenticate player " .. logger.format(MP.GetPlayerName(player_id), "cyan") .. " with the audio node: " .. (toStr(response) or "No response") .. logger.format(" (HTTP " .. tostring(code) .. ")", "red"))
    MP.SendChatMessage(player_id, messagePrefix .. "^cFailed to join the voice chat, please try again later.")
    return false
end

-- shared by /vc, the join dialog and promptJoin
local function requestJoin(player_id)
    if positionsManager.existsPlayer(player_id) then return false end

    local now = socket.gettime()
    if joinAttempts[player_id] and now - joinAttempts[player_id] < joinCooldownSeconds then return false end
    joinAttempts[player_id] = now

    if not loggedIn then
        MP.SendChatMessage(player_id, messagePrefix .. "^cVoice chat is currently unavailable on this server.")
        return false
    end

    local access = accessManager.get(player_id)
    if access == "none" then
        MP.SendChatMessage(player_id, messagePrefix .. "^cYou are not allowed to use the voice chat on this server.")
        return false
    end
    -- fail closed: a node that cannot enforce listen only must not let the player talk
    if access == "listen" and not authManager.hasFeature("voice_access") then
        MP.SendChatMessage(player_id, messagePrefix .. "^cVoice chat is temporarily unavailable for you on this server.")
        return false
    end

    local success, token = authPlayer(player_id, access)
    if not success then return false end

    MP.SendChatMessage(player_id, messagePrefix .. "You just joined the voice chat !")
    MP.TriggerClientEvent(player_id, "BeamVoice_openLink", "https://audio.beamvoice.net/?token=" .. token)
    return true
end

local function sendPlayerAccess(player_id, access)
    local headers = {
        ["Authorization"] = "Bearer " .. authManager.getToken()
    }

    local success, response, code = http.post("http://" .. authManager.getServerInfos().http_url .. "/player_access", headers, {
        playerid = player_id,
        access = access
    })
    if success then return true end
    return nil, gcManager.nodeError(response, code)
end

local function setVoiceAccess(player_id, access)
    local previous = accessManager.get(player_id)
    local retry = accessUnsynced[player_id] == true
    if previous == access and not retry then return true end
    local inVoice = positionsManager.existsPlayer(player_id)
    local canListen = authManager.hasFeature("voice_access")
    if loggedIn and access == "listen" and not canListen then
        return nil, "unsupported", "The audio node does not support listen only access yet"
    end

    -- stored first, so it still applies at the next join if the node call fails
    if accessManager.set(player_id, access) then
        logger.info("Voice access of player " .. logger.format(MP.GetPlayerName(player_id), "cyan") .. " set to " .. access .. ".")
    end
    if loggedIn and inVoice and canListen and (access == "listen" or (access == "full" and (previous == "listen" or retry))) then
        local ok, err, message = sendPlayerAccess(player_id, access)
        accessUnsynced[player_id] = not ok or nil
        if not ok then return nil, err, message end
    end
    if access == "none" and inVoice then
        exitVoice(player_id, "kicked")
        MP.SendChatMessage(player_id, messagePrefix .. "^cYou are not allowed to use the voice chat on this server.")
    end
    return true
end

local function init()
    logger.info("Initializing Audio Manager...")

    local serverInfos = authManager.getServerInfos()
    if not serverInfos then
        logger.error(logger.format("Failed to initialize Audio Manager: missing server infos", "red"))
        return false
    end

    logger.info("The voice chat positions will be updated every " .. logger.format(serverInfos.min_update_interval .. "ms", "cyan"))
    if serverInfos.max_players < MP.Get(MP.Settings.MaxPlayers) then
        logger.warning("The audio node allows up to " .. logger.format(serverInfos.max_players, "cyan") .. " players, but the server max player count is set to " .. logger.format(MP.Get(MP.Settings.MaxPlayers), "cyan") .. ".")
    end

    -- Login trough the audio node
    if not loginAudioNode() then
        -- the new token superseded the old login (main.lua hot reload while up)
        if loggedIn or positionsHttpClient then disableAudioManager() end
        return false
    end
    positionsManager.init()
    inputManager.init()

    -- Create HTTP client for position updates, a new auth can hand out another node
    if positionsHttpClient and positionsHttpUrl ~= serverInfos.http_url then
        positionsHttpClient:close()
        positionsHttpClient = nil
    end
    if not positionsHttpClient then
        positionsHttpClient = asyncHttp.fromUrl(serverInfos.http_url, { timeout = positionsTimeoutSeconds })
        positionsHttpUrl = serverInfos.http_url
        local ok, err = positionsHttpClient:startConnect()
        if not ok then
            logger.error(logger.format("Failed to connect to audio node HTTP: " .. (err or "unknown error"), "red"))
            downReason = "could not connect to the audio node (" .. (err or "unknown error") .. ")"
            disableAudioManager()
            return false
        end
    end
    inputManager.start(serverInfos)
    lastPositionsReply = socket.gettime()

    -- Register Events
    MP.RegisterEvent("onShutdown", "BeamVoiceServerShutdownHandler")

    -- Start functions loop
    MP.RegisterEvent(positionsTimer, "BeamVoicePositionUpdateTimerHandler")
    MP.CancelEventTimer(positionsTimer)
    MP.CreateEventTimer(positionsTimer, math.min(pollIntervalMs, serverInfos.min_update_interval))

    logger.info("Audio Manager Initialized")
    return true
end

local function handlePositionsReply(response, request)
    speakingManager.update(response.speaking)

    local speaking = response.speaking
    if type(speaking) == "table" and type(speaking.groups) == "table" then
        local listeners = type(response.listeners) == "table" and response.listeners or nil
        gcManager.reconcile(speaking.groups, listeners, request.seq)
    end
    presenceManager.update(response, request.seq, authManager.hasFeature("presence"))
    positionsManager.pruneChanges(request.seq)
end

local function handlePositionsResult(serverInfos, result, request)
    if not request or request.epoch ~= epoch then return end

    local success, response, code = result.ok, result.body, result.code

    if success and type(response) == "table" then
        handlePositionsReply(response, request)
    end

    if success then
        lastPositionsReply = socket.gettime()
        positionsRoundTrip = lastPositionsReply - request.sentAt
        return
    end

    if code == 429 then
        lastPositionsReply = socket.gettime()
        local retryAfter = type(response) == "table" and response.retry_after_ms or "?"
        logger.debug("Rate limited by the audio node (" .. tostring(retryAfter) .. "ms too early), skipping this update")
        return
    end

    local errorName = type(response) == "table" and response.error or nil

    if code == 401 and (errorName == "Stale server JWT" or errorName == "Server JWT was revoked") then
        logger.error(logger.format("Another server instance has logged in with the same token!", "red"))
        logger.warning(logger.format("If you belive this is an error, please rotate your auth key.", "red"))
        logger.warning("If you are running multiple server instances for the same game, make sure each one has its own unique auth token.")
        downReason = "another server instance logged in with the same key (" .. errorName .. "), give each server its own key (https://beamvoice.net)"
        disableAudioManager()
        return
    end

    if code == 401 then
        logger.error(logger.format("Failed to send positions data to the audio node (Not authenticated, retrying to authenticate...)", "red"))
        goDown()
        downReason = "the audio node lost this server's login (HTTP 401), it logs in again 30 seconds later"
        MP.SendChatMessage(-1, messagePrefix .. "^cVoice chat has been temporarily disabled due to issues. Should be back shortly...")
        setTimeout(30 * 1000, function()
            if loggedIn or not positionsHttpClient then return end
            logger.info(logger.format("Attempting to re-authenticate with the audio node...", "yellow"))
            if not loginAudioNode() then
                logger.error(logger.format("Re-authentication failed, disabling audio manager.", "red"))
                disableAudioManager()
                scheduleReauth()
            else
                lastPositionsReply = socket.gettime()
                serviceReady()
            end
        end)
        return
    end

    if code == 502 or code == 0 then
        if result.err then logger.debug("Position update failed: " .. tostring(result.err)) end
        if socket.gettime() - lastPositionsReply > maxFailureSeconds then
            logger.error(logger.format("Audio node is unavailable for more than " .. maxFailureSeconds .. " seconds, disabling audio manager.", "red"))
            downReason = "the audio node did not answer for more than " .. maxFailureSeconds .. " seconds (" .. (result.err or ("HTTP " .. code)) .. ")"
            disableAudioManager()
            scheduleReauth()
        end
        return
    end

    lastPositionsReply = socket.gettime()
    if type(response) == "string" then
        logger.debugWarning(logger.format("Failed to send positions data to the audio node: " .. response .. " (HTTP " .. code .. ")", "red"))
    else
        logger.error(logger.format("Failed to send positions data to the audio node: " .. (toStr(response) or "No response") .. " (HTTP " .. code .. ")", "red"))
    end
end

-- Events Handlers
function BeamVoicePositionUpdateTimerHandler()
    local serverInfos = authManager.getServerInfos()
    if not serverInfos then return end
    if not loggedIn or not positionsHttpClient then return end

    inputManager.poll()

    local result = positionsHttpClient:poll()
    if result then
        handlePositionsResult(serverInfos, result, positionsRequest)
        if not loggedIn or not positionsHttpClient then return end
    end

    if positionsHttpClient:busy() then return end
    local now = socket.gettime()
    if (now - lastPositionsSend) * 1000 < serverInfos.min_update_interval then return end
    lastPositionsSend = now
    for _, player_id in ipairs(positionsManager.checkForTimeouts()) do
        exitVoice(player_id, "timeout")
    end

    local headers = {
        ["Authorization"] = "Bearer " .. authManager.getToken()
    }
    positionsRequest = { seq = positionsManager.nextRequest(), epoch = epoch, sentAt = now }
    local started, err = positionsHttpClient:postJson("/positions", headers, {
        positions = positionsManager.getPositions()
    })
    if not started then
        handlePositionsResult(serverInfos, { ok = false, code = 0, err = err }, positionsRequest)
        return
    end

    result = positionsHttpClient:poll()
    if result then handlePositionsResult(serverInfos, result, positionsRequest) end
end

function BeamVoicePlayerDisconnectHandler(player_id)
    exitVoice(player_id, "disconnected")
    accessManager.clearPlayer(player_id)
    joinAttempts[player_id] = nil
end

function BeamVoiceServerShutdownHandler()
    if positionsHttpClient then
        positionsHttpClient:close()
        positionsHttpClient = nil
    end
    inputManager.stop()
    logoutAudioNode()
end

-- Exports
M.init = init
M.disable = disableAudioManager
M.scheduleReauth = scheduleReauth
M.serviceReady = serviceReady
M.requestJoin = requestJoin
M.removePlayer = exitVoice
M.setVoiceAccess = setVoiceAccess

M.isPlayerAuthenticated = function(player_id) return positionsManager.existsPlayer(player_id) end
M.isLoggedIn = function() return loggedIn end
M.getEpoch = function() return epoch end
M.getDownReason = function() return downReason end
M.getDownAt = function() return downAt end
M.getReauthIn = function() return pendingReauth and math.max(0, pendingReauth.dueAt - socket.gettime()) end
M.getPositionsTiming = function() return socket.gettime() - lastPositionsReply, positionsRoundTrip end

return M