--[[
    Utilitaires partagés : maths des chunks, JSON canonique, logs.
]]
local config = require 'config.shared'

local U = {}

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
-- Boucle de fond protégée : une erreur est journalisée sans arrêter la boucle
-- (sinon une seule erreur Lua stopperait la tâche jusqu'au redémarrage).
-- interval : millisecondes, ou fonction qui les renvoie (relue à chaque tour).
-------------------------------------------------------------------------------
function U.every(name, interval, fn)
    CreateThread(function()
        while true do
            Wait(type(interval) == 'function' and interval() or interval)
            local ok, err = pcall(fn)
            if not ok then U.warn('%s : %s', name, tostring(err)) end
        end
    end)
end

-------------------------------------------------------------------------------
-- Temps (os.nanotime est une extension CfxLua ; repli sur os.clock).
-- Côté client, la bibliothèque `os` n'existe pas : repli sur GetGameTimer (ms).
-------------------------------------------------------------------------------
local nanotime = os and os.nanotime
local clock = os and os.clock
function U.nowMs()
    if nanotime then return nanotime() / 1e6 end
    if clock then return clock() * 1000 end
    return GetGameTimer()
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

-- Altitudes plausibles d'un véhicule (au-delà : valeur corrompue ou falsifiée)
U.MIN_Z, U.MAX_Z = -500.0, 2700.0

--- Nombre fini (ni NaN ni infini), ou nil.
function U.finite(v)
    v = tonumber(v)
    if not v or v ~= v or v == math.huge or v == -math.huge then return nil end
    return v
end

--- Texte sûr pour un log (console, Discord) : caractères de contrôle retirés,
--- longueur bornée. Les valeurs venant d'un client (clés de props, noms de joueur)
--- ne peuvent ainsi ni casser une ligne ni déborder.
function U.cleanText(value, maxLen)
    local s = tostring(value):gsub('[%c]', ' ')
    maxLen = maxLen or 200
    if #s > maxLen then s = s:sub(1, maxLen) .. '…' end
    return s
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

-- Bits de la colonne flags (partagés serveur / client)
U.FLAGS = {
    LOCKED     = 1,
    FROZEN     = 2,
    INVINCIBLE = 4,
    ENGINE     = 8,
    STAFF      = 16,
    DESTROYED  = 32,
    TEST       = 64,
    DEFORMED   = 128,
}

-- Statuts de verrouillage GTA (SetVehicleDoorsLocked / GetVehicleDoorLockStatus)
U.LOCK_UNLOCKED, U.LOCK_LOCKED = 1, 2

--- Le statut de verrouillage correspond-il à un véhicule fermé ? (0 = aucun, 1 = ouvert)
function U.isLockedStatus(status)
    return status ~= 0 and status ~= U.LOCK_UNLOCKED
end

--- Statut à appliquer pour un état verrouillé / ouvert.
function U.lockStatus(locked)
    return locked and U.LOCK_LOCKED or U.LOCK_UNLOCKED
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
-- Optimisé : tri natif des clés (sans comparateur), échappement seulement si nécessaire.
-------------------------------------------------------------------------------
local find, format, concat, sort, mtype, floor = string.find, string.format, table.concat, table.sort, math.type, math.floor
local HUGE = math.huge

local escapes = {
    ['"'] = '\\"', ['\\'] = '\\\\', ['\b'] = '\\b', ['\f'] = '\\f',
    ['\n'] = '\\n', ['\r'] = '\\r', ['\t'] = '\\t',
}

local function escapeChar(c)
    return escapes[c] or ('\\u%04x'):format(c:byte())
end

local function encodeString(s)
    if not find(s, '[%c"\\]') then return '"' .. s .. '"' end
    return '"' .. s:gsub('[%c"\\]', escapeChar) .. '"'
end

local function encodeNumber(n)
    if mtype(n) == 'integer' then return tostring(n) end
    if n ~= n or n == HUGE or n == -HUGE then return '0' end
    if n == floor(n) and n < 1e15 and n > -1e15 then return format('%d', n) end
    return format('%.6g', n)
end

local encodeValue

local function encodeTable(t, buf, n, depth)
    if depth > 16 then n = n + 1 buf[n] = 'null' return n end

    -- tableau séquentiel 1..len sans trou ni autre clé
    local len = #t
    if len > 0 then
        local count = 0
        for _ in pairs(t) do count = count + 1 end
        if count == len then
            n = n + 1 buf[n] = '['
            for i = 1, len do
                if i > 1 then n = n + 1 buf[n] = ',' end
                n = encodeValue(t[i], buf, n, depth + 1)
            end
            n = n + 1 buf[n] = ']'
            return n
        end
    end

    -- objet : clés converties en chaînes puis triées
    local keys, kn, numKeys = {}, 0, nil
    for k in pairs(t) do
        local kt = type(k)
        if kt == 'string' then
            kn = kn + 1 keys[kn] = k
        elseif kt == 'number' then
            local ks = tostring(k)
            numKeys = numKeys or {}
            numKeys[ks] = k
            kn = kn + 1 keys[kn] = ks
        end
    end
    if kn == 0 then n = n + 1 buf[n] = '{}' return n end
    sort(keys)

    n = n + 1 buf[n] = '{'
    for i = 1, kn do
        local ks = keys[i]
        if i > 1 then n = n + 1 buf[n] = ',' end
        n = n + 1 buf[n] = encodeString(ks)
        n = n + 1 buf[n] = ':'
        local orig = numKeys and numKeys[ks]
        n = encodeValue(t[orig ~= nil and orig or ks], buf, n, depth + 1)
    end
    n = n + 1 buf[n] = '}'
    return n
end

encodeValue = function(v, buf, n, depth)
    local t = type(v)
    if t == 'table' then return encodeTable(v, buf, n, depth) end
    n = n + 1
    if t == 'string' then buf[n] = encodeString(v)
    elseif t == 'number' then buf[n] = encodeNumber(v)
    elseif t == 'boolean' then buf[n] = v and 'true' or 'false'
    else buf[n] = 'null' end
    return n
end

function U.canonicalJson(value)
    local buf = {}
    encodeValue(value, buf, 0, 0)
    return concat(buf)
end

-------------------------------------------------------------------------------
-- Empreinte rapide (détection de changement sans sérialiser) :
-- somme, indépendante de l'ordre, d'un mélange entier (clé, valeur) par entrée.
-- Les nombres sont arrondis au centième (bruit flottant ignoré).
-- Renvoie nil si la structure est trop grosse / trop profonde (→ traitement complet).
-- Une collision ne peut que faire ignorer un changement, jamais injecter de donnée.
-------------------------------------------------------------------------------
local strHashCache, strHashCount = {}, 0

local function rawStrHash(s)
    local h = 2166136261
    for i = 1, #s do
        h = ((h ~ s:byte(i)) * 16777619) & 0xFFFFFFFF
    end
    return h
end

--- Hash mis en cache : réservé aux NOMS de clés (ensemble petit et stable), pour que
--- le cache ne grossisse pas avec les valeurs (plaques…) et ne soit jamais réalloué en jeu.
local function strHash(s)
    local h = strHashCache[s]
    if h then return h end
    h = rawStrHash(s)
    if strHashCount < 1024 then
        strHashCache[s] = h
        strHashCount = strHashCount + 1
    end
    return h
end

local function mix(a, b)
    local h = ((a ~ (b * 0x9E3779B1)) * 0x85EBCA6B) & 0xFFFFFFFF
    return (h ~ (h >> 13)) & 0xFFFFFFFF
end

local fpValue

local function numHash(tag, v)
    if v ~= v or v == HUGE or v == -HUGE then return 0x7FF end
    if v > 1e12 or v < -1e12 then return mix(tag, rawStrHash(tostring(v))) end
    return mix(tag, floor(v * 100 + 0.5) & 0xFFFFFFFF)
end

local function fpTable(t, depth, budget)
    if depth > 4 then return nil end
    local acc = 0x1234567
    for k, v in pairs(t) do
        budget[1] = budget[1] - 1
        if budget[1] < 0 then return nil end
        local kt = type(k)
        local kh
        if kt == 'string' then
            if #k > 64 then return nil end
            kh = strHash(k)
        elseif kt == 'number' then
            kh = numHash(0x51, k)
        else
            return nil
        end
        local vh = fpValue(v, depth, budget)
        if not vh then return nil end
        acc = (acc + mix(kh, vh)) & 0xFFFFFFFF
    end
    return acc
end

fpValue = function(v, depth, budget)
    local t = type(v)
    if t == 'number' then
        return numHash(0x4E, v)
    elseif t == 'string' then
        if #v > 64 then return nil end
        return mix(0x53, rawStrHash(v))
    elseif t == 'boolean' then
        return v and 0x7472 or 0x6661
    elseif t == 'table' then
        local h = fpTable(v, depth + 1, budget)
        return h and mix(0x54, h) or nil
    end
    return nil
end

function U.fingerprint(value, maxEntries)
    return fpValue(value, 0, { maxEntries or 300 })
end

return U
