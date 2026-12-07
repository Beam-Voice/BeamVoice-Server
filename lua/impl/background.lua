-- Shell commands that do not block the plugin, for code running in background.spawn

local M = {}

local IS_WINDOWS = package.config:sub(1, 1) == "\\"
local TIMER = "BeamVoiceInternal:background"

M.timeout = 120 -- seconds per command
M.interval = 100
M.tempDir = IS_WINDOWS and (os.getenv("TEMP") or ".") or nil -- nil: os.tmpname

local tasks = {}
local byThread = setmetatable({}, { __mode = "k" })
local ticking = false
local counter = 0

local function quote(value)
    if IS_WINDOWS then return '"' .. value .. '"' end
    return "'" .. value:gsub("'", "'\\''") .. "'"
end

local function current()
    local task = byThread[coroutine.running()]
    if task and coroutine.isyieldable() then return task end
    return nil
end

-- starts the command detached, its exit code lands in statusPath when it ends
function M.launch(command, outPath, statusPath)
    local line
    if IS_WINDOWS then
        line = 'start "" /b cmd /v:on /c "' .. command .. " >" .. quote(outPath) .. " 2>NUL & >" .. quote(statusPath .. ".tmp")
            .. " echo !errorlevel! & move /y " .. quote(statusPath .. ".tmp") .. " " .. quote(statusPath) .. ' >NUL" >NUL 2>&1'
    else
        line = "{ (" .. command .. ") >" .. quote(outPath) .. " 2>/dev/null </dev/null; s=$?; [ -e " .. quote(outPath)
            .. " ] && echo $s >" .. quote(statusPath) .. "; } >/dev/null 2>&1 &"
    end
    local ok = os.execute(line)
    return ok == true or ok == 0
end

local function readFile(path)
    local file = io.open(path, "r")
    if not file then return nil end
    local data = file:read("a")
    file:close()
    return data
end

local function readStatus(path)
    local data = readFile(path)
    return data and tonumber(data:match("%-?%d+"))
end

-- os.tmpname: a new file with a random name, private to this user
local function tempFile(suffix)
    if not M.tempDir then
        local ok, path = pcall(os.tmpname)
        return ok and path or nil
    end
    counter = counter + 1
    return M.tempDir .. (IS_WINDOWS and "\\" or "/") .. "beamvoice-" .. os.time() .. "-" .. counter .. suffix
end

-- inside a task: output, exit code, or "", nil, error
local function run(command, timeout)
    timeout = timeout or M.timeout
    local outPath, statusPath = tempFile(".out"), tempFile(".status")
    local file = outPath and statusPath and io.open(outPath, "w")
    if file then file:close() end
    if not file or not M.launch(command, outPath, statusPath) then
        for _, path in pairs({ outPath, statusPath }) do os.remove(path) end
        if not file then return "", nil, "cannot write to " .. (M.tempDir or "/tmp") end
        return "", nil, "could not start " .. command:match("^%S*")
    end

    local deadline = os.time() + timeout
    local code = readStatus(statusPath)
    -- quick commands (command -v, touch) end here, without waiting for the timer
    for _ = 1, 10 do
        if code then break end
        MP.Sleep(5)
        code = readStatus(statusPath)
    end
    while not code and os.time() < deadline do
        coroutine.yield()
        code = readStatus(statusPath)
    end
    local output = code and readFile(outPath) or ""
    os.remove(outPath)
    os.remove(statusPath)
    if not code then
        logger.warning("Stopped waiting for " .. command:match("^%S*") .. " after " .. timeout .. " s.")
        return "", nil, "timed out after " .. timeout .. " s"
    end
    return output, code
end

function M.capture(command, timeout)
    if current() then return run(command, timeout) end
    local pipe, err = io.popen(command)
    if not pipe then return "", nil, err end
    local output = pipe:read("a") or ""
    local ok, _, code = pipe:close()
    return output, ok and 0 or code
end

-- same results as os.execute
function M.execute(command, timeout)
    if command == nil or not current() then return os.execute(command) end
    local _, code, err = run(command, timeout)
    if not code then return nil, err end
    if code == 0 then return true, "exit", 0 end
    return nil, "exit", code
end

-- what io.popen returns, once the command has ended
local Pipe = {}
Pipe.__index = Pipe

local function readOne(self, format)
    local data, pos = self.data, self.pos
    if type(format) == "number" then
        if pos > #data then return nil end
        self.pos = pos + format
        return data:sub(pos, pos + format - 1)
    end
    format = tostring(format):gsub("^%*", ""):sub(1, 1)
    if format == "a" then
        self.pos = #data + 1
        return data:sub(pos)
    end
    if format ~= "l" and format ~= "L" then error("bad argument #1 to 'read' (invalid format)", 3) end
    if pos > #data then return nil end
    local stop = data:find("\n", pos, true) or #data
    self.pos = stop + 1
    local line = data:sub(pos, stop)
    if format == "l" then line = line:gsub("\n$", "") end
    return line
end

function Pipe:read(...)
    local n = select("#", ...)
    if n == 0 then return readOne(self, "l") end
    local results = {}
    for i = 1, n do
        results[i] = readOne(self, (select(i, ...)))
        if results[i] == nil then return table.unpack(results, 1, i) end
    end
    return table.unpack(results, 1, n)
end

function Pipe:lines(...)
    local formats = table.pack(...)
    return function() return self:read(table.unpack(formats, 1, formats.n)) end
end

function Pipe:close()
    if self.code == 0 then return true, "exit", 0 end
    return nil, "exit", self.code
end

local function popen(command, mode)
    if not current() or (mode and mode ~= "r") then return io.popen(command, mode) end
    local output, code, err = run(command)
    if not code then return nil, err end
    return setmetatable({ data = output, pos = 1, code = code }, Pipe)
end

-- globals for load() whose io.popen and os.execute do not block inside a task
function M.env()
    return setmetatable({
        io = setmetatable({ popen = popen }, { __index = io }),
        os = setmetatable({ execute = M.execute }, { __index = os }),
    }, { __index = _G })
end

local function resume(task)
    local result = table.pack(coroutine.resume(task.co))
    if coroutine.status(task.co) ~= "dead" then return end
    for i, other in ipairs(tasks) do
        if other == task then
            table.remove(tasks, i)
            break
        end
    end
    if not task.onDone then
        if not result[1] then logger.error("A background task failed: " .. tostring(result[2])) end
        return
    end
    local ok, err = pcall(task.onDone, table.unpack(result, 1, result.n))
    if not ok then logger.error("A background task failed: " .. tostring(err)) end
end

-- runs fn in a coroutine, onDone(ok, ...) gets its results or false and the error
function M.spawn(fn, onDone)
    local task = { co = coroutine.create(fn), onDone = onDone }
    byThread[task.co] = task
    tasks[#tasks + 1] = task
    resume(task)
    if #tasks > 0 and not ticking then
        ticking = true
        MP.RegisterEvent(TIMER, "BeamVoiceBackgroundTimerHandler")
        MP.CreateEventTimer(TIMER, M.interval)
    end
end

function BeamVoiceBackgroundTimerHandler()
    for _, task in ipairs({ table.unpack(tasks) }) do resume(task) end
    if #tasks == 0 and ticking then
        ticking = false
        MP.CancelEventTimer(TIMER)
    end
end

return M
