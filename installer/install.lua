-- BeamVoice installer, run from the BeamMP console (see README)
-- Options: BeamVoiceInstall = { version = "v1.2.0", target = "ubuntu-22.04", force = true }
-- Kept out of the plugin root because BeamMP runs every .lua file there

local SERVER_REPO = "Beam-Voice/BeamVoice-Server"
local CLIENT_REPO = "Beam-Voice/BeamVoice-Client"
local CLIENT_ZIP = "BeamVoice.zip"
local LINUX_TARGETS = { "debian-12", "debian-13", "ubuntu-22.04", "ubuntu-24.04" }

local args = ...
local opts = type(args) == "table" and args or (type(BeamVoiceInstall) == "table" and BeamVoiceInstall) or {}
local IS_WINDOWS = package.config:sub(1, 1) == "\\"
local NULL = IS_WINDOWS and "NUL" or "/dev/null"
local TEMP = IS_WINDOWS and (os.getenv("TEMP") or os.getenv("TMP") or ".") or (os.getenv("TMPDIR") or "/tmp")
local WORK_DIR = TEMP:gsub("\\", "/"):gsub("/$", "") .. "/beamvoice-install-" .. os.time()

local function log(message)
    print("[BeamVoice installer] " .. message)
end

-- Helpers

local function arg(value)
    if IS_WINDOWS then return '"' .. value .. '"' end
    return "'" .. value:gsub("'", "'\\''") .. "'"
end

local function quote(path)
    if IS_WINDOWS then return arg((path:gsub("/", "\\"))) end
    return arg(path)
end

local function run(command)
    local ok = os.execute(command .. " >" .. NULL .. " 2>&1")
    return ok == true or ok == 0
end

local function capture(command)
    local pipe = io.popen(command .. " 2>" .. NULL)
    if not pipe then return "", false end
    local output = pipe:read("a") or ""
    local ok = pipe:close()
    return output, ok == true
end

local function have(tool)
    if IS_WINDOWS then return run("where " .. tool) end
    return run("command -v " .. tool)
end

local function trim(s)
    return (s or ""):gsub("^%s+", ""):gsub("%s+$", "")
end

local function readFile(path)
    local f = io.open(path, "rb")
    if not f then return nil end
    local data = f:read("a")
    f:close()
    return data
end

local function writeFile(path, data)
    local f = io.open(path, "wb")
    if not f then return false end
    f:write(data)
    f:close()
    return true
end

local function removeTree(path)
    if not FS.Exists(path) then return true end
    if FS.IsFile(path) then return FS.Remove(path) end
    if IS_WINDOWS then return run("rmdir /s /q " .. quote(path)) end
    return run("rm -rf " .. quote(path))
end

