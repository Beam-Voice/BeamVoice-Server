local http = require("http")
local config = require("config")
local authManager = require("voice.authManager")
local positionsManager = require("voice.positionsManager")
local eventManager = require("voice.eventManager")

local M = {}

-- Variables
local groupCounter = 0 -- API group ids are never reused, not even after a re-auth
local groups = {} -- [groupId] = { number, nodeId, name, radio, exclusive }
local nodeGroups = {} -- [node group id] = groupId, for the current node registration only
local playerGroups = {} -- [player_id] = groupId
local playerRoles = {} -- [player_id] = "speaker" | "listener"

local radioPresets = { talkie = true, police = true, cb = true, race = true }

local nodeErrorCodes = {
    invalid_argument = "invalidArgument",
    group_not_found = "groupNotFound",
    player_not_in_voice = "playerNotInVoice",
    already_in_voice = "alreadyInVoice",
    cap_reached = "groupCapReached",
    feature_not_in_plan = "featureNotInPlan",
    unauthorized = "serviceDown",
    unavailable = "serviceDown"
}

-- Helpers
local function nodeRequest(send, path, body)
    local token = authManager.getToken()
    local serverInfos = authManager.getServerInfos()
    if not token or not serverInfos then return false, nil, -1 end

    local headers = { ["Authorization"] = "Bearer " .. token }
    return send("http://" .. serverInfos.http_url .. path, headers, body)
end

local function nodePost(path, body)
    return nodeRequest(http.post, path, body)
end

local function fetchNodeGroupIds()
    local success, response = nodeRequest(http.get, "/groups")
    if not success or type(response) ~= "table" or type(response.groups) ~= "table" then return nil end

    local ids = {}
    for _, group in ipairs(response.groups) do
        if type(group) == "table" and type(group.id) == "string" then ids[group.id] = true end
    end
    return ids
end

-- uses the node "code" field when there is one, else the status and message for older nodes
local function nodeError(response, code)
    local message = type(response) == "table" and response.error or response
    if type(message) ~= "string" then
        message = type(code) == "string" and code or ("HTTP " .. tostring(code))
    end

    local nodeCode = type(response) == "table" and response.code or nil
    if nodeErrorCodes[nodeCode] then return nodeErrorCodes[nodeCode], message end
    if message:find("is not in group", 1, true) then return "invalidArgument", message end

    -- string codes are LuaSocket errors (timeout, connection refused)
    if code == -1 or code == 401 or type(code) == "string" then return "serviceDown", message end
    if code == 400 or code == 422 then return "invalidArgument", message end
    if code == 403 and message:lower():find("cap", 1, true) then return "groupCapReached", message end
    if code == 404 then
        if message:find("Player", 1, true) then return "playerNotInVoice", message end
        return "groupNotFound", message
    end
    logger.error("Audio node group request failed: " .. message)
    return "unknownError", message
end

local function isValidName(name)
    local length = type(name) == "string" and utf8.len(name) or nil
    return length ~= nil and length > 0 and length <= 100
end

local function notFound(groupId)
    return nil, "groupNotFound", "Unknown group " .. tostring(groupId)
end

-- the server owner has to enable them in the config and the key has to include them
local function radioPresetError()
    if not (config.audio and radioPresets[config.audio.radio_sfx]) then
        return "featureDisabled", "Radio sounds are off in the BeamVoice config (audio.radio_sfx)"
    end
    local serverInfos = authManager.getServerInfos()
    if not serverInfos or serverInfos.radio_sfx == nil then
        return "featureNotInPlan", "Radio sounds are not included in this server key"
    end
end

-- the options to send, defaults need no node support
local function checkOptions(options)
    if not authManager.hasFeature("group_options") then
        if (options.radio == nil or options.radio == "default") and options.exclusive ~= true then return {} end
        return nil, "unsupported", "The audio node does not support group options yet"
    end
    if radioPresets[options.radio] then
        local err, message = radioPresetError()
        if err then return nil, err, message end
    end
    return options
end

local function checkRole(role)
    if role == "listener" and not authManager.hasFeature("group_roles") then
        return nil, "unsupported", "The audio node does not support group roles yet"
    end
    return true
end

local function nodeRole(role)
    return authManager.hasFeature("group_roles") and role or nil
end

local function getMembers(groupId)
    local members = {}
    for player_id, memberGroup in pairs(playerGroups) do
        if memberGroup == groupId then members[#members + 1] = player_id end
    end
    table.sort(members)
    return members
end

local function getGroupIds()
    local ids = {}
    for groupId in pairs(groups) do ids[#ids + 1] = groupId end
    table.sort(ids, function(a, b) return groups[a].number < groups[b].number end)
    return ids
end

local function setMembership(player_id, groupId, role)
    local previous = playerGroups[player_id]
    if previous == groupId then
        if role and role ~= playerRoles[player_id] then
            playerRoles[player_id] = role
            eventManager.emit("groupChanged", groupId, "roleChanged", player_id)
        end
        return
    end

    if previous then eventManager.emit("groupChanged", previous, "memberLeft", player_id) end
    playerGroups[player_id] = groupId
    playerRoles[player_id] = role or "speaker"
    eventManager.emit("groupChanged", groupId, "memberJoined", player_id)
end

local function removeMembership(player_id)
    local groupId = playerGroups[player_id]
    if not groupId then return end
    playerGroups[player_id] = nil
    playerRoles[player_id] = nil
    eventManager.emit("groupChanged", groupId, "memberLeft", player_id)
end

local function forgetGroup(groupId)
    local group = groups[groupId]
    for _, player_id in ipairs(getMembers(groupId)) do
        positionsManager.markChanged(player_id)
        playerGroups[player_id] = nil
        playerRoles[player_id] = nil
    end
    groups[groupId] = nil
    nodeGroups[group.nodeId] = nil
    eventManager.emit("groupChanged", groupId, "deleted")
end

-- a create that got no answer may have made a node group that nobody owns
local function deleteOrphanGroups()
    for nodeGroupId in pairs(fetchNodeGroupIds() or {}) do
        if not nodeGroups[nodeGroupId] then nodePost("/group_delete", { group_id = nodeGroupId }) end
    end
end

-- Functions
local function createGroup(name, options)
    options = options or {}
    local serverInfos = authManager.getServerInfos()
    if serverInfos and serverInfos.audio_channels == 0 then
        return nil, "featureNotInPlan", "Group chats are not included in this server key"
    end
    local sent, err, message = checkOptions(options)
    if not sent then return nil, err, message end

    local success, response, code = nodePost("/group_create", {
        name = name,
        radio = sent.radio,
        exclusive = sent.exclusive
    })
    if not success or type(response) ~= "table" or type(response.group_id) ~= "string" then
        if type(code) == "string" then deleteOrphanGroups() end
        return nil, nodeError(response, code)
    end

    groupCounter = groupCounter + 1
    local groupId = "g" .. groupCounter
    groups[groupId] = {
        number = groupCounter,
        nodeId = response.group_id,
        name = name,
        radio = options.radio ~= "default" and options.radio or nil,
        exclusive = options.exclusive == true
    }
    nodeGroups[response.group_id] = groupId
    eventManager.emit("groupChanged", groupId, "created")
    return groupId
end

local function deleteGroup(groupId)
    local group = groups[groupId]
    if not group then return notFound(groupId) end

    local success, response, code = nodePost("/group_delete", { group_id = group.nodeId })
    if not success then
        local err, message = nodeError(response, code)
        -- the node may have deleted it without us getting the answer
        local gone = err == "groupNotFound"
        if type(code) == "string" then
            local nodeGroupIds = fetchNodeGroupIds()
            gone = nodeGroupIds ~= nil and not nodeGroupIds[group.nodeId]
        end
        if not gone then return nil, err, message end
    end

    forgetGroup(groupId)
    return true
end

local function renameGroup(groupId, name)
    local group = groups[groupId]
    if not group then return notFound(groupId) end
    if not authManager.hasFeature("group_options") then
        return nil, "unsupported", "The audio node does not support renaming groups yet"
    end
    if group.name == name then return true end

    local success, response, code = nodePost("/group_update", { group_id = group.nodeId, name = name })
    if not success then return nil, nodeError(response, code) end

    group.name = name
    eventManager.emit("groupChanged", groupId, "renamed")
    return true
end

local function setGroupOptions(groupId, options)
    local group = groups[groupId]
    if not group then return notFound(groupId) end
    local sent, err, message = checkOptions(options)
    if not sent then return nil, err, message end
    if sent.radio == nil and sent.exclusive == nil then return true end

    local success, response, code = nodePost("/group_update", {
        group_id = group.nodeId,
        radio = sent.radio,
        exclusive = sent.exclusive
    })
    if not success then return nil, nodeError(response, code) end

    if options.radio ~= nil then group.radio = options.radio ~= "default" and options.radio or nil end
    if options.exclusive ~= nil then group.exclusive = options.exclusive end
    eventManager.emit("groupChanged", groupId, "options")
    return true
end

local function addPlayer(groupId, player_id, role)
    local group = groups[groupId]
    if not group then return notFound(groupId) end
    if not positionsManager.existsPlayer(player_id) then
        return nil, "playerNotInVoice", "Player " .. player_id .. " is not in the voice chat"
    end
    local ok, err, message = checkRole(role)
    if not ok then return nil, err, message end

    local success, response, code = nodePost("/group_add_player", {
        group_id = group.nodeId,
        playerid = player_id,
        role = nodeRole(role)
    })
    if not success then return nil, nodeError(response, code) end

    positionsManager.markChanged(player_id)
    setMembership(player_id, groupId, role)
    return true
end

local function addPlayers(groupId, playerIds, role)
    local group = groups[groupId]
    if not group then return notFound(groupId) end
    local ok, err, message = checkRole(role)
    if not ok then return nil, err, message end

    local added, failed, pending = {}, {}, {}
    for _, player_id in ipairs(playerIds) do
        if positionsManager.existsPlayer(player_id) then
            pending[#pending + 1] = player_id
        else
            failed[#failed + 1] = { id = player_id, error = "playerNotInVoice" }
        end
    end
    if #pending == 0 then return { added = added, failed = failed } end

    if not authManager.hasFeature("group_batch") then
        for _, player_id in ipairs(pending) do
            local ok, err = addPlayer(groupId, player_id, role)
            if ok then
                added[#added + 1] = player_id
            else
                failed[#failed + 1] = { id = player_id, error = err }
            end
        end
        return { added = added, failed = failed }
    end

    local success, response, code = nodePost("/group_add_players", {
        group_id = group.nodeId,
        playerids = pending,
        role = nodeRole(role)
    })
    if not success or type(response) ~= "table" then return nil, nodeError(response, code) end

    for _, player_id in ipairs(type(response.added) == "table" and response.added or {}) do
        positionsManager.markChanged(player_id)
        setMembership(player_id, groupId, role)
        added[#added + 1] = player_id
    end
    for _, failure in ipairs(type(response.failed) == "table" and response.failed or {}) do
        local err = nodeErrorCodes[failure.code] or "unknownError"
        failed[#failed + 1] = { id = failure.playerid, error = err }
    end
    return { added = added, failed = failed }
end

local function removePlayer(groupId, player_id)
    local group = groups[groupId]
    if not group then return notFound(groupId) end
    if not positionsManager.existsPlayer(player_id) then
        return nil, "playerNotInVoice", "Player " .. player_id .. " is not in the voice chat"
    end

    local success, response, code = nodePost("/group_remove_player", {
        group_id = group.nodeId,
        playerid = player_id
    })
    if not success then return nil, nodeError(response, code) end

    positionsManager.markChanged(player_id)
    removeMembership(player_id)
    return true
end

-- catches what the node changed on its own, from speaking.groups and the listeners list (nil from older nodes)
local function reconcile(groupsByPlayer, listeners, seq)
    local listening = {}
    for _, playerId in ipairs(listeners or {}) do
        local player_id = tonumber(playerId)
        if player_id then listening[player_id] = true end
    end

    for _, player_id in ipairs(positionsManager.getPlayerIds()) do
        if not positionsManager.changedSince(player_id, seq) then
            local nodeGroupId = groupsByPlayer[tostring(player_id)]
            if nodeGroupId == nil then
                removeMembership(player_id)
            else
                -- unknown ids are ignored, reconciliation never creates groups
                local groupId = nodeGroups[nodeGroupId]
                if groupId then
                    local role = listeners and (listening[player_id] and "listener" or "speaker") or nil
                    setMembership(player_id, groupId, role)
                end
            end
        end
    end
end

local function reset()
    local ids = getGroupIds()
    for player_id in pairs(playerGroups) do positionsManager.markChanged(player_id) end
    groups = {}
    nodeGroups = {}
    playerGroups = {}
    playerRoles = {}
    for _, groupId in ipairs(ids) do
        eventManager.emit("groupChanged", groupId, "deleted")
    end
end

-- Exports
M.reset = reset
M.reconcile = reconcile

M.createGroup = createGroup
M.deleteGroup = deleteGroup
M.renameGroup = renameGroup
M.setGroupOptions = setGroupOptions
M.addPlayer = addPlayer
M.addPlayers = addPlayers
M.removePlayer = removePlayer
M.removeMembership = removeMembership

M.nodeError = nodeError
M.radioPresetError = radioPresetError
M.isValidName = isValidName

M.getGroup = function(groupId) return groups[groupId] end
M.getGroupIds = getGroupIds
M.getMembers = getMembers
M.getPlayerGroup = function(player_id) return playerGroups[player_id] end
M.getPlayerRole = function(player_id) return playerRoles[player_id] end

return M