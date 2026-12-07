local http = require("http")
local jwt = require("jwt")
local socket = require("libs.socket")
local schemaUtils = require("impl.schemaUtils")
local config = require("config")

local M = {}

-- Variables
local authServers = { "auth1.beamvoice.net", "auth2.beamvoice.net", "auth3.beamvoice.net" }
local authToken = nil
local serverInfos = nil
local nodeFeatures = {} -- features announced by the audio node on its last /auth
local lastFailure = nil -- why the last auth failed, for voice doctor
local lastAuthAt = 0
local radioSfxValues = { "off", "talkie", "police", "cb", "race" }

local tokenSchema = {
    http_url = "string",
    url = "string",
    server_id = "string",
    max_players = "number",
    min_update_interval = "number",
    audio_channels = "number",
    audio_effects = "?boolean",
    doppler_scale = "?number",
    radio_sfx = "?string",
    theme = "?table",
    iat = "number"
}

-- Helpers
local function readBoolOption(section, sectionName, key)
    local value = section and section[key]
    if value == nil then return false end

    if type(value) ~= "boolean" then
        logger.warning("Invalid '" .. sectionName .. "." .. key .. "' value in the config file: expected a boolean, got " .. type(value) .. ". Defaulting to false.")
        return false
    end
    return value
end

local function readScaleOption(section, sectionName, key)
    local value = section and section[key]
    if value == nil then return 1 end

    if type(value) ~= "number" or value ~= value or value < 0 or value > 10 then
        logger.warning("Invalid '" .. sectionName .. "." .. key .. "' value in the config file: expected a number between 0 and 10, got " .. tostring(value) .. ". Defaulting to 1.")
        return 1
    end
    return value
end

local function readEnumOption(section, sectionName, key, allowed, default)
    local value = section and section[key]
    if value == nil then return default end

    if type(value) == "string" then
        for _, option in ipairs(allowed) do
            if value == option then return value end
        end
    end
    logger.warning("Invalid '" .. sectionName .. "." .. key .. "' value in the config file: expected one of \"" .. table.concat(allowed, "\", \"") .. "\", got " .. tostring(value) .. ". Defaulting to \"" .. default .. "\".")
    return default
end

local function isValidUUIDv4(uuid)
    if type(uuid) ~= "string" or #uuid ~= 36 then return false end
    local pattern = "^%x%x%x%x%x%x%x%x%-%x%x%x%x%-4%x%x%x%-[89abAB]%x%x%x%-%x%x%x%x%x%x%x%x%x%x%x%x$"

    return string.match(uuid, pattern) ~= nil
end

