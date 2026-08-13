local config = require("config")

local M = {}

-- Variables
local viewerStates = {}  -- viewerId (string) -> { speakerId (string) -> state }
local speakerNames = {}  -- speakerId (string) -> last known player name

-- Helpers
local function resolveState(speakerId, viewerId, proximity, group, groupOf)
    if group[speakerId] then
        local speakerGroup = groupOf[speakerId]
        if speakerGroup ~= nil and speakerGroup == groupOf[viewerId] then
            return "group"
        end
    end
    if proximity[speakerId] then return "proximity" end
    return nil
end

local function toSet(list)
    local set = {}
    if type(list) ~= "table" then return set end

    for _, playerId in ipairs(list) do
        set[tostring(playerId)] = true
    end
    return set
end

local function sendChanges(viewerId, changes)
    if #changes == 0 then return end
    MP.TriggerClientEventJson(tonumber(viewerId), "BeamVoice_speaking", { changes = changes })
end

local function rememberName(speakerId)
    local name = MP.GetPlayerName(tonumber(speakerId))
    if name then speakerNames[speakerId] = name end
    return speakerNames[speakerId]
end

local function speakingColorsEnabled()
    return not (config.nametags and config.nametags.speaking_colors == false)
end

-- Functions
local function update(speaking)
    if type(speaking) ~= "table" then return end

    if not speakingColorsEnabled() then return end

    local proximity = toSet(speaking.proximity)
    local group = toSet(speaking.group)
    local groupOf = type(speaking.groups) == "table" and speaking.groups or {}

    local connectedPlayers = MP.GetPlayers() or {}

    -- Drop state for viewers that left the server.
    for viewerId in pairs(viewerStates) do
        if connectedPlayers[tonumber(viewerId)] == nil then
            viewerStates[viewerId] = nil
        end
    end

    for numericViewerId in pairs(connectedPlayers) do
        local viewerId = tostring(numericViewerId)
        local previousStates = viewerStates[viewerId]
        if previousStates == nil then
            previousStates = {}
            viewerStates[viewerId] = previousStates
        end

        local touched = {}
        for speakerId in pairs(proximity) do touched[speakerId] = true end
        for speakerId in pairs(group) do touched[speakerId] = true end
        for speakerId in pairs(previousStates) do touched[speakerId] = true end

        local changes = {}
        for speakerId in pairs(touched) do
            local state = resolveState(speakerId, viewerId, proximity, group, groupOf)

            if state ~= previousStates[speakerId] then
                local name = rememberName(speakerId)
                previousStates[speakerId] = state
                table.insert(changes, { id = tonumber(speakerId), name = name, state = state or "none" })
            end
        end

        sendChanges(viewerId, changes)
    end
end

local function removePlayer(player_id)
    local speakerId = tostring(player_id)
    local name = speakerNames[speakerId]
    speakerNames[speakerId] = nil

    for viewerId, previousStates in pairs(viewerStates) do
        if previousStates[speakerId] ~= nil then
            previousStates[speakerId] = nil
            sendChanges(viewerId, { { id = player_id, name = name, state = "none" } })
        end
    end
    viewerStates[speakerId] = nil
end

-- Clears every colour: voice chat going down must not leave nametags stuck lit.
local function clear()
    for viewerId, previousStates in pairs(viewerStates) do
        local changes = {}
        for speakerId in pairs(previousStates) do
            table.insert(changes, { id = tonumber(speakerId), name = speakerNames[speakerId], state = "none" })
        end
        sendChanges(viewerId, changes)
    end

    viewerStates = {}
    speakerNames = {}
end

config.onChange("nametags.speaking_colors", function()
    if not speakingColorsEnabled() then clear() end
end)

-- Exports
M.update = update
M.removePlayer = removePlayer
M.clear = clear

return M
