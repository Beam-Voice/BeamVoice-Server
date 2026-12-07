-- Non-blocking keep-alive HTTP client, one request at a time

local socket = require("libs.socket")

local AsyncHttp = {}
AsyncHttp.__index = AsyncHttp

local READ_CHUNK = 16384

-- Helpers

local function buildRequest(method, path, headers, body)
    local parts = { method .. " " .. path .. " HTTP/1.1\r\n" }
    for k, v in pairs(headers) do
        parts[#parts + 1] = k .. ": " .. tostring(v) .. "\r\n"
    end
    parts[#parts + 1] = "\r\n"
    if body then parts[#parts + 1] = body end
    return table.concat(parts)
end

local function decodeChunked(data)
    local out = {}
    local pos = 1
    while true do
        local lineEnd = data:find("\r\n", pos, true)
        if not lineEnd then return nil end
        local size = tonumber(data:sub(pos, lineEnd - 1):match("^%s*(%x+)"), 16)
        if not size then return nil, "invalid chunk size" end
        pos = lineEnd + 2
        if size == 0 then
            local finish = data:find("\r\n", pos, true)
            if not finish then return nil end
            return table.concat(out)
        end
        if #data < pos + size + 1 then return nil end
        out[#out + 1] = data:sub(pos, pos + size - 1)
        pos = pos + size + 2
    end
end

local function parseResponse(buffer, closed)
    local headerEnd = buffer:find("\r\n\r\n", 1, true)
    if not headerEnd then return nil end

    local head = buffer:sub(1, headerEnd - 1)
    local code = tonumber(head:match("^HTTP/%d%.%d (%d+)"))
    if not code then return false, "invalid status line" end

    local headers = {}
    for line in head:gmatch("[^\r\n]+") do
        local k, v = line:match("^(.-):%s*(.*)$")
        if k then headers[k:lower()] = v end
    end

    local rest = buffer:sub(headerEnd + 4)
    local encoding = headers["transfer-encoding"]
    if encoding and encoding:lower():find("chunked", 1, true) then
        local body, err = decodeChunked(rest)
        if err then return false, err end
        if not body then return nil end
        return code, body, headers
    end

    local length = tonumber(headers["content-length"])
    if length then
        if #rest < length then return nil end
        return code, rest:sub(1, length), headers
    end

    -- no length: body ends when the connection closes
    if closed then return code, rest, headers end
    return nil
end

-- Class Methods

function AsyncHttp.new(host, port, options)
    local self = setmetatable({}, AsyncHttp)
    self.host = host
    self.port = port or 80
    self.timeout = (options and options.timeout) or 5 -- seconds per request
    self.sock = nil
    self.connected = false
    self.pending = nil
    return self
end

function AsyncHttp.fromUrl(url, options)
    local host, port = url:match("^(.+):(%d+)$")
    if not host then
        host = url
        port = 80
    end
    return AsyncHttp.new(host, tonumber(port), options)
end

function AsyncHttp:close()
    if self.sock then self.sock:close() end
    self.sock = nil
    self.connected = false
end

function AsyncHttp:busy()
    return self.pending ~= nil
end

function AsyncHttp:startConnect()
    self:close()
    local sock, err = socket.tcp()
    if not sock then return false, err end
    sock:settimeout(0)
    local ok, connectErr = sock:connect(self.host, self.port)
    self.sock = sock
    if ok then
        self.connected = true
        return true
    end
    if connectErr == "timeout" or connectErr == "Operation already in progress" then
        return true
    end
    self:close()
    return false, connectErr
end

function AsyncHttp:fail(err)
    self.pending = nil
    self:close()
    return { ok = false, code = 0, body = nil, err = err }
end

function AsyncHttp:postJson(path, customHeaders, jsonBody)
    if self.pending then return false, "busy" end

    local body = Util.JsonEncode(jsonBody or {})
    local headers = {
        ["Content-Type"] = "application/json",
        ["Content-Length"] = tostring(#body),
        ["Host"] = self.host .. ":" .. self.port,
        ["Connection"] = "keep-alive",
    }
    for k, v in pairs(customHeaders or {}) do headers[k] = v end

    if not self.sock then
        local ok, err = self:startConnect()
        if not ok then return false, err end
    end

    self.pending = {
        data = buildRequest("POST", path, headers, body),
        sent = 0,
        received = "",
        startedAt = socket.gettime(),
    }
    return true
end

function AsyncHttp:poll()
    local p = self.pending
    if not p then return nil end

    if socket.gettime() - p.startedAt > self.timeout then
        return self:fail("timeout after " .. self.timeout .. "s")
    end

    if not self.connected then
        local _, writable = socket.select(nil, { self.sock }, 0)
        if not writable or not writable[1] then return nil end
        local ok, err = self.sock:connect(self.host, self.port)
        if not ok and err ~= "already connected" then
            return self:fail("connect: " .. tostring(err))
        end
        self.connected = true
    end

    if p.sent < #p.data then
        local last, err, partial = self.sock:send(p.data, p.sent + 1)
        if last then
            p.sent = last
        elseif err == "timeout" then
            p.sent = partial or p.sent
            return nil
        else
            -- stale keep-alive connection, retry once
            if p.sent == 0 and not p.retried then
                p.retried = true
                local ok = self:startConnect()
                if ok then return nil end
            end
            return self:fail("send: " .. tostring(err))
        end
        if p.sent < #p.data then return nil end
    end

    local closed = false
    while true do
        local data, err, partial = self.sock:receive(READ_CHUNK)
        local chunk = data or partial
        if chunk and #chunk > 0 then p.received = p.received .. chunk end
        if not data then
            if err == "closed" then closed = true end
            if err ~= "timeout" and err ~= "closed" then
                return self:fail("receive: " .. tostring(err))
            end
            break
        end
    end

    local code, body, headers = parseResponse(p.received, closed)
    if code == nil then
        if closed then
            if p.received == "" and not p.retried then
                -- stale keep-alive connection, retry once
                p.retried = true
                p.sent = 0
                local ok = self:startConnect()
                if ok then return nil end
            end
            return self:fail("connection closed before the response")
        end
        return nil
    end
    if code == false then return self:fail(body) end

    self.pending = nil
    local connection = headers["connection"]
    if closed or (connection and connection:lower() == "close") then self:close() end

    if body ~= "" and (body:sub(1, 1) == "{" or body:sub(1, 1) == "[") then
        body = Util.JsonDecode(body)
    end
    return { ok = code == 200, code = code, body = body }
end

return AsyncHttp