local function randomizeTable(t)
    local randomized = {}

    math.randomseed(os.time())
    for i, v in ipairs(t) do
        local randIndex = math.random(1, #randomized + 1)
        table.insert(randomized, randIndex, v)
    end
    return randomized
end

-- Ping Related Functions
local function pingServer(server)
    local startTime = socket.gettime()
    local success, response, code = http.get("http://" .. server .. "/ping")
    local elapsedTime = (socket.gettime() - startTime) * 1000

    if success and code == 200 then
        logger.debug("Pinged server " .. logger.format(server, "purple") .. " in " .. logger.format(string.format("%.2f ms", elapsedTime), "cyan"))
        return elapsedTime
    else
        return -1
    end
end

local function pingServers(servers)
    if type(servers) ~= "table" or #servers == 0 then
        logger.error(logger.format("No servers provided for pinging.", "red"))
        return {}
    end

    local results = {}
    for _, server in ipairs(servers) do
        local ping = pingServer(server.httpUrl)
        if ping >= 0 then
            table.insert(results, { id = server.id, httpUrl = server.httpUrl, ping = ping })
        else
            logger.debug("Failed to ping server " .. logger.format(server.httpUrl, "purple") .. ". It may be unresponsive.")
        end
    end
    table.sort(results, function(a, b) return a.ping < b.ping end)
    return results
end

local function getServersToPing(authServer) -- return list of {id, httpUrl}
    local success, response, code = http.get("http://" .. authServer .. "/servers-to-ping")
    if not success then
        logger.error(logger.format("Failed to get the list of servers to ping from auth server " .. logger.format(authServer, "purple") .. ".", "red"))
        return nil
    end
    return response
end

-- AuthServer Related Functions
local function getAuthServer()
    local servers = randomizeTable(authServers)
    local unresponsiveCount = 0

    for _, server in ipairs(servers) do
        local serverColoredText = logger.format(server, "purple")
        local success = http.get("http://" .. server .. "/health")
        if success then
            logger.info("Selected auth server: " .. serverColoredText)
            return server
        else
            logger.debugWarning("Auth server " .. serverColoredText .. " is not responding. Trying another one...")
        end
    end

    logger.error("All auth servers are unresponsive.")
    return nil
end

-- Functions
-- the second result tells whether trying again later can help
local function auth(serverKey)
    logger.info("Authenticating with Beam Voice service...")
    lastAuthAt = socket.gettime()
    local usedAuthServer = getAuthServer()
    if not usedAuthServer then
        logger.error(logger.format("Failed to find a valid auth server. Please check your network connection and try again.", "red"))
        lastFailure = "no auth server answered, check the internet connection of this server"
        return false, true
    end

    local serversPing = pingServers(getServersToPing(usedAuthServer))

    -- AUTH
    local headers = {
        ["Authorization"] = "Bearer " .. serverKey
    }

    local distance = config.distance
    if type(distance) ~= "table" or type(distance.min) ~= "number" or type(distance.max) ~= "number" or distance.min < 0 or distance.max <= distance.min then
        logger.error(logger.format("Invalid distance configuration. Please check your config file.", "red"))
        lastFailure = "invalid distance.min or distance.max in configs/BeamVoice.toml"
        return false
    end
    local enableAudioEffects = readBoolOption(config.audio, "audio", "enable_effects")
    local hideDistance = readBoolOption(config.distance, "distance", "hide_distance")
    local dopplerScale = readScaleOption(config.audio, "audio", "doppler_scale")
    local radioSfx = readEnumOption(config.audio, "audio", "radio_sfx", radioSfxValues, "off")

    local success, response, code = http.post("http://" .. usedAuthServer .. "/auth", headers, {
        min_distance = config.distance.min, max_distance = config.distance.max,
        enable_audio_effects = enableAudioEffects,
        hide_distance = hideDistance,
        doppler_scale = dopplerScale,
        radio_sfx = radioSfx,
        servers_ping = serversPing
    })
    if success and type(response) == "table" and jwt.isValid(response.token) then
        local payload = jwt.parse(response.token).payload
        local validPayload, payloadErr = schemaUtils.validateObject(payload, tokenSchema)
        if not validPayload then
            logger.error(logger.format("Authentication failed: invalid token payload (" .. tostring(payloadErr) .. ").", "red"))
            lastFailure = "the auth server sent an invalid token (" .. tostring(payloadErr) .. "), update BeamVoice with voice update"
            return false
        end

        if enableAudioEffects and payload.audio_effects == false then
            logger.warning(logger.format("Audio effects are enabled in your config, but your server key is not eligible for them. They will stay disabled.", "yellow"))
        end
        if radioSfx ~= "off" and payload.radio_sfx == nil then
            logger.warning(logger.format("Radio sounds are set in your config, but your server key is not eligible for them. They will stay disabled.", "yellow"))
        end

        logger.info("Authentication successful, connected to: " .. logger.format(payload.url, "purple"))
        authToken = response.token
        serverInfos = payload
        lastFailure = nil
        return true
    else
        if type(response) == "string" then
            logger.error("Authentication failed: " .. logger.format(response, "red"))
        elseif type(response) == "table" and response.error then
            logger.error("Authentication failed: " .. logger.format(response.error, "red"))
        else
            logger.error("Authentication failed " .. logger.format("unknown error (" .. code .. ")", "red"))
        end
        local message = type(response) == "table" and response.error or response
        if type(code) ~= "number" then
            lastFailure = "no answer from the auth server (" .. tostring(code) .. ")"
        elseif code == 200 or type(message) ~= "string" then
            lastFailure = "unexpected answer from the auth server (HTTP " .. code .. ")"
        elseif code >= 500 then
            lastFailure = "the auth server failed: " .. message .. " (HTTP " .. code .. ")"
        elseif code == 400 then
            lastFailure = "the auth server refused the config: " .. message .. " (HTTP 400), fix it in configs/BeamVoice.toml"
        else
            lastFailure = "the auth server refused the key: " .. message .. " (HTTP " .. code .. "), check it on https://beamvoice.net"
        end
        -- a refused key or config stays refused
        return false, type(code) ~= "number" or code >= 500
    end
end

local function setNodeFeatures(features)
    nodeFeatures = {}
    if type(features) ~= "table" then return end
    for _, feature in ipairs(features) do
        if type(feature) == "string" then nodeFeatures[feature] = true end
    end
end

-- Exports
M.auth = auth
M.getToken = function() return authToken end
M.getServerInfos = function() return serverInfos end
M.getLastFailure = function() return lastFailure, lastAuthAt end
M.setNodeFeatures = setNodeFeatures
M.hasFeature = function(feature) return nodeFeatures[feature] == true end

M.isValidUUIDv4 = isValidUUIDv4
M.radioSfxValues = radioSfxValues

return M