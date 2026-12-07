local asyncHttp = require("impl.asyncHttp")
local socket = require("libs.socket")
local config = require("config")
local authManager = require("voice.authManager")
local positionsManager = require("voice.positionsManager")
local eventManager = require("voice.eventManager")

local M = {}
local initialized = false

-- Variables
local allowedKeys = { mute = true, group_mute = true, group_deafen = true, ptt_in = true, ptt_out = true }
local keysPerSecond = 10
local maxQueued = 32
local maxQueuedPerPlayer = 4
local maxQueueAgeSeconds = 2
local requestTimeoutSeconds = 2

local httpClient = nil
local queues = {} -- [player_id] = FIFO of { key, queuedAt }
local rotation = {} -- players with queued keys, served round robin
local queuedCount = 0
local buckets = {} -- [player_id] = { tokens, updatedAt }
local pttHeld = {} -- [player_id] = true between an accepted ptt_in and its ptt_out
local pttSent = {} -- [player_id] = true between a forwarded ptt_in and its ptt_out

-- Helpers
local function takeToken(player_id, now)
    local bucket = buckets[player_id]
    if not bucket then
        bucket = { tokens = keysPerSecond, updatedAt = now }
        buckets[player_id] = bucket
    end
    bucket.tokens = math.min(keysPerSecond, bucket.tokens + (now - bucket.updatedAt) * keysPerSecond)
    bucket.updatedAt = now
    if bucket.tokens < 1 then return false end
    bucket.tokens = bucket.tokens - 1
    return true
end

local function acceptKey(player_id, key, now)
    -- ptt_out only closes a ptt_in we let through, and is never rate limited
    if key == "ptt_out" then
        if not pttHeld[player_id] then return false end
        pttHeld[player_id] = nil
        return true
    end
    if key == "ptt_in" and pttHeld[player_id] then return false end
    if not takeToken(player_id, now) then return false end
    if key == "ptt_in" then pttHeld[player_id] = true end
    return true
end

local function removeQueue(player_id)
    local queue = queues[player_id]
    if not queue then return end
    queuedCount = queuedCount - #queue
    queues[player_id] = nil
    for i, queued in ipairs(rotation) do
        if queued == player_id then
            table.remove(rotation, i)
            return
        end
    end
end

local function dropOldest(player_id)
    local queue = queues[player_id]
    for i, entry in ipairs(queue or {}) do
        if entry.key ~= "ptt_out" then
            table.remove(queue, i)
            queuedCount = queuedCount - 1
            if #queue == 0 then removeQueue(player_id) end
            return true
        end
    end
    return false
end

-- when every slot is taken, the longest queue gives up a key
local function dropFromLongest()
    local players = {}
    for i, player_id in ipairs(rotation) do players[i] = player_id end
    table.sort(players, function(a, b) return #queues[a] > #queues[b] end)
    for _, player_id in ipairs(players) do
        if dropOldest(player_id) then return true end
    end
    return false
end

-- a press still in the queue is dropped with its release, the node never gets it after the key was let go
local function closePress(player_id)
    local queue = queues[player_id] or {}
    for i = #queue, 1, -1 do
        if queue[i].key == "ptt_in" then
            table.remove(queue, i)
            queuedCount = queuedCount - 1
            if #queue == 0 then removeQueue(player_id) end
            return false
        end
        if queue[i].key == "ptt_out" then return false end
    end
    return pttSent[player_id] == true
end

local function enqueue(player_id, key, now)
    local queue = queues[player_id]
    if key == "ptt_out" then
        if not closePress(player_id) then return true end
    else
        if queue and #queue >= maxQueuedPerPlayer and not dropOldest(player_id) then return false end
        if queuedCount >= maxQueued and not dropFromLongest() then return false end
    end

    queue = queues[player_id]
    if not queue then
        queue = {}
        queues[player_id] = queue
        rotation[#rotation + 1] = player_id
    end
    queue[#queue + 1] = { key = key, queuedAt = now }
    queuedCount = queuedCount + 1
    return true
end

-- a ptt_out closing a forwarded ptt_in goes first so no mic stays open, then one key per player in turn
local function dequeue()
    local index = 1
    for i, player_id in ipairs(rotation) do
        if pttSent[player_id] and queues[player_id][1].key == "ptt_out" then
            index = i
            break
        end
    end

    local player_id = table.remove(rotation, index)
    if not player_id then return nil end
    local queue = queues[player_id]
    local entry = table.remove(queue, 1)
    queuedCount = queuedCount - 1
    if #queue > 0 then
        rotation[#rotation + 1] = player_id
    else
        queues[player_id] = nil
    end
    return player_id, entry
end

local function shouldSend(player_id, entry, now)
    -- a late ptt_out still has to release push to talk, unless its ptt_in was dropped
    if entry.key == "ptt_out" then
        local open = pttSent[player_id]
        pttSent[player_id] = nil
        return open == true
    end
    if now - entry.queuedAt > maxQueueAgeSeconds then return false end
    if entry.key == "ptt_in" then pttSent[player_id] = true end
    return true
end

local function logResult(result)
    if result and not result.ok then
        logger.debug("Failed to forward a key event to the audio node: " .. tostring(result.err or ("HTTP " .. tostring(result.code))))
    end
end

-- Functions
local function init()
    logger.debug("Initializing Input Manager...")

    if initialized then return end
    MP.RegisterEvent("voice_keyEvent", "BeamVoiceInputKeyEventHandler")
    initialized = true
end

local function reset()
    queues = {}
    rotation = {}
    queuedCount = 0
    buckets = {}
    pttHeld = {}
    pttSent = {}
end

local function start(serverInfos)
    if httpClient then httpClient:close() end
    reset()
    httpClient = asyncHttp.fromUrl(serverInfos.http_url, { timeout = requestTimeoutSeconds })
    local ok, err = httpClient:startConnect()
    if not ok then
        logger.debugWarning("Could not open the key events connection yet: " .. tostring(err))
    end
end

local function stop()
    if httpClient then httpClient:close() end
    httpClient = nil
    reset()
end

local function removePlayer(player_id)
    removeQueue(player_id)
    buckets[player_id] = nil
    pttHeld[player_id] = nil
    pttSent[player_id] = nil
end

local function poll()
    if not httpClient then return end
    logResult(httpClient:poll())
    if httpClient:busy() then return end

    local now = socket.gettime()
    while true do
        local player_id, entry = dequeue()
        if not player_id then return end
        if shouldSend(player_id, entry, now) then
            local headers = {
                ["Authorization"] = "Bearer " .. authManager.getToken()
            }
            local started, err = httpClient:postJson("/key_event", headers, {
                playerid = player_id,
                key = entry.key
            })
            if not started then
                logResult({ ok = false, err = err })
                return
            end
            logResult(httpClient:poll())
            return
        end
    end
end

-- Event Handlers
function BeamVoiceInputKeyEventHandler(player_id, key)
    if type(key) ~= "string" or not allowedKeys[key] then return end
    if not httpClient or not positionsManager.existsPlayer(player_id) then return end

    local now = socket.gettime()
    if not acceptKey(player_id, key, now) then return end
    if not enqueue(player_id, key, now) then
        if key == "ptt_in" then pttHeld[player_id] = nil end
        return
    end

    if config.api and config.api.voice_keys == true then
        eventManager.emit("voiceKey", player_id, key)
    end
end

-- Exports
M.init = init
M.start = start
M.stop = stop
M.reset = reset
M.poll = poll
M.removePlayer = removePlayer

return M