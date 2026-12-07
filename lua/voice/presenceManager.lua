local config = require("config")
local eventManager = require("voice.eventManager")
local positionsManager = require("voice.positionsManager")
local gcManager = require("voice.gcManager")

local M = {}

-- Variables
local connectedPlayers = {} -- [player_id] = bool, absent while the node does not report it
local speakingPlayers = {} -- [player_id] = { proximity, group }, only while one of them is true

-- Helpers
local function speakingStateEnabled()
    return config.api ~= nil and config.api.speaking_state == true
end

local function silent()
    return { proximity = false, group = false }
end

local function toSet(list)
    local set = {}
    if type(list) ~= "table" then return set end

    for _, playerId in ipairs(list) do
        local player_id = tonumber(playerId)
        if player_id then set[player_id] = true end
    end
    return set
end

local function sortedSpeakers()
    local ids = {}
    for player_id in pairs(speakingPlayers) do ids[#ids + 1] = player_id end
    table.sort(ids)
    return ids
end

local function setSpeaking(player_id, detail)
    local previous = speakingPlayers[player_id] or silent()
    if previous.proximity == detail.proximity and previous.group == detail.group then return end

    local speaking = detail.proximity or detail.group
    speakingPlayers[player_id] = speaking and detail or nil
    if speakingStateEnabled() then
        eventManager.emit("speakingChanged", player_id, speaking, detail)
    end
end

local function setConnected(player_id, connected)
    local previous = connectedPlayers[player_id]
    connectedPlayers[player_id] = connected
    if previous == connected or (previous == nil and not connected) then return end
    eventManager.emit("audioConnectedChanged", player_id, connected)
end

-- Functions
local function addPlayer(player_id, presenceKnown)
    connectedPlayers[player_id] = nil
    if presenceKnown then connectedPlayers[player_id] = false end
    speakingPlayers[player_id] = nil
end

local function removePlayer(player_id)
    if speakingPlayers[player_id] then setSpeaking(player_id, silent()) end
    if connectedPlayers[player_id] then setConnected(player_id, false) end
    connectedPlayers[player_id] = nil
end

local function update(response, seq, presenceKnown)
    local speaking = type(response.speaking) == "table" and response.speaking or {}
    local proximity = toSet(speaking.proximity)
    local group = toSet(speaking.group)
    local connected = presenceKnown and type(response.connected) == "table" and toSet(response.connected) or nil

    for _, player_id in ipairs(positionsManager.getPlayerIds()) do
        if not positionsManager.changedSince(player_id, seq) then
            if connected then setConnected(player_id, connected[player_id] == true) end

            -- old nodes report group speaking outside groups too
            local grouped = gcManager.getPlayerGroup(player_id) ~= nil
            setSpeaking(player_id, {
                proximity = proximity[player_id] == true,
                group = grouped and group[player_id] == true
            })
        end
    end
end

local function getSpeakingPlayers()
    local list = {}
    for _, player_id in ipairs(sortedSpeakers()) do
        local detail = speakingPlayers[player_id]
        list[#list + 1] = { id = player_id, proximity = detail.proximity, group = detail.group }
    end
    return list
end

config.onChange("api.speaking_state", function()
    local enabled = speakingStateEnabled()
    for _, player_id in ipairs(sortedSpeakers()) do
        if enabled then
            eventManager.emit("speakingChanged", player_id, true, speakingPlayers[player_id])
        else
            eventManager.emit("speakingChanged", player_id, false, silent())
        end
    end
end)

-- Exports
M.addPlayer = addPlayer
M.removePlayer = removePlayer
M.update = update
M.getSpeakingPlayers = getSpeakingPlayers
M.speakingStateEnabled = speakingStateEnabled

M.isConnected = function(player_id) return connectedPlayers[player_id] end
M.isSpeaking = function(player_id) return speakingPlayers[player_id] ~= nil end
M.clear = function() connectedPlayers = {}; speakingPlayers = {} end

return M
