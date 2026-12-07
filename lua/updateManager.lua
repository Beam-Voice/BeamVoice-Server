-- voice version / voice update

local config = require("config")
local setTimeout = require("impl.setTimeout")
local background = require("impl.background")

local M = {}

local REPO = "Beam-Voice/BeamVoice-Server"
local CHECK_INTERVAL_MS = 60 * 60 * 1000
local IS_WINDOWS = package.config:sub(1, 1) == "\\"
local NULL = IS_WINDOWS and "NUL" or "/dev/null"

local function capture(command)
    return background.capture(command .. " 2>" .. NULL)
end

local function quoteArg(value)
    if IS_WINDOWS then return '"' .. value .. '"' end
    return "'" .. value:gsub("'", "'\\''") .. "'"
end

local function readVersionFile()
    local file = io.open(pluginPath .. "/VERSION", "r")
    if not file then return nil end
    local version = (file:read("a") or ""):gsub("%s+", "")
    file:close()
    return version ~= "" and version or nil
end

function M.current()
    local version = readVersionFile()
    if version and version:match("^v%d") then return { kind = "release", label = version } end
    if version then return { kind = "dev", label = version } end
    if FS.Exists(pluginPath .. "/.git") then return { kind = "dev", label = "git checkout" } end
    return { kind = "unknown", label = "unknown version" }
end

function M.describe()
    local current = M.current()
    if current.kind == "release" then return "BeamVoice " .. current.label end
    if current.kind == "dev" then return "BeamVoice development build (" .. current.label .. ")" end
    return "BeamVoice, unknown version (no VERSION file: installed by hand from an older release)"
end

local function clientFolder()
    return (pluginPath:match("^(.*)/[^/]+/[^/]+$") or "Resources") .. "/Client"
end

-- the client release writes its version as the zip comment, the last bytes of the file
local function clientVersion(path)
    local file = io.open(path, "rb")
    if not file then return nil, "cannot open it" end
    local size = file:seek("end") or 0
    local tail = math.min(size, 22 + 65535)
    file:seek("set", size - tail)
    local data = file:read(tail) or ""
    file:close()

    for i = #data - 21, 1, -1 do
        if data:sub(i, i + 3) == "PK\5\6" then
            local length = data:byte(i + 20) + data:byte(i + 21) * 256
            if i + 21 + length == #data then
                local version = data:sub(i + 22):match("^%s*(v?%d+%.%d+%.?%d*)%s*$")
                if version then return version end
                return nil, "no version in the zip comment, released before this check or repacked"
            end
        end
    end
    return nil, "not a zip file"
end

