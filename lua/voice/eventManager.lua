local M = {}

-- Functions
-- fire and forget: waiting on the future could deadlock with a plugin calling us back
local function emit(name, ...)
    local ok, err = pcall(MP.TriggerGlobalEvent, "BeamVoice:" .. name, ...)
    if not ok then
        logger.error("Failed to emit the BeamVoice:" .. name .. " event: " .. tostring(err))
    end
end

-- Exports
M.emit = emit

return M