local function listTree(dir, prefix, out)
    out = out or {}
    prefix = prefix or ""
    if not FS.Exists(dir) or not FS.IsDirectory(dir) then return out end
    for _, name in ipairs(FS.ListFiles(dir) or {}) do
        out[#out + 1] = prefix .. name
    end
    for _, name in ipairs(FS.ListDirectories(dir) or {}) do
        listTree(dir .. "/" .. name, prefix .. name .. "/", out)
    end
    return out
end

local function fetchJson(url)
    local out = capture("curl -sSL -w " .. arg("\n%{http_code}") .. " -H " .. arg("Accept: application/vnd.github+json") .. " " .. arg(url))
    local body, status = out:match("^(.*)\n(%d%d%d)%s*$")
    status = tonumber(status) or 0
    if status ~= 200 or not body or body == "" then return nil, status end
    local decoded = Util.JsonDecode(body)
    return type(decoded) == "table" and decoded or nil, status
end

local function download(url, dest)
    return run("curl -fsSL -o " .. quote(dest) .. " " .. arg(url)) and FS.Exists(dest)
end

local function sha256(path)
    local out
    if IS_WINDOWS then
        out = capture("certutil -hashfile " .. quote(path) .. " SHA256")
        for line in out:gmatch("[^\r\n]+") do
            local hex = line:gsub("%s", "")
            if #hex == 64 and hex:match("^%x+$") then return hex:lower() end
        end
        return nil
    end
    if have("sha256sum") then
        out = capture("sha256sum " .. quote(path))
    elseif have("shasum") then
        out = capture("shasum -a 256 " .. quote(path))
    else
        return nil
    end
    local hex = out:match("^(%x+)")
    return hex and hex:lower() or nil
end

local function verify(path, asset)
    local expected = type(asset.digest) == "string" and asset.digest:match("^sha256:(%x+)$")
    if not expected then
        log("No checksum published for " .. asset.name .. ", skipping the check.")
        return true
    end
    local actual = sha256(path)
    if not actual then
        log("No SHA-256 tool found, skipping the check of " .. asset.name .. ".")
        return true
    end
    return actual == expected:lower()
end

local function unzip(zip, dest)
    FS.CreateDirectory(dest)
    if IS_WINDOWS then
        if run("tar -xf " .. quote(zip) .. " -C " .. quote(dest)) then return true end
        return run("powershell -NoProfile -Command " .. arg("Expand-Archive -Force -LiteralPath '" .. zip:gsub("/", "\\") .. "' -DestinationPath '" .. dest:gsub("/", "\\") .. "'"))
    end
    if have("unzip") then return run("unzip -q -o " .. quote(zip) .. " -d " .. quote(dest)) end
    if have("python3") then
        return run("python3 -c " .. arg("import sys,zipfile;zipfile.ZipFile(sys.argv[1]).extractall(sys.argv[2])") .. " " .. quote(zip) .. " " .. quote(dest))
    end
    if have("bsdtar") then return run("bsdtar -xf " .. quote(zip) .. " -C " .. quote(dest)) end
    return false, "no tool to unpack zip files: install unzip (apt install unzip) and try again"
end

-- old mtime so BeamMP does not hot reload main.lua before the restart
local function backdate(path)
    if IS_WINDOWS then
        return run("powershell -NoProfile -Command " .. arg("(Get-Item -LiteralPath '" .. path:gsub("/", "\\") .. "').LastWriteTime = '2000-01-01'"))
    end
    return run("touch -t 200001010000 " .. quote(path))
end

local function resourceFolder()
    local fromEnv = os.getenv("BEAMMP_RESOURCE_FOLDER")
    if fromEnv and fromEnv ~= "" then return (fromEnv:gsub("\\", "/"):gsub("/$", "")) end
    local config = readFile("ServerConfig.toml") or ""
    local folder = config:match('\nResourceFolder%s*=%s*"([^"]+)"') or config:match('^ResourceFolder%s*=%s*"([^"]+)"')
    return ((folder or "Resources"):gsub("\\", "/"):gsub("/$", ""))
end

local function findPluginDir(resources)
    local serverDir = resources .. "/Server"
    for _, name in ipairs(FS.Exists(serverDir) and FS.ListDirectories(serverDir) or {}) do
        local main = readFile(serverDir .. "/" .. name .. "/main.lua") or ""
        if main:find("BeamVoice", 1, true) and main:find("authManager", 1, true) then
            return serverDir .. "/" .. name
        end
    end
    return serverDir .. "/BeamVoice"
end

local function osRelease()
    local info = {}
    for line in (readFile("/etc/os-release") or ""):gmatch("[^\n]+") do
        local k, v = line:match("^([%w_]+)=(.*)$")
        if k then info[k] = v:gsub('^"', ""):gsub('"$', "") end
    end
    return info
end

local function detectTarget()
    if opts.target then return opts.target end
    if IS_WINDOWS then return "windows" end

    local arch = trim(capture("uname -m"))
    if arch ~= "" and arch ~= "x86_64" and arch ~= "amd64" then
        return nil, "BeamVoice is only built for x86_64 servers (this one is " .. arch .. ")."
    end

    local info = osRelease()
    local id, version = info.ID or "", info.VERSION_ID or ""
    local like = " " .. (info.ID_LIKE or "") .. " "
    local candidates = { id .. "-" .. version }
    -- derivatives like Mint name their Ubuntu/Debian base
    local ubuntuBase = { jammy = "22.04", noble = "24.04" }
    local debianBase = { bookworm = "12", trixie = "13" }
    if like:find(" ubuntu ", 1, true) and ubuntuBase[info.UBUNTU_CODENAME or ""] then
        candidates[#candidates + 1] = "ubuntu-" .. ubuntuBase[info.UBUNTU_CODENAME]
    end
    if like:find(" debian ", 1, true) and debianBase[info.VERSION_CODENAME or ""] then
        candidates[#candidates + 1] = "debian-" .. debianBase[info.VERSION_CODENAME]
    end
    for _, candidate in ipairs(candidates) do
        for _, target in ipairs(LINUX_TARGETS) do
            if candidate == target then return target end
        end
    end
    return nil, "No BeamVoice build for " .. (info.PRETTY_NAME or "this system") .. ". Available: "
        .. table.concat(LINUX_TARGETS, ", ") .. ". To try the closest one, type "
        .. 'BeamVoiceInstall = { target = "ubuntu-22.04" } before the install line.'
end

local function release(repo, tag)
    local path = tag and ("releases/tags/" .. tag) or "releases/latest"
    return fetchJson("https://api.github.com/repos/" .. repo .. "/" .. path)
end

local function stamp(iso)
    local y, mo, d, h, mi, se = tostring(iso):match("^(%d+)-(%d+)-(%d+)T(%d+):(%d+):(%d+)")
    if not y then return 0 end
    return ((((tonumber(y) * 12 + tonumber(mo)) * 31 + tonumber(d)) * 24 + tonumber(h)) * 60 + tonumber(mi)) * 60 + tonumber(se)
end

-- same tag, else the newest client published up to a day after the server release
local function matchingClient(serverRelease)
    local same = release(CLIENT_REPO, serverRelease.tag_name)
    if same then return same end
    local list = fetchJson("https://api.github.com/repos/" .. CLIENT_REPO .. "/releases?per_page=50")
    if type(list) ~= "table" then return nil end
    local limit = stamp(serverRelease.published_at) + 24 * 3600
    local best
    for _, rel in ipairs(list) do
        local t = stamp(rel.published_at)
        if not rel.draft and not rel.prerelease and t <= limit and (not best or t > stamp(best.published_at)) then
            best = rel
        end
    end
    return best
end

local function findAsset(rel, name)
    for _, asset in ipairs(rel.assets or {}) do
        if asset.name == name then return asset end
    end
    return nil
end

-- Install

-- file by file: dlls loaded by the server are locked on Windows
local function applyPlugin(newDir, pluginDir, hadPlugin)
    local newFiles = listTree(newDir)
    local keep = { VERSION = true }
    local locked = {}
    for _, rel in ipairs(newFiles) do
        keep[rel] = true
        local target = pluginDir .. "/" .. rel
        FS.CreateDirectory(FS.GetParentFolder(target))
        if FS.Exists(target) and not FS.Remove(target) then
            if rel:match("^lib/") then
                locked[#locked + 1] = rel
            else
                return false, "could not replace " .. target .. " (file in use or no permission)"
            end
        else
            local ok, err = FS.Copy(newDir .. "/" .. rel, target)
            if not ok then return false, "could not write " .. target .. ": " .. tostring(err) end
        end
    end
    if hadPlugin then
        for _, rel in ipairs(listTree(pluginDir)) do
            if not keep[rel] then FS.Remove(pluginDir .. "/" .. rel) end
        end
        for _, rel in ipairs(newFiles) do
            if not rel:find("/", 1, true) and rel:match("%.lua$") then backdate(pluginDir .. "/" .. rel) end
        end
    end
    if #locked > 0 then
        log("Kept the native libraries in use (" .. table.concat(locked, ", ") .. "): they are replaced at the next update if they change.")
    end
    return true
end

local function main()
    if type(FS) ~= "table" or type(Util) ~= "table" then
        return false, "Run this from the BeamMP server console (type `lua` first)."
    end
    if not have("curl") then
        return false, "curl is needed to download BeamVoice. Install it (e.g. apt install curl) and try again."
    end

    local mode = opts.mode or "install"
    local resources = resourceFolder()
    local pluginDir = opts.pluginDir or findPluginDir(resources)
    pluginDir = (pluginDir:gsub("\\", "/"):gsub("/$", ""))
    local hadPlugin = FS.Exists(pluginDir .. "/main.lua")
    local installed = hadPlugin and trim(readFile(pluginDir .. "/VERSION")) or nil
    if installed == "" then installed = nil end

    log("Checking the latest BeamVoice release...")
    local serverRelease, status = release(SERVER_REPO, opts.version)
    if not serverRelease or not serverRelease.tag_name then
        if status == 404 and opts.version then
            return false, "BeamVoice " .. opts.version .. " does not exist. See https://github.com/" .. SERVER_REPO .. "/releases"
        end
        if status == 403 or status == 429 then
            return false, "GitHub refused the request (rate limit). Wait a few minutes and try again."
        end
        return false, "Could not reach GitHub (" .. (status == 0 and "no connection" or ("HTTP " .. status))
            .. "). Check the internet access of this machine."
    end
    local tag = serverRelease.tag_name

    if mode == "check" then
        if installed == tag then return true, "BeamVoice is up to date (" .. tag .. ")." end
        return true, "Installed: " .. (installed or "unknown version") .. ". Latest: " .. tag .. ". Run `voice update` to install it."
    end
    if installed == tag and not opts.force then
        local how = opts.quiet and "Use `voice update force` to reinstall it."
            or "To reinstall it, type BeamVoiceInstall = { force = true } first, then the install line again."
        return true, "BeamVoice " .. tag .. " is already installed. " .. how
    end

    local target, targetErr = detectTarget()
    if not target then return false, targetErr end
    local serverAsset = findAsset(serverRelease, "BeamVoice-Server-" .. target .. "-x86_64.zip")
    if not serverAsset then
        local names = {}
        for _, a in ipairs(serverRelease.assets or {}) do names[#names + 1] = a.name end
        return false, "Release " .. tag .. " has no build for " .. target .. " (available: " .. table.concat(names, ", ") .. ")."
    end

    local clientRelease = matchingClient(serverRelease)
    local clientAsset = clientRelease and findAsset(clientRelease, CLIENT_ZIP)
    if not clientAsset then return false, "Could not find the BeamVoice client mod release on GitHub." end
    if clientRelease.tag_name ~= tag then
        log("No client mod " .. tag .. ", using " .. tostring(clientRelease.tag_name) .. ", the one released with it.")
    end

    FS.CreateDirectory(WORK_DIR .. "/download")
    local serverZip = WORK_DIR .. "/download/" .. serverAsset.name
    local clientZip = WORK_DIR .. "/download/" .. CLIENT_ZIP

    log("Downloading " .. serverAsset.name .. " (" .. tag .. ")...")
    if not download(serverAsset.browser_download_url, serverZip) then return false, "Download failed: " .. serverAsset.name end
    if not verify(serverZip, serverAsset) then return false, "Checksum mismatch for " .. serverAsset.name .. ", nothing was installed." end
    log("Downloading the client mod " .. CLIENT_ZIP .. " (" .. tostring(clientRelease.tag_name) .. ")...")
    if not download(clientAsset.browser_download_url, clientZip) then return false, "Download failed: " .. CLIENT_ZIP end
    if not verify(clientZip, clientAsset) then return false, "Checksum mismatch for " .. CLIENT_ZIP .. ", nothing was installed." end

    local newDir = WORK_DIR .. "/new"
    local unzipped, unzipErr = unzip(serverZip, newDir)
    if not unzipped or not FS.Exists(newDir .. "/main.lua") then
        return false, "Could not unpack " .. serverAsset.name .. (unzipErr and (": " .. unzipErr) or ".")
    end

    log("Installing in " .. pluginDir .. "...")
    FS.CreateDirectory(pluginDir)
    local applied, applyErr = applyPlugin(newDir, pluginDir, hadPlugin)
    if not applied then return false, "Install failed: " .. applyErr end
    writeFile(pluginDir .. "/VERSION", tag .. "\n")

    local clientDir = resources .. "/Client"
    FS.CreateDirectory(clientDir)
    local clientTarget = clientDir .. "/" .. CLIENT_ZIP
    if FS.Exists(clientTarget) and not FS.Remove(clientTarget) then
        return false, "Could not replace " .. clientTarget .. " (file in use or no permission)."
    end
    local copied, copyErr = FS.Copy(clientZip, clientTarget)
    if not copied then return false, "Could not write " .. clientTarget .. ": " .. tostring(copyErr) end
    for _, name in ipairs(FS.ListFiles(clientDir) or {}) do
        if name ~= CLIENT_ZIP and name:lower():find("beamvoice", 1, true) then
            log("Note: " .. clientDir .. "/" .. name .. " looks like an old BeamVoice client mod, remove it so players do not get two versions.")
        end
    end

    local done = "BeamVoice " .. tag .. " installed (" .. target .. "). Restart the BeamMP server to load it."
    if not hadPlugin then
        done = done .. " At the first start it creates configs/BeamVoice.toml: put your server key in it."
    end
    return true, done, not hadPlugin
end

local function banner(text, background)
    print("\27[1m\27[38;5;16m\27[48;5;" .. background .. "m  " .. text .. "  \27[0m")
end

local ok, success, message, fresh = pcall(main)
if not ok then
    success, message = false, "Unexpected error: " .. tostring(success)
end
if type(FS) == "table" then removeTree(WORK_DIR) end

if not opts.quiet then
    if success then
        log(message)
        print("")
        banner("DONE! Now type  :exit  and press Enter, then restart your server", 46)
        if fresh then
            banner("After the restart, put your key in configs/BeamVoice.toml and save", 226)
        end
    else
        log("\27[38;5;196m" .. message .. "\27[0m")
        print("")
        banner("Type  :exit  and press Enter to leave the Lua console", 226)
    end
    print("")
end
return success, message
