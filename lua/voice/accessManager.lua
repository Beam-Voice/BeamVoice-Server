local eventManager = require("voice.eventManager")

local M = {}

-- Variables
local accessByPlayer = {} -- [player_id] = "listen" | "none", absent means full

-- Functions
local function getAccess(player_id)
    return accessByPlayer[player_id] or "full"
end

local function setAccess(player_id, access)
    if getAccess(player_id) == access then return false end
    accessByPlayer[player_id] = access ~= "full" and access or nil
    eventManager.emit("voiceAccessChanged", player_id, access)
    return true
end

-- Exports
M.get = getAccess
M.set = setAccess
M.clearPlayer = function(player_id) accessByPlayer[player_id] = nil end

return M
