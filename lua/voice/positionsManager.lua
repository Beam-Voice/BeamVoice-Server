local schemaUtils = require("impl.schemaUtils")

local M = {}
local initialized = false
local timeoutDeleteSeconds = 120 -- In case of stale clients due to events

-- Variables
local playersPositions = {}
local warnedPlayers = {} -- [tostring(player_id)] = true, so the warning fires once

local environmentSchema = {
    open = "number",
    underTerrain = "boolean",
    depth = "number"
}

local positionSchema = {
    cam = {
        pos = { x = "number", y = "number", z = "number", rot = "number" },
        inside = "boolean",
        wallClip = "boolean",
        env = environmentSchema
    },
    player = {
        pos = { x = "number", y = "number", z = "number" },
        env = environmentSchema
    }
}

local function newEnvironment()
    return { open = 0, underTerrain = false, depth = 0 }
end

-- Helpers
local function existsPlayer(player_id)
    if(playersPositions[tostring(player_id)] == nil) then return false end
    return true
end

-- Functions
local function init()
    logger.debug("Initializing Positions Manager...")

    if initialized then return end
    MP.RegisterEvent("voice_updatePos", "BeamVoiceUpdatePositionHandler")
    initialized = true
end

local function addPlayer(player_id)
    playersPositions[tostring(player_id)] = {
        pos = {
            cam = {
                pos = { x = 0, y = 0, z = 0, rot = 0 },
                inside = false,
                wallClip = false,
                env = newEnvironment()
            },
            player = {
                pos = { x = 0, y = 0, z = 0 },
                env = newEnvironment()
            }
        },
        lastUpdated = os.time()
    }
end

local function removePlayer(player_id)
    if not existsPlayer(player_id) then return end
    playersPositions[tostring(player_id)] = nil
    warnedPlayers[tostring(player_id)] = nil
end

local function checkForTimeouts()
    for playerId, playerData in pairs(playersPositions) do
        if(os.time() - playerData.lastUpdated > timeoutDeleteSeconds) then
            logger.warning(logger.format("Player " .. tostring(playerId) ..
                " sent no valid position for " .. timeoutDeleteSeconds ..
                "s and was dropped from the voice chat.", "yellow"))
            playersPositions[tostring(playerId)] = nil
            warnedPlayers[tostring(playerId)] = nil
        end
    end
end

-- Event Handlers
function BeamVoiceUpdatePositionHandler(player_id, data_string)
    local positionData = Util.JsonDecode(data_string)
    if not existsPlayer(player_id) then return end

    local valid, errorMessage = schemaUtils.validateObject(positionData, positionSchema)
    if not valid then
        local key = tostring(player_id)
        if not warnedPlayers[key] then
            warnedPlayers[key] = true
            if type(positionData) == "table" and positionData.camX ~= nil then
                logger.warning(logger.format("Player " .. MP.GetPlayerName(player_id) ..
                    " is running an outdated BeamVoice client mod - their position is ignored, so nobody will hear them. They need to rejoin to download the current version.", "yellow"))
            else
                logger.warning(logger.format("Discarded position packet from player " ..
                    MP.GetPlayerName(player_id) .. ": " .. tostring(errorMessage), "yellow"))
            end
        end
        return
    end

    warnedPlayers[tostring(player_id)] = nil
    playersPositions[tostring(player_id)].pos = positionData
    playersPositions[tostring(player_id)].lastUpdated = os.time()
end

-- Exports
M.init = init
M.addPlayer = addPlayer
M.removePlayer = removePlayer
M.existsPlayer = existsPlayer
M.checkForTimeouts = checkForTimeouts

M.getPositions = function() return playersPositions end
M.clearPositions = function() playersPositions = {}; warnedPlayers = {} end

return M