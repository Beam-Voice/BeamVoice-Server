local M = {}

local function validate(object, schema, path)
    if type(object) ~= "table" then
        if path == "" then
            return false, string.format("Expected a table, got %s", type(object))
        end
        return false, string.format("'%s': expected table, got %s", path, type(object))
    end

    for key, expected in pairs(schema) do
        local keyPath = path == "" and key or (path .. "." .. key)
        local value = object[key]

        if type(expected) == "table" then
            if value == nil then
                return false, string.format("'%s': missing (expected table)", keyPath)
            end
            local valid, errorMessage = validate(value, expected, keyPath)
            if not valid then return false, errorMessage end
        elseif type(expected) == "string" then
            local optional = expected:sub(1, 1) == "?"
            if optional then expected = expected:sub(2) end

            if value == nil then
                if not optional then
                    return false, string.format("'%s': missing (expected %s)", keyPath, expected)
                end
            elseif type(value) ~= expected then
                return false, string.format("'%s': expected %s, got %s", keyPath, expected, type(value))
            end
        else
            return false, string.format("'%s': invalid schema (expected string or table, got %s)", keyPath, type(expected))
        end
    end

    return true, nil
end

function M.validateObject(object, schema)
    return validate(object, schema, "")
end

return M
