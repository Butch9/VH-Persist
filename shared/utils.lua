--[[
    Utilitaires partagés : maths des chunks, JSON canonique, logs.
]]
local config = require 'config'

local U = {}

U.isServer = IsDuplicityVersion()

-------------------------------------------------------------------------------
-- Logs
-------------------------------------------------------------------------------
local PREFIX = '^5[qbx_persistence]^7 '

function U.debug(fmt, ...)
    if not config.Debug then return end
    print(PREFIX .. '^3debug^7 ' .. fmt:format(...))
end

function U.info(fmt, ...)
    print(PREFIX .. fmt:format(...))
end

function U.warn(fmt, ...)
    print(PREFIX .. '^1' .. fmt:format(...) .. '^7')
end

-------------------------------------------------------------------------------
-- Temps (os.nanotime est une extension CfxLua ; repli sur os.clock)
-------------------------------------------------------------------------------
local nanotime = os.nanotime
function U.nowMs()
    if nanotime then return nanotime() / 1e6 end
    return os.clock() * 1000
end

-------------------------------------------------------------------------------
-- Chunks : clé entière = hash spatial « chunkX:chunkY » sans allocation de chaîne
-------------------------------------------------------------------------------
local chunkSize = config.Chunks.size

function U.chunkOf(x, y)
    return math.floor(x / chunkSize), math.floor(y / chunkSize)
end

function U.chunkKey(cx, cy)
    return (cx + 32768) * 65536 + (cy + 32768)
end

function U.keyToChunk(key)
    return key // 65536 - 32768, key % 65536 - 32768
end

--- Nombre d'anneaux de chunks voisins à examiner pour un rayon donné.
function U.ringFor(radius)
    return math.max(1, math.ceil(radius / chunkSize))
end

function U.dist2(ax, ay, bx, by)
    local dx, dy = ax - bx, ay - by
    return dx * dx + dy * dy
end

-------------------------------------------------------------------------------
-- Divers
-------------------------------------------------------------------------------
function U.round(v, decimals)
    local m = 10 ^ (decimals or 0)
    return math.floor(v * m + 0.5) / m
end

function U.normalizePlate(plate)
    if type(plate) ~= 'string' then return nil end
    plate = plate:upper():gsub('^%s+', ''):gsub('%s+$', '')
    return plate
end

--- Normalise un hash en entier signé 32 bits (selon le contexte, les natifs
--- peuvent renvoyer la forme signée ou non signée).
function U.toSigned32(h)
    if type(h) ~= 'number' then return nil end
    h = math.tointeger(h)
    if not h then return nil end
    h = h & 0xFFFFFFFF
    if h >= 0x80000000 then h = h - 0x100000000 end
    return h
end

function U.hasFlag(flags, bit)
    return (flags & bit) ~= 0
end

function U.setFlag(flags, bit, enabled)
    if enabled then return flags | bit end
    return flags & ~bit
end

-------------------------------------------------------------------------------
-- JSON canonique : clés triées, nombres formatés de façon stable.
-- Deux tables identiques donnent toujours la même chaîne → hash fiable pour
-- la sauvegarde delta (json.encode ne garantit pas l'ordre des clés).
-------------------------------------------------------------------------------
local escapes = {
    ['"'] = '\\"', ['\\'] = '\\\\', ['\b'] = '\\b', ['\f'] = '\\f',
    ['\n'] = '\\n', ['\r'] = '\\r', ['\t'] = '\\t',
}

local function escapeChar(c)
    return escapes[c] or ('\\u%04x'):format(c:byte())
end

local function encodeString(s)
    return '"' .. s:gsub('[%c"\\]', escapeChar) .. '"'
end

local function encodeNumber(n)
    if n ~= n or n == math.huge or n == -math.huge then return '0' end
    if math.type(n) == 'integer' then return tostring(n) end
    if n == math.floor(n) and math.abs(n) < 1e15 then return ('%d'):format(n) end
    return ('%.6g'):format(n)
end

local function isSequence(t)
    local count = 0
    for k in pairs(t) do
        if math.type(k) ~= 'integer' or k < 1 then return false end
        count = count + 1
    end
    for i = 1, count do
        if t[i] == nil then return false end
    end
    return true
end

local function sortByKey(a, b) return a[1] < b[1] end

local encodeValue

local function encodeTable(t, buf, depth)
    if depth > 16 then buf[#buf + 1] = 'null' return end
    if next(t) == nil then buf[#buf + 1] = '{}' return end

    if isSequence(t) then
        buf[#buf + 1] = '['
        for i = 1, #t do
            if i > 1 then buf[#buf + 1] = ',' end
            encodeValue(t[i], buf, depth + 1)
        end
        buf[#buf + 1] = ']'
        return
    end

    local list = {}
    for k, v in pairs(t) do
        local kt = type(k)
        if kt == 'string' or kt == 'number' then
            list[#list + 1] = { tostring(k), v }
        end
    end
    table.sort(list, sortByKey)

    buf[#buf + 1] = '{'
    for i = 1, #list do
        if i > 1 then buf[#buf + 1] = ',' end
        buf[#buf + 1] = encodeString(list[i][1])
        buf[#buf + 1] = ':'
        encodeValue(list[i][2], buf, depth + 1)
    end
    buf[#buf + 1] = '}'
end

encodeValue = function(v, buf, depth)
    local t = type(v)
    if t == 'table' then
        encodeTable(v, buf, depth)
    elseif t == 'string' then
        buf[#buf + 1] = encodeString(v)
    elseif t == 'number' then
        buf[#buf + 1] = encodeNumber(v)
    elseif t == 'boolean' then
        buf[#buf + 1] = v and 'true' or 'false'
    else
        buf[#buf + 1] = 'null'
    end
end

function U.canonicalJson(value)
    local buf = {}
    encodeValue(value, buf, 0)
    return table.concat(buf)
end

return U
