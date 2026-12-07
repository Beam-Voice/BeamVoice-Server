local TOML = require("libs.toml")
local config = require("config")
local updateManager = require("updateManager")
local authManager = require("voice.authManager")
local audioManager = require("voice.audioManager")
local positionsManager = require("voice.positionsManager")
local presenceManager = require("voice.presenceManager")
local accessManager = require("voice.accessManager")
local gcManager = require("voice.gcManager")

local M = {}

-- Variables
local configPath = "configs/BeamVoice.toml"
local maxReplySeconds = 3
local accessLabels = { full = "can talk", listen = "listen only", none = "not allowed in the voice chat" }
local tags = { ok = { "[OK]", "green" }, warn = { "[WARN]", "yellow" }, fail = { "[FAIL]", "red" } }

-- the value the plugin uses when the option is not a boolean
local boolOptions = {
    { "debug", true },
    { "check_updates", true },
    { "distance.hide_distance", false },
    { "audio.enable_effects", false },
    { "nametags.speaking_colors", true },
    { "api.speaking_state", false },
    { "api.voice_keys", false }
}

-- Helpers
local function command(name)
    return logger.format(name, "cyan")
end

local function playerLabel(player_id)
    local name = MP.GetPlayerName(player_id)
    if type(name) ~= "string" or name == "" then name = "(no name)" end
    return "[" .. player_id .. "] " .. name
end

