local config = require("config")
local updateManager = require("updateManager")
local authManager = require("voice.authManager")
local audioManager = require("voice.audioManager")
local positionsManager = require("voice.positionsManager")
local gcManager = require("voice.gcManager")
local presenceManager = require("voice.presenceManager")
local accessManager = require("voice.accessManager")
local joinMessageManager = require("voice.joinMessageManager")

local M = {}
local initialized = false

-- Variables
local apiVersion = "1.1.0"
local compatibleApiVersions = {
    "1.x.x"
}

local accessValues = { full = true, listen = true, none = true }
local radioValues = { talkie = true, police = true, cb = true, race = true, off = true, default = true }
local roleValues = { speaker = true, listener = true }

local methods = {}
local methodNames = {}

-- Helpers
local function isCompatibleVersion(version, versions)
    version = version:gsub("^v", "")

    -- Check each version in the list
    for _, v in ipairs(versions) do
        local pattern = v:gsub("^v", "")
        pattern = pattern:gsub("x", "%%d+")
        pattern = pattern:gsub("%.", "%%.")
        pattern = "^" .. pattern .. "$"

        if version:match(pattern) then
            return true
        end
    end

    -- If no match is found, return false
    return false
end

-- raised by the methods, turned into { ok = false, error = code } by the dispatcher
local function fail(code, message)
    error({ apiError = code, message = message }, 0)
end

local function checked(value, err, message)
    if err then fail(err, message) end
    return value
end

local function requireService()
    if not audioManager.isLoggedIn() then
        fail("serviceDown", "The voice chat is currently unavailable on this server")
    end
end

local function isOnServer(player_id)
    local name = MP.GetPlayerName(player_id)
    return name ~= nil and name ~= ""
end

local function playerArg(value)
    if math.type(value) == "float" and value == math.floor(value) then value = math.tointeger(value) end
    if math.type(value) ~= "integer" or value < 0 or value > 2147483647 then
        fail("invalidArgument", "Expected a player id, got " .. tostring(value))
    end
    return value
end

local function requireOnServer(player_id)
    if not isOnServer(player_id) and not positionsManager.existsPlayer(player_id) then
        fail("playerNotFound", "No player with id " .. player_id .. " on this server")
    end
    return player_id
end

local function groupArg(value)
    if type(value) ~= "string" then fail("invalidArgument", "Expected a group id, got " .. tostring(value)) end
    return value
end

local function nameArg(value)
    if not gcManager.isValidName(value) then
        fail("invalidArgument", "The group name must be a string of 1 to 100 characters")
    end
    return value
end

local function optionsArg(value)
    if value == nil then return {} end
    if type(value) ~= "table" then fail("invalidArgument", "Expected an options table, got " .. type(value)) end
    if value.radio ~= nil and not radioValues[value.radio] then
        fail("invalidArgument", "Unknown radio preset " .. tostring(value.radio))
    end
    if value.exclusive ~= nil and type(value.exclusive) ~= "boolean" then
        fail("invalidArgument", "Expected exclusive to be a boolean")
    end
    if value.role ~= nil and not roleValues[value.role] then
        fail("invalidArgument", "Unknown group role " .. tostring(value.role))
    end
    return value
end

