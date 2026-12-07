local TOML = require("libs.toml")

-- Helpers
local function readFileRaw(path)
    local file = io.open(path, "r")
    if not file then return nil end
    local content = file:read("*all")
    file:close()
    return content
end

local function readToml(path)
    local content = readFileRaw(path)
    if not content then return nil end
    local ok, parsed = pcall(TOML.parse, content)
    if not ok then return nil, tostring(parsed) end
    return parsed
end

local function deepMerge(base, override)
    for k, v in pairs(override) do
        if type(v) == "table" and type(base[k]) == "table" then
            deepMerge(base[k], v)
        else
            base[k] = v
        end
    end
    return base
end

local function readLines(path)
    local file = io.open(path, "r")
    if not file then return nil end
    local lines = {}
    for line in file:lines() do
        lines[#lines + 1] = line
    end
    file:close()
    return lines
end

local function scanTomlLines(lines)
    local root = { keys = {}, lastKeyLine = 0 }
    local sections = {}
    local currentSection = nil
    for index, line in ipairs(lines) do
        local sectionName = line:match("^%s*%[([^%]]+)%]")
        local keyName = line:match("^%s*([%w_%-]+)%s*=")
        if sectionName then
            currentSection = { headerLine = index, keys = {}, lastLine = index }
            sections[sectionName] = currentSection
        elseif keyName then
            if currentSection then
                currentSection.keys[keyName] = true
                currentSection.lastLine = index
            else
                root.keys[keyName] = true
                root.lastKeyLine = index
            end
        end
    end
    return root, sections
end

local function syncNewOptions(defaultPath, userPath)
    local defaultLines = readLines(defaultPath)
    local userLines = readLines(userPath)
    if not defaultLines or not userLines then return end

    local userRoot, userSections = scanTomlLines(userLines)

    local rootAdditions = {}
    local sectionAdditions = {}
    local newSections = {}
    local currentName = nil
    local currentNewSection = nil
    for _, line in ipairs(defaultLines) do
        local sectionName = line:match("^%s*%[([^%]]+)%]")
        local keyName = line:match("^%s*([%w_%-]+)%s*=")
        if sectionName then
            currentName = sectionName
            if userSections[sectionName] then
                currentNewSection = nil
            else
                currentNewSection = { line }
                newSections[#newSections + 1] = currentNewSection
            end
        elseif keyName then
            if currentName == nil then
                if not userRoot.keys[keyName] then
                    rootAdditions[#rootAdditions + 1] = line
                end
            elseif currentNewSection then
                currentNewSection[#currentNewSection + 1] = line
            elseif not userSections[currentName].keys[keyName] then
                local additions = sectionAdditions[currentName]
                if not additions then
                    additions = {}
                    sectionAdditions[currentName] = additions
                end
                additions[#additions + 1] = line
            end
        end
    end

    local addedCount = #rootAdditions
    for _, additions in pairs(sectionAdditions) do
        addedCount = addedCount + #additions
    end
    for _, sectionLines in ipairs(newSections) do
        addedCount = addedCount + #sectionLines - 1
    end
    if addedCount == 0 then return end

    -- Insertions run bottom-up so the earlier line numbers stay valid.
    local insertions = {}
    if #rootAdditions > 0 then
        insertions[#insertions + 1] = { afterLine = userRoot.lastKeyLine, lines = rootAdditions }
    end
    for sectionName, additions in pairs(sectionAdditions) do
        insertions[#insertions + 1] = { afterLine = userSections[sectionName].lastLine, lines = additions }
    end
    table.sort(insertions, function(a, b) return a.afterLine > b.afterLine end)
    for _, insertion in ipairs(insertions) do
        for offset, line in ipairs(insertion.lines) do
            table.insert(userLines, insertion.afterLine + offset, line)
        end
    end
    for _, sectionLines in ipairs(newSections) do
        userLines[#userLines + 1] = ""
        for _, line in ipairs(sectionLines) do
            userLines[#userLines + 1] = line
        end
    end

    local file = io.open(userPath, "w")
    if not file then
        logger.warning("Could not write new options to configs/BeamVoice.toml, check file permissions.")
        return
    end
    file:write(table.concat(userLines, "\n"))
    file:write("\n")
    file:close()
    logger.info("Added " .. addedCount .. " new option(s) from this update to configs/BeamVoice.toml")
end

-- Functions
local function loadConfig()
    FS.CreateDirectory("configs")
    logger.info("Loading configuration...")

    if not FS.Exists("configs/BeamVoice.toml") then
        logger.info("Creating Default Configuration")
        FS.Copy(pluginPath .. "/defaultConfig.toml", "configs/BeamVoice.toml")
    end

    syncNewOptions(pluginPath .. "/defaultConfig.toml", "configs/BeamVoice.toml")

    local defaults = readToml(pluginPath .. "/defaultConfig.toml")
    if not defaults then
        logger.error("Failed to read default configuration")
        return nil
    end

    local userConfig, parseErr = readToml("configs/BeamVoice.toml")
    if not userConfig then
        logger.error("Failed to parse configs/BeamVoice.toml, please check the file for syntax errors." .. (parseErr and (" (" .. parseErr .. ")") or ""))
        return defaults
    end

    logger.info("Configuration Loaded Successfully")
    return deepMerge(defaults, userConfig)
end

-- Hot Reload
local WATCH_INTERVAL_MS = 5000

local config = loadConfig()
local watchedContent = readFileRaw("configs/BeamVoice.toml")

local changeHandlers = {}

-- watched is a full path ("distance.min") or a section prefix ("distance")
local function pathMatches(changedPath, watched)
    return changedPath == watched or changedPath:sub(1, #watched + 1) == watched .. "."
end

-- a handler registered again under the same key replaces the old one
local function onChange(watchedPaths, handler, key)
    if type(watchedPaths) == "string" then watchedPaths = { watchedPaths } end
    local registration = { paths = watchedPaths, handler = handler, key = key }
    for i, existing in ipairs(changeHandlers) do
        if key ~= nil and existing.key == key then
            changeHandlers[i] = registration
            return
        end
    end
    changeHandlers[#changeHandlers + 1] = registration
end

local function dispatchChanges(changed)
    for _, registration in ipairs(changeHandlers) do
        local matched = {}
        for _, changedPath in ipairs(changed) do
            for _, watched in ipairs(registration.paths) do
                if pathMatches(changedPath, watched) then
                    matched[#matched + 1] = changedPath
                    break
                end
            end
        end
        if #matched > 0 then
            local ok, err = pcall(registration.handler, matched)
            if not ok then
                logger.error("A config change handler failed: " .. tostring(err))
            end
        end
    end
end

local function collectChangedPaths(old, new, prefix, out)
    local keys = {}
    for k in pairs(old) do keys[k] = true end
    for k in pairs(new) do keys[k] = true end
    for k in pairs(keys) do
        local path = prefix and (prefix .. "." .. tostring(k)) or tostring(k)
        local oldValue, newValue = old[k], new[k]
        if type(oldValue) == "table" and type(newValue) == "table" then
            collectChangedPaths(oldValue, newValue, path, out)
        elseif oldValue ~= newValue then
            out[#out + 1] = path
        end
    end
end

local function reloadConfig()
    syncNewOptions(pluginPath .. "/defaultConfig.toml", "configs/BeamVoice.toml")

    local defaults = readToml(pluginPath .. "/defaultConfig.toml")
    if not defaults then
        logger.error("Config file changed but the default configuration could not be read. Keeping the current settings.")
        return
    end
    local userConfig, parseErr = readToml("configs/BeamVoice.toml")
    if not userConfig then
        logger.error("Config file changed but could not be parsed, keeping the current settings. Fix the syntax and save again." .. (parseErr and (" (" .. parseErr .. ")") or ""))
        return
    end
    local fresh = deepMerge(defaults, userConfig)

    local changed = {}
    collectChangedPaths(config, fresh, nil, changed)
    table.sort(changed)

    for k in pairs(config) do config[k] = nil end
    for k, v in pairs(fresh) do config[k] = v end

    if #changed == 0 then
        logger.debug("Config file touched but no setting changed.")
        return
    end

    logger.setEnableDebugging(MP.Get(MP.Settings.Debug) or config.debug or false)
    logger.info("Configuration reloaded (" .. #changed .. " setting(s) changed).")

    dispatchChanges(changed)
end

function BeamVoiceConfigWatchHandler()
    local content = readFileRaw("configs/BeamVoice.toml")
    if content == nil or content == watchedContent then return end
    reloadConfig()
    watchedContent = readFileRaw("configs/BeamVoice.toml") or content
end

if config then
    -- metatable keeps onChange invisible to the pairs() walks in reload/diff
    setmetatable(config, { __index = { onChange = onChange } })
    MP.RegisterEvent("BeamVoiceInternal:configWatch", "BeamVoiceConfigWatchHandler")
    MP.CreateEventTimer("BeamVoiceInternal:configWatch", WATCH_INTERVAL_MS)
end

-- Exports
return config