local function serverPlayerIds()
    local ids = {}
    for player_id in pairs(MP.GetPlayers() or {}) do ids[#ids + 1] = player_id end
    table.sort(ids)
    return ids
end

local function pageStatus(player_id)
    local connected = presenceManager.isConnected(player_id)
    if connected == nil then return "page status unknown" end
    return connected and "page connected" or "page not connected"
end

local function groupStatus(player_id)
    local groupId = gcManager.getPlayerGroup(player_id)
    local group = groupId and gcManager.getGroup(groupId)
    if not group then return "no group" end
    return "group \"" .. group.name .. "\" (" .. (gcManager.getPlayerRole(player_id) or "speaker") .. ")"
end

local function option(path)
    local value = config
    for part in path:gmatch("[^%.]+") do
        if type(value) ~= "table" then return nil end
        value = value[part]
    end
    return value
end

local function shown(value)
    if type(value) == "string" then return "\"" .. value .. "\"" end
    if type(value) == "table" then return "a table" end
    return tostring(value)
end

local function isRadioSfx(value)
    for _, allowed in ipairs(authManager.radioSfxValues) do
        if value == allowed then return true end
    end
    return false
end

local function readFile(path)
    local file, err = io.open(path, "r")
    if not file then return nil, err end
    local content, readErr = file:read("a")
    file:close()
    return content, readErr
end

local function parseToml(content)
    local ok, parsed = pcall(TOML.parse, content)
    if not ok then return nil, tostring(parsed):match("TOML: (.-)%.?$") or tostring(parsed) end
    return parsed
end

local function unknownOptions(user, defaults, prefix, out)
    for key, value in pairs(user) do
        local path = prefix and (prefix .. "." .. tostring(key)) or tostring(key)
        if defaults[key] == nil then
            out[#out + 1] = type(value) == "table" and ("section [" .. path .. "]") or ("option " .. path)
        elseif type(value) == "table" and type(defaults[key]) == "table" then
            unknownOptions(value, defaults[key], path, out)
        end
    end
    table.sort(out)
    return out
end

-- Checks
local function checkConfig(add)
    local content, readErr = readFile(configPath)
    if not content and not FS.Exists(configPath) then
        add("fail", "Config", configPath .. " is missing, BeamVoice keeps the settings it loaded. Restart the server to create a default one.")
        return
    end
    if not content then
        local reason = tostring(readErr):match(": (.+)$") or tostring(readErr)
        add("fail", "Config", "cannot read " .. configPath .. " (" .. reason .. "), BeamVoice runs on its defaults or the last valid settings. Fix its permissions, it reloads by itself.")
        return
    end

    local user, err = parseToml(content)
    if not user then
        add("fail", "Config", "syntax error in " .. configPath .. " (" .. err .. "), BeamVoice ignores the file and runs on its defaults or the last valid settings. Fix it and save, it reloads by itself.")
        return
    end

    local defaultsContent = readFile(pluginPath .. "/defaultConfig.toml")
    local defaults = defaultsContent and parseToml(defaultsContent)
    for _, unknown in ipairs(defaults and unknownOptions(user, defaults, nil, {}) or {}) do
        add("warn", "Config", "unknown " .. unknown .. " in " .. configPath .. ", ignored. Check its spelling against defaultConfig.toml.")
    end

    local fix = " Fix it in " .. configPath .. "."
    local min, max = option("distance.min"), option("distance.max")
    if type(min) ~= "number" or type(max) ~= "number" or min < 0 or max <= min then
        add("fail", "Config", "distance.min must be a number of 0 or more and distance.max a bigger number (got " .. shown(min) .. " and " .. shown(max) .. "), the voice chat cannot start." .. fix)
    end
    for _, entry in ipairs(boolOptions) do
        local value = option(entry[1])
        if value ~= nil and type(value) ~= "boolean" then
            add("warn", "Config", entry[1] .. " must be true or false, got " .. shown(value) .. ", treated as " .. tostring(entry[2]) .. "." .. fix)
        end
    end
    local doppler = option("audio.doppler_scale")
    if doppler ~= nil and (type(doppler) ~= "number" or doppler ~= doppler or doppler < 0 or doppler > 10) then
        add("warn", "Config", "audio.doppler_scale must be a number from 0 to 10, got " .. shown(doppler) .. ", treated as 1." .. fix)
    end
    local radio = option("audio.radio_sfx")
    if radio ~= nil and not isRadioSfx(radio) then
        add("warn", "Config", "audio.radio_sfx must be \"" .. table.concat(authManager.radioSfxValues, "\", \"") .. "\", got " .. shown(radio) .. ", treated as \"off\"." .. fix)
    end
end

-- false when the voice chat cannot authenticate
local function checkKey(add, up)
    local key = config.key
    local fix = "Put your key in " .. configPath .. ", get one at https://beamvoice.net."
    if type(key) ~= "string" or key == "" then
        add("fail", "Key", "no key set. " .. fix)
        return false
    end
    if key == "change-me" then
        add("fail", "Key", "still \"change-me\". " .. fix)
        return false
    end
    if not authManager.isValidUUIDv4(key) then
        add("fail", "Key", "this is not a BeamVoice key (wrong format). Copy it again from https://beamvoice.net into " .. configPath .. ".")
        return false
    end

    local failure, failedAt = authManager.getLastFailure()
    -- a failure older than the outage did not cause it (main.lua hot reload while up)
    if not up and failure and failedAt >= audioManager.getDownAt() then
        add("fail", "Key", "authentication failed, " .. failure .. ".")
        return false
    end
    if not authManager.getServerInfos() then
        add("fail", "Key", "not checked by the auth server yet. Run " .. command("voice reauth") .. ".")
        return false
    end
    if failure then
        local running = up and ", the voice chat still runs on the previous login" or ""
        add("warn", "Key", "the last authentication failed (" .. failure .. ")" .. running .. ". Run " .. command("voice reauth") .. " once fixed.")
    else
        add("ok", "Key", "accepted by the auth server.")
    end
    if not up then return true end

    local serverInfos = authManager.getServerInfos()
    if option("audio.enable_effects") == true and serverInfos.audio_effects == false then
        add("warn", "Plan", "audio.enable_effects is true but your key is not eligible for the audio effects, they stay off. Set it to false or use an eligible key.")
    end
    local radio = option("audio.radio_sfx")
    if isRadioSfx(radio) and radio ~= "off" and serverInfos.radio_sfx == nil then
        add("warn", "Plan", "audio.radio_sfx is \"" .. radio .. "\" but your key is not eligible for radio sounds, they stay off. Set it to \"off\" or use an eligible key.")
    end
    return true
end

local function checkNode(add, up, keyOk)
    if not up then
        local reason = not keyOk and "no valid authentication (see Key)" or audioManager.getDownReason() or "not started yet"
        local retryIn = audioManager.getReauthIn()
        local retry = retryIn and ("Next automatic retry in " .. math.ceil(retryIn) .. " s.")
            or ("Run " .. command("voice reauth") .. " to retry once fixed.")
        add("fail", "Audio node", "not connected, " .. reason .. ". " .. retry)
        return
    end

    local serverInfos = authManager.getServerInfos()
    local since, roundTrip = audioManager.getPositionsTiming()
    local timing = roundTrip and (", round trip " .. math.floor(roundTrip * 1000 + 0.5) .. " ms") or ""
    if since > maxReplySeconds then
        add("warn", "Audio node", "no answer from " .. serverInfos.url .. " for " .. string.format("%.1f", since) .. " s" .. timing .. ". Check the network of this server, the voice chat goes down after 5 s without an answer.")
    else
        add("ok", "Audio node", "connected to " .. serverInfos.url .. ", last answer " .. string.format("%.1f", since) .. " s ago" .. timing .. ".")
    end

    local maxPlayers = MP.Get(MP.Settings.MaxPlayers)
    if type(maxPlayers) == "number" and serverInfos.max_players < maxPlayers then
        add("warn", "Player limit", "your key allows " .. serverInfos.max_players .. " players in the voice chat but the server allows " .. maxPlayers .. ". Lower MaxPlayers in ServerConfig.toml or upgrade the key.")
    end
end

local function checkClient(add)
    local ok, text, clientOk = pcall(updateManager.describeClient)
    if not ok then
        add("fail", "Client mod", "could not check it: " .. tostring(text))
        return
    end
    local detail = text:gsub("^Client mod ", ""):gsub("^%u%l+ ", string.lower)
    if not detail:find("%.$") then detail = detail .. "." end
    add(clientOk and "ok" or "fail", "Client mod", detail)
end

local function checkUpdates(add)
    logger.info("Asking GitHub for the latest BeamVoice release...")
    -- BeamMP drops a console reply after 5 s
    local ok, tag, err = pcall(updateManager.latest, 3)
    if not ok or not tag then
        add("warn", "Updates", "could not check: " .. tostring(ok and err or tag))
        return
    end

    local current = updateManager.current()
    if current.kind ~= "release" then
        add("warn", "Updates", updateManager.describe() .. ", the latest release on GitHub is " .. tag .. ". Run " .. command("voice update force") .. " to switch to it.")
    elseif updateManager.isNewer(tag, current.label) then
        add("warn", "Updates", tag .. " is out (installed " .. current.label .. "), run " .. command("voice update") .. ".")
    else
        add("ok", "Updates", current.label .. " is the latest release on GitHub.")
    end
end

-- Functions
local function players()
    local onServer = serverPlayerIds()

    if not audioManager.isLoggedIn() then
        local lines = { logger.format("The voice chat is disabled.", "red") .. " Run " .. command("voice doctor") .. " to see why." }
        local restricted = {}
        for _, player_id in ipairs(onServer) do
            local access = accessManager.get(player_id)
            if access ~= "full" then restricted[#restricted + 1] = playerLabel(player_id) .. " (" .. (accessLabels[access] or access) .. ")" end
        end
        if #restricted > 0 then lines[2] = "Restricted voice access: " .. table.concat(restricted, ", ") end
        return table.concat(lines, "\n")
    end

    local inVoice = positionsManager.getPlayerIds()
    if #inVoice == 0 and #onServer == 0 then return "Nobody is on the server." end

    local limit = " (plan limit: " .. authManager.getServerInfos().max_players .. ")"
    local lines = {}
    if #inVoice == 0 then
        lines[1] = "Nobody is in the voice chat" .. limit .. "."
    else
        lines[1] = #inVoice .. (#inVoice == 1 and " player" or " players") .. " in the voice chat" .. limit .. ":"
    end
    for _, player_id in ipairs(inVoice) do
        local access = accessManager.get(player_id)
        lines[#lines + 1] = playerLabel(player_id) .. ": " .. pageStatus(player_id) .. ", "
            .. (accessLabels[access] or access) .. ", " .. groupStatus(player_id)
    end

    local outside = {}
    for _, player_id in ipairs(onServer) do
        if not positionsManager.existsPlayer(player_id) then
            local access = accessManager.get(player_id)
            outside[#outside + 1] = playerLabel(player_id) .. (access ~= "full" and (" (" .. (accessLabels[access] or access) .. ")") or "")
        end
    end
    if #outside > 0 then lines[#lines + 1] = "Not in the voice chat: " .. table.concat(outside, ", ") end
    return table.concat(lines, "\n")
end

local function doctor()
    local lines, fails, warns = {}, 0, 0
    local function add(level, label, detail)
        if level == "fail" then fails = fails + 1 end
        if level == "warn" then warns = warns + 1 end
        lines[#lines + 1] = logger.format(tags[level][1], tags[level][2]) .. " " .. label .. ": " .. detail
    end

    checkConfig(add)
    if #lines == 0 then add("ok", "Config", configPath .. " is valid.") end
    local up = audioManager.isLoggedIn()
    checkNode(add, up, checkKey(add, up))
    checkClient(add)
    checkUpdates(add)

    if fails + warns == 0 then
        lines[#lines + 1] = logger.format("No problem found.", "green")
    else
        local parts = {}
        if fails > 0 then parts[#parts + 1] = fails .. (fails == 1 and " problem" or " problems") end
        if warns > 0 then parts[#parts + 1] = warns .. (warns == 1 and " warning" or " warnings") end
        lines[#lines + 1] = logger.format(table.concat(parts, ", ") .. ".", fails > 0 and "red" or "yellow")
    end
    return table.concat(lines, "\n")
end

-- Exports
M.players = players
M.doctor = doctor

return M
