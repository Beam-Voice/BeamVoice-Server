local audioManager = require("voice.audioManager")

local M = {}

-- Functions
local function init()
    MP.RegisterEvent("voice_joinDialog", "BeamVoiceJoinDialogHandler")
    MP.RegisterEvent("onPlayerJoin", "BeamVoiceJoinMessageJoinHandler")
end

local function sendDialog(player_id)
    MP.TriggerClientEventJson(player_id, "BeamVoice_openDialog", {
        title = "This server uses BeamVoice!",
        body = "This server uses BeamVoice, an in-game proximity voice chat. Hear and talk to other players as you drive near them. Want to join?",
        buttons = {{
            label = "YES JOIN !",
            key = "voice_joinDialog",
            default = true
        }, {
            label = "Nah, its okay for me. ",
            key = nil,
            isCancel = true
        }},
        class = "experimental",
        interactionID = "voice_joinDialog",
        reportToServer = true
    })
end

-- Event Handlers
function BeamVoiceJoinDialogHandler(player_id)
    audioManager.requestJoin(player_id)
end

function BeamVoiceJoinMessageJoinHandler(player_id)
    sendDialog(player_id)
end

-- Exports
M.init = init
M.sendDialog = sendDialog

return M
