--[[
    Décodeur/encodeur JSON minimal pour les tests (remplace le `json` de CfxLua).
    luacheck: ignore
]]
local J = {}

local function skip(s, i)
    local _, e = s:find('^[ \n\r\t]*', i)
    return e + 1
end

local decodeValue

local escapes = { ['"'] = '"', ['\\'] = '\\', ['/'] = '/', b = '\b', f = '\f', n = '\n', r = '\r', t = '\t' }

local function utf8char(cp) return utf8.char(cp) end

local function decodeString(s, i)
    local out, j = {}, i + 1
    while true do
        local c = s:sub(j, j)
        if c == '' then error('chaîne non terminée') end
        if c == '"' then return table.concat(out), j + 1 end
        if c == '\\' then
            local n = s:sub(j + 1, j + 1)
            if n == 'u' then
                out[#out + 1] = utf8char(tonumber(s:sub(j + 2, j + 5), 16))
                j = j + 6
            else
                out[#out + 1] = assert(escapes[n], 'échappement invalide')
                j = j + 2
            end
        else
            out[#out + 1] = c
            j = j + 1
        end
    end
end

decodeValue = function(s, i)
    i = skip(s, i)
    local c = s:sub(i, i)
    if c == '{' then
        local t = {}
        i = skip(s, i + 1)
        if s:sub(i, i) == '}' then return t, i + 1 end
        while true do
            local k
            k, i = decodeString(s, skip(s, i))
            i = skip(s, i)
            assert(s:sub(i, i) == ':', 'deux-points attendu')
            local v
            v, i = decodeValue(s, i + 1)
            t[k] = v
            i = skip(s, i)
            local d = s:sub(i, i)
            if d == '}' then return t, i + 1 end
            assert(d == ',', 'virgule attendue')
            i = i + 1
        end
    elseif c == '[' then
        local t = {}
        i = skip(s, i + 1)
        if s:sub(i, i) == ']' then return t, i + 1 end
        while true do
            local v
            v, i = decodeValue(s, i)
            t[#t + 1] = v
            i = skip(s, i)
            local d = s:sub(i, i)
            if d == ']' then return t, i + 1 end
            assert(d == ',', 'virgule attendue')
            i = i + 1
        end
    elseif c == '"' then
        return decodeString(s, i)
    elseif s:sub(i, i + 3) == 'true' then return true, i + 4
    elseif s:sub(i, i + 4) == 'false' then return false, i + 5
    elseif s:sub(i, i + 3) == 'null' then return nil, i + 4
    else
        local num = s:match('^-?%d+%.?%d*[eE]?[-+]?%d*', i)
        assert(num and #num > 0, 'valeur invalide à ' .. i)
        return math.tointeger(tonumber(num)) or tonumber(num), i + #num
    end
end

function J.decode(s)
    local v, i = decodeValue(s, 1)
    i = skip(s, i)
    assert(i > #s, 'contenu après la valeur JSON')
    return v
end

function J.encode(v)
    -- suffisant pour les tests : délègue au JSON canonique du script
    return require('shared.utils').canonicalJson(v)
end

return J