-- every BeamVoice zip in Resources/Client, with its version
local function clientMods()
    local folder = clientFolder()
    local mods = {}
    for _, name in ipairs(FS.Exists(folder) and FS.ListFiles(folder) or {}) do
        local lower = name:lower()
        if lower:find("beamvoice", 1, true) and lower:match("%.zip$") then
            local version, err = clientVersion(folder .. "/" .. name)
            mods[#mods + 1] = { name = name, version = version, err = err }
        end
    end
    table.sort(mods, function(a, b) return a.name < b.name end)
    return folder, mods
end

-- the client mod players download, and whether it matches this plugin
function M.describeClient()
    local current = M.current()
    local folder, mods = clientMods()
    local fix = current.kind == "release" and " Run `voice update force` to reinstall BeamVoice with its client mod." or ""

    if #mods == 0 then
        return "No BeamVoice client mod in " .. folder .. ", players cannot use the voice chat." .. fix, false
    end
    if #mods > 1 then
        local list = {}
        for i, mod in ipairs(mods) do list[i] = mod.name .. " (" .. (mod.version or "unknown version") .. ")" end
        return "Several BeamVoice client mods in " .. folder .. ": " .. table.concat(list, ", ") .. ". Players get all of them, keep only one.", false
    end

    local mod = mods[1]
    local path = folder .. "/" .. mod.name
    if not mod.version then
        return "Client mod " .. path .. ", unknown version (" .. mod.err .. ")." .. fix, false
    end
    if current.kind == "release" and (mod.version:gsub("^v", "")) ~= (current.label:gsub("^v", "")) then
        return "Client mod " .. path .. " is " .. mod.version .. ", it does not match BeamVoice " .. current.label .. "." .. fix, false
    end
    return "Client mod " .. mod.version .. " (" .. path .. ")", true
end

local function latestTag(maxTime)
    if not IS_WINDOWS and capture("command -v curl") == "" then
        return nil, "curl is needed to check for updates. Install it (e.g. apt install curl)."
    end
    local out = capture("curl -sSL --max-time " .. (maxTime or 15) .. " -w " .. quoteArg("\\n%{http_code}") .. " -H "
        .. quoteArg("Accept: application/vnd.github+json") .. " "
        .. quoteArg("https://api.github.com/repos/" .. REPO .. "/releases/latest"))
    local body, status = out:match("^(.*)\n(%d%d%d)%s*$")
    status = tonumber(status) or 0
    if status == 403 or status == 429 then
        return nil, "GitHub refused the request (rate limit). Wait a few minutes and try again."
    end
    if status ~= 200 then
        return nil, "Could not reach GitHub (" .. (status == 0 and "no connection" or ("HTTP " .. status)) .. ")."
    end
    local release = Util.JsonDecode(body)
    if type(release) ~= "table" or type(release.tag_name) ~= "string" then
        return nil, "Unexpected answer from GitHub."
    end
    return release.tag_name
end

function M.check()
    local current = M.current()
    local tag, err = latestTag()
    if not tag then return false, err end
    if current.kind == "release" and current.label == tag then
        return true, "BeamVoice is up to date (" .. tag .. ")."
    end
    if current.kind == "release" then
        return true, "Installed: " .. current.label .. ". Latest: " .. tag .. ". Run `voice update` to install it."
    end
    return true, M.describe() .. ". Latest release: " .. tag .. ". Run `voice update force` to replace this build with it."
end

function M.update(force)
    local current = M.current()
    local tag, err = latestTag()
    if not tag then return false, err end

    if current.kind == "release" and current.label == tag and not force then
        return true, "BeamVoice " .. tag .. " is already installed. Use `voice update force` to reinstall it."
    end
    if current.kind ~= "release" and not force then
        return false, "This is a " .. (current.kind == "dev" and "development build (" .. current.label .. ")" or "BeamVoice of unknown version")
            .. ". `voice update force` replaces it with the latest release (" .. tag .. ")."
    end

    logger.info("Downloading the BeamVoice " .. tag .. " installer...")
    local source, code = capture("curl -fsSL " .. quoteArg("https://raw.githubusercontent.com/" .. REPO .. "/" .. tag .. "/installer/install.lua"))
    if code ~= 0 or source == "" then
        return false, "Release " .. tag .. " has no installer (it predates `voice update`). Update by hand: https://github.com/" .. REPO .. "/releases"
    end
    local installer, loadErr = load(source, "install.lua", "bt", background.env())
    if not installer then return false, "The installer of " .. tag .. " is invalid: " .. tostring(loadErr) end

    local ok, success, message = pcall(installer, {
        mode = "update",
        version = tag,
        force = true,
        pluginDir = pluginPath,
        quiet = true,
    })
    if not ok then return false, "Update failed: " .. tostring(success) end
    return success, message
end

-- voice update [check|force] in the background, BeamMP drops a console reply after 5 s
local running = nil

function M.run(arg)
    if running then
        return logger.format((running == "check" and "An update check" or "An update") .. " is already running, its result will show here.", "yellow")
    end
    running = arg == "check" and "check" or "update"
    local replied, result = false, nil
    background.spawn(function()
        if arg == "check" then return M.check() end
        return M.update(arg == "force")
    end, function(ok, success, message)
        running = nil
        if not ok then success, message = false, (arg == "check" and "Update check failed: " or "Update failed: ") .. tostring(success) end
        result = logger.format(message or "", success and "green" or "red")
        if not replied then return end
        if success then logger.info(result) else logger.error(result) end
    end)
    replied = true
    if result then return result end
    if arg == "check" then return "Checking for a BeamVoice update, the result will show here in a few seconds." end
    return "Checking for a BeamVoice update, it installs in the background and the result will show here."
end

-- Hourly check, curl runs in the background so the plugin never waits on it
local checkFile = nil
local firstCheckScheduled = false

local function parseVersion(version)
    local major, minor, patch = tostring(version):match("^v?(%d+)%.(%d+)%.?(%d*)")
    if not major then return nil end
    return { tonumber(major), tonumber(minor), tonumber(patch) or 0 }
end

local function isNewer(latest, installed)
    local l, i = parseVersion(latest), parseVersion(installed)
    if not l or not i then return latest ~= installed end
    for k = 1, 3 do
        if l[k] ~= i[k] then return l[k] > i[k] end
    end
    return false
end

local function readCheck()
    local path = checkFile
    checkFile = nil
    if not path then return end
    local file = io.open(path, "r")
    local body = file and file:read("a") or ""
    if file then file:close() end
    os.remove(path)

    local release = body ~= "" and Util.JsonDecode(body) or nil
    if type(release) ~= "table" or type(release.tag_name) ~= "string" then return end
    local current = M.current()
    if current.kind == "release" and isNewer(release.tag_name, current.label) then
        logger.warning(logger.format("BeamVoice " .. release.tag_name .. " is available (installed: " .. current.label .. "). Run 'voice update' to install it.", "red"))
    end
end

local function startCheck()
    if checkFile then return end
    local dir = IS_WINDOWS and (os.getenv("TEMP") or ".") or "/tmp"
    checkFile = dir .. (IS_WINDOWS and "\\" or "/") .. "beamvoice-update-" .. os.time() .. ".json"
    local command = "curl -sL --max-time 20 -H " .. quoteArg("Accept: application/vnd.github+json")
        .. " -o " .. quoteArg(checkFile) .. " " .. quoteArg("https://api.github.com/repos/" .. REPO .. "/releases/latest")
    if IS_WINDOWS then
        os.execute('start "" /b ' .. command .. " >NUL 2>&1")
    else
        os.execute(command .. " >/dev/null 2>&1 &")
    end
    setTimeout(30 * 1000, readCheck)
end

function BeamVoiceUpdateCheckTimerHandler()
    startCheck()
end

function M.startChecks()
    if config.check_updates == false then return end
    if M.current().kind ~= "release" then return end
    MP.RegisterEvent("BeamVoiceInternal:updateCheck", "BeamVoiceUpdateCheckTimerHandler")
    MP.CancelEventTimer("BeamVoiceInternal:updateCheck")
    MP.CreateEventTimer("BeamVoiceInternal:updateCheck", CHECK_INTERVAL_MS)
    -- main.lua can be hot reloaded, the first check runs once
    if not firstCheckScheduled then
        firstCheckScheduled = true
        -- first check after a minute: the timer above waits an hour, and a server restarting in a loop would hit the GitHub rate limit
        setTimeout(60 * 1000, startCheck)
    end
end

M.isNewer = isNewer
M.latest = latestTag

return M