local function playerListArg(value)
    if type(value) ~= "table" then fail("invalidArgument", "Expected a list of player ids") end
    local count = 0
    for _ in pairs(value) do count = count + 1 end
    if count ~= #value then fail("invalidArgument", "Expected a list of player ids") end

    local list, seen = {}, {}
    for _, playerId in ipairs(value) do
        local player_id = playerArg(playerId)
        if not seen[player_id] then
            seen[player_id] = true
            list[#list + 1] = player_id
        end
    end
    return list
end

local function requireGroup(groupId)
    local group = gcManager.getGroup(groupId)
    if not group then fail("groupNotFound", "Unknown group " .. groupId) end
    return group
end

local function playerRecord(player_id)
    return {
        id = player_id,
        name = MP.GetPlayerName(player_id),
        connected = presenceManager.isConnected(player_id),
        access = accessManager.get(player_id),
        groupId = gcManager.getPlayerGroup(player_id),
        role = gcManager.getPlayerRole(player_id)
    }
end

local function memberRecords(groupId)
    local members = {}
    for _, player_id in ipairs(gcManager.getMembers(groupId)) do
        members[#members + 1] = { id = player_id, name = MP.GetPlayerName(player_id), role = gcManager.getPlayerRole(player_id) }
    end
    return members
end

local function failure(code, message)
    return Util.JsonEncode({ ok = false, error = code, message = message or code })
end

local function runMethod(name, meta, ...)
    if type(meta) ~= "table" then
        return failure("invalidArgument", "Missing call metadata, update the BeamVoice API wrapper")
    end
    if type(meta.deadline) == "number" and os.time() > meta.deadline then
        return failure("timeout", "The call expired before BeamVoice could run it, nothing was done")
    end

    local method = methods[name]
    local ok, result = pcall(function(...) return Util.JsonEncode({ ok = true, data = method(...) }) end, ...)
    if ok then return result end
    if type(result) == "table" and result.apiError then
        return failure(result.apiError, result.message)
    end
    logger.error("BeamVoice API call " .. logger.format(name, "cyan") .. " failed: " .. tostring(result))
    return failure("unknownError", "Internal BeamVoice error, see the server console")
end

-- Methods
function methods.hello(version)
    if type(version) ~= "string" then fail("invalidArgument", "Expected the API version as a string") end
    return {
        apiVersion = apiVersion,
        compatible = isCompatibleVersion(version, compatibleApiVersions),
        pluginVersion = updateManager.current().label,
        methods = methodNames
    }
end

function methods.getStatus()
    return {
        enabled = audioManager.isLoggedIn(),
        epoch = audioManager.getEpoch(),
        apiVersion = apiVersion,
        pluginVersion = updateManager.current().label,
        playersInVoice = #positionsManager.getPlayerIds()
    }
end

function methods.getCapabilities()
    local serverInfos = authManager.getServerInfos() or {}
    local groupOptions = authManager.hasFeature("group_options")
    return {
        maxPlayers = serverInfos.max_players,
        maxGroups = serverInfos.audio_channels,
        audioEffects = serverInfos.audio_effects == true,
        radioSfx = serverInfos.radio_sfx,
        groupRadio = groupOptions and gcManager.radioPresetError() == nil,
        groupOptions = groupOptions,
        groupRoles = authManager.hasFeature("group_roles"),
        groupBatch = authManager.hasFeature("group_batch"),
        voiceAccessListen = authManager.hasFeature("voice_access"),
        presence = authManager.hasFeature("presence"),
        speakingState = presenceManager.speakingStateEnabled(),
        voiceKeys = config.api ~= nil and config.api.voice_keys == true
    }
end

function methods.isInVoice(playerId)
    return positionsManager.existsPlayer(playerArg(playerId))
end

function methods.getVoicePlayers()
    local players = {}
    for _, player_id in ipairs(positionsManager.getPlayerIds()) do
        players[#players + 1] = playerRecord(player_id)
    end
    return players
end

function methods.getPlayerInfo(playerId)
    local player_id = requireOnServer(playerArg(playerId))
    local info = playerRecord(player_id)
    info.inVoice = positionsManager.existsPlayer(player_id)
    return info
end

function methods.isSpeaking(playerId)
    local player_id = playerArg(playerId)
    if not presenceManager.speakingStateEnabled() then
        fail("featureDisabled", "Speaking state is off in the BeamVoice config (api.speaking_state)")
    end
    return presenceManager.isSpeaking(player_id)
end

function methods.getSpeakingPlayers()
    if not presenceManager.speakingStateEnabled() then
        fail("featureDisabled", "Speaking state is off in the BeamVoice config (api.speaking_state)")
    end
    return presenceManager.getSpeakingPlayers()
end

function methods.setVoiceAccess(playerId, access)
    local player_id = playerArg(playerId)
    if not accessValues[access] then fail("invalidArgument", "Expected access to be \"full\", \"listen\" or \"none\"") end
    requireOnServer(player_id)
    return checked(audioManager.setVoiceAccess(player_id, access))
end

function methods.getVoiceAccess(playerId)
    return accessManager.get(requireOnServer(playerArg(playerId)))
end

function methods.promptJoin(playerId)
    local player_id = playerArg(playerId)
    requireService()
    requireOnServer(player_id)
    if positionsManager.existsPlayer(player_id) then
        fail("alreadyInVoice", "Player " .. player_id .. " is already in the voice chat")
    end
    if accessManager.get(player_id) == "none" then
        fail("accessDenied", "Player " .. player_id .. " is not allowed to use the voice chat")
    end
    joinMessageManager.sendDialog(player_id)
    return true
end

function methods.createGroup(name, options)
    nameArg(name)
    options = optionsArg(options)
    requireService()
    return checked(gcManager.createGroup(name, { radio = options.radio, exclusive = options.exclusive }))
end

function methods.deleteGroup(groupId)
    groupArg(groupId)
    requireService()
    return checked(gcManager.deleteGroup(groupId))
end

function methods.renameGroup(groupId, name)
    groupArg(groupId)
    nameArg(name)
    requireService()
    return checked(gcManager.renameGroup(groupId, name))
end

function methods.setGroupOptions(groupId, options)
    groupArg(groupId)
    if type(options) ~= "table" then fail("invalidArgument", "Expected an options table") end
    options = optionsArg(options)
    requireService()
    return checked(gcManager.setGroupOptions(groupId, { radio = options.radio, exclusive = options.exclusive }))
end

function methods.addToGroup(groupId, playerId, options)
    groupArg(groupId)
    local player_id = playerArg(playerId)
    options = optionsArg(options)
    requireService()
    requireOnServer(player_id)
    return checked(gcManager.addPlayer(groupId, player_id, options.role))
end

function methods.addPlayersToGroup(groupId, playerIds, options)
    groupArg(groupId)
    local list = playerListArg(playerIds)
    options = optionsArg(options)
    requireService()
    requireGroup(groupId)

    local onServer, missing = {}, {}
    for _, player_id in ipairs(list) do
        if isOnServer(player_id) or positionsManager.existsPlayer(player_id) then
            onServer[#onServer + 1] = player_id
        else
            missing[#missing + 1] = { id = player_id, error = "playerNotFound" }
        end
    end

    local result = checked(gcManager.addPlayers(groupId, onServer, options.role))
    for _, failed in ipairs(missing) do result.failed[#result.failed + 1] = failed end
    return result
end

function methods.removeFromGroup(groupId, playerId)
    groupArg(groupId)
    local player_id = playerArg(playerId)
    requireService()
    requireOnServer(player_id)
    return checked(gcManager.removePlayer(groupId, player_id))
end

function methods.getGroups()
    local list = {}
    for _, groupId in ipairs(gcManager.getGroupIds()) do
        local group = gcManager.getGroup(groupId)
        list[#list + 1] = {
            id = groupId,
            name = group.name,
            radio = group.radio,
            exclusive = group.exclusive,
            memberCount = #gcManager.getMembers(groupId)
        }
    end
    return list
end

function methods.getGroup(groupId)
    groupArg(groupId)
    local group = requireGroup(groupId)
    return {
        id = groupId,
        name = group.name,
        radio = group.radio,
        exclusive = group.exclusive,
        members = memberRecords(groupId)
    }
end

for name in pairs(methods) do methodNames[#methodNames + 1] = name end
table.sort(methodNames)

-- Functions
local function init()
    logger.debug("Initializing API Manager...")
    if initialized then return true end

    for _, name in ipairs(methodNames) do
        local handlerName = "BeamVoiceAPI_" .. name .. "Handler"
        _G[handlerName] = function(meta, ...) return runMethod(name, meta, ...) end
        MP.RegisterEvent("BeamVoiceAPI:" .. name, handlerName)
    end

    initialized = true
    return true
end

-- Exports
M.init = init

return M