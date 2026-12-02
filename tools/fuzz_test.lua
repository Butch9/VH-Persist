--[[
    Tests aléatoires (fuzz) : lua5.4 tools/fuzz_test.lua [graine]
    - JSON canonique : aller-retour encode → decode → encode stable, ordre des clés indifférent
    - Security.sanitizeProps / sanitizeDeform : aucune entrée (même hostile) ne provoque d'erreur,
      et toute sortie acceptée respecte les bornes
    luacheck: ignore
]]
local R = require 'tools.sim.runtime'
json = require 'tools.sim.json'
local config = require 'config.server'
config.Debug = false
config.Logs.console = false

local seed = tonumber(arg and arg[1]) or 20261201
math.randomseed(seed)

local U = require 'shared.utils'
local Security = require 'server.security'

local passed, failed = 0, 0
local function check(name, cond, extra)
    if cond then passed = passed + 1
    else failed = failed + 1 print('ÉCHEC : ' .. name .. (extra and (' — ' .. tostring(extra)) or '')) end
end

local function rstring(maxLen)
    local chars = { 'a', 'Z', '0', ' ', '"', '\\', '\n', '\t', "'", 'é', '€', '{', '}', ':', ',', '|', ';', '-', '.', 'e', '\0' }
    local t = {}
    for i = 1, math.random(0, maxLen) do t[i] = chars[math.random(#chars)] end
    return table.concat(t)
end

local function rnumber()
    local k = math.random(6)
    if k == 1 then return math.random(-1000, 1000) end
    if k == 2 then return (math.random() - 0.5) * 1e4 end
    if k == 3 then return 0.0 / 0.0 end
    if k == 4 then return math.huge * (math.random(2) == 1 and 1 or -1) end
    if k == 5 then return math.random(-2 ^ 40, 2 ^ 40) end
    return U.round((math.random() - 0.5) * 200, 2)
end

local function rvalue(depth)
    local k = math.random(depth > 3 and 4 or 6)
    if k == 1 then return rnumber() end
    if k == 2 then return rstring(12) end
    if k == 3 then return math.random(2) == 1 end
    if k == 4 then return math.random(-1, 300) end
    if k == 5 then
        local t = {}
        for i = 1, math.random(0, 5) do t[i] = rvalue(depth + 1) end
        return t
    end
    local t = {}
    for _ = 1, math.random(0, 5) do
        local key = math.random(3) == 1 and math.random(0, 8) or rstring(6)
        t[key] = rvalue(depth + 1)
    end
    return t
end

-------------------------------------------------------------------------------
-- 1. JSON canonique
-------------------------------------------------------------------------------
local jsonFails = 0
for _ = 1, 2000 do
    local v = { root = rvalue(0) }
    local s1 = U.canonicalJson(v)
    local ok, decoded = pcall(json.decode, s1)
    if not ok then
        jsonFails = jsonFails + 1
        if jsonFails < 3 then print('JSON invalide : ' .. s1 .. ' → ' .. tostring(decoded)) end
    else
        local s2 = U.canonicalJson(decoded)
        if s2 ~= s1 and not s1:find('null', 1, true) then
            -- un tableau avec trous ou une clé entière devient objet à clés chaînes : la 2e forme doit être stable
            local s3 = U.canonicalJson(json.decode(s2))
            if s3 ~= s2 then
                jsonFails = jsonFails + 1
                if jsonFails < 3 then print('non stable : ' .. s1 .. ' / ' .. s2) end
            end
        end
    end
end
check('JSON canonique : 2000 aller-retours valides et stables', jsonFails == 0, jsonFails)

-- ordre d'insertion indifférent
local orderFails = 0
for _ = 1, 500 do
    local keys = {}
    for i = 1, math.random(1, 12) do keys[i] = rstring(5) .. i end
    local a, b = {}, {}
    for i = 1, #keys do a[keys[i]] = i end
    for i = #keys, 1, -1 do b[keys[i]] = i end
    if U.canonicalJson(a) ~= U.canonicalJson(b) then orderFails = orderFails + 1 end
end
check('JSON canonique : indépendant de l\'ordre des clés', orderFails == 0, orderFails)

-------------------------------------------------------------------------------
-- 2. sanitizeProps : robustesse et bornes
-------------------------------------------------------------------------------
local propKeys = { 'plate', 'model', 'bodyHealth', 'engineHealth', 'tankHealth', 'fuelLevel', 'oilLevel', 'dirtLevel',
    'color1', 'color2', 'neonEnabled', 'neonColor', 'extras', 'tyres', 'windows', 'doors', 'modEngine', 'modTurbo',
    'modLivery', 'wheels', 'windowTint', 'xenonColor', 'livery', 'driftTyres', 'unknownKey', 'nested' }
local crashes, accepted, outOfBounds = 0, 0, 0
for _ = 1, 5000 do
    local props = {}
    for _ = 1, math.random(0, 12) do
        props[propKeys[math.random(#propKeys)]] = rvalue(1)
    end
    if math.random(10) == 1 then props = rvalue(0) end
    local ok, res = pcall(Security.sanitizeProps, props)
    if not ok then
        crashes = crashes + 1
        if crashes < 3 then print('crash sanitizeProps : ' .. tostring(res)) end
    elseif res then
        accepted = accepted + 1
        for k, v in pairs(res) do
            if k:match('Health$') and (type(v) ~= 'number' or v < -4000 or v > 1000) then outOfBounds = outOfBounds + 1 end
            if k:match('^mod%u') and not (type(v) == 'boolean' or (math.type(v) == 'integer' and v >= -1 and v <= 255)) then outOfBounds = outOfBounds + 1 end
            if k ~= 'plate' and k ~= 'model' and type(v) == 'table' and #U.canonicalJson(v) > 400 then outOfBounds = outOfBounds + 1 end
            if type(v) == 'number' and v ~= v then outOfBounds = outOfBounds + 1 end
        end
        if #U.canonicalJson(res) > 16384 then outOfBounds = outOfBounds + 1 end
    end
end
check('sanitizeProps : 5000 entrées aléatoires sans erreur', crashes == 0, crashes)
check('sanitizeProps : sorties acceptées toujours bornées', outOfBounds == 0, outOfBounds)
check('sanitizeProps : une partie des entrées acceptée (test non trivial)', accepted > 50, accepted)

-- entrées hostiles ciblées
local hostile = {
    { plate = 'A', model = 1, bodyHealth = 0 / 0 },
    { plate = 'A', model = 1, color1 = { 1, 2, 3, 4 } },
    { plate = 'A', model = 1, extras = { [999] = true } },
    { plate = 'A', model = 1, tyres = { [0] = 3 } },
    { plate = 'A', model = 1, windows = { 0, 1, 2, 3, 4, 5, 6, 7, 0 } },
    { plate = 'A', model = 1, [1] = 'clé numérique' },
    { plate = 'A', model = 1, [('k'):rep(100)] = 1 },
    { plate = 'A', model = 1, modEngine = 1.5 },
    { plate = 'A', model = 1, fuelLevel = -1 },
}
local rejected = 0
for _, h in ipairs(hostile) do if Security.sanitizeProps(h) == nil then rejected = rejected + 1 end end
check('sanitizeProps : entrées hostiles ciblées rejetées', rejected == #hostile, rejected)
local big = { plate = 'A', model = 1 }
for i = 1, 250 do big['k' .. i] = 1 end
check('sanitizeProps : trop de clés rejeté', Security.sanitizeProps(big) == nil)

-------------------------------------------------------------------------------
-- 3. sanitizeDeform : robustesse
-------------------------------------------------------------------------------
local dCrashes, dBad = 0, 0
for _ = 1, 5000 do
    local s
    local k = math.random(4)
    if k == 1 then s = rstring(60)
    elseif k == 2 then
        local parts = {}
        for i = 1, math.random(0, 10) do
            parts[i] = ('%s:%s:%s:%s'):format(math.random(-5, 120), rnumber(), rnumber(), rnumber())
        end
        s = ('%d,%d,%d|%s'):format(math.random(0, 14), math.random(0, 14), math.random(0, 14), table.concat(parts, ';'))
    elseif k == 3 then s = rvalue(0)
    else s = '5,7,3|' .. rstring(40) end
    local ok, res = pcall(Security.sanitizeDeform, s)
    if not ok then
        dCrashes = dCrashes + 1
        if dCrashes < 3 then print('crash sanitizeDeform : ' .. tostring(res)) end
    elseif type(res) == 'string' then
        -- toute sortie acceptée doit être re-validée à l'identique (forme normale)
        if Security.sanitizeDeform(res) ~= res or #res > config.Deformation.maxChars then dBad = dBad + 1 end
    end
end
check('sanitizeDeform : 5000 entrées aléatoires sans erreur', dCrashes == 0, dCrashes)
check('sanitizeDeform : sorties acceptées en forme normale', dBad == 0, dBad)

-------------------------------------------------------------------------------
-- 4. Correction de position (event « applied ») : NaN, infinis, valeurs énormes
-------------------------------------------------------------------------------
local cCrashes, cBad, cAccepted = 0, 0, 0
local base = { x = 100.0, y = -200.0, z = 30.0 }
for _ = 1, 5000 do
    local c
    if math.random(3) == 1 then c = rvalue(0)
    else
        local function coord(ref)
            local k = math.random(4)
            if k == 1 then return rnumber() end
            if k == 2 then return ref + (math.random() - 0.5) * 60 end
            if k == 3 then return tostring(ref + math.random(-5, 5)) end
            return ref
        end
        c = { x = coord(base.x), y = coord(base.y), z = coord(base.z), h = coord(180.0) }
    end
    local ok, fix = pcall(Security.validCorrection, c, base)
    if not ok then
        cCrashes = cCrashes + 1
    elseif fix then
        cAccepted = cAccepted + 1
        for _, v in ipairs({ fix.x, fix.y, fix.z, fix.h }) do
            if type(v) ~= 'number' or v ~= v or v == math.huge or v == -math.huge then cBad = cBad + 1 end
        end
        if U.dist2(fix.x, fix.y, base.x, base.y) > 2500 or fix.z < U.MIN_Z or fix.z > U.MAX_Z
            or fix.h < 0 or fix.h >= 360 then cBad = cBad + 1 end
    end
end
check('validCorrection : 5000 entrées sans erreur', cCrashes == 0, cCrashes)
check('validCorrection : sorties toujours finies et bornées', cBad == 0, cBad)
check('validCorrection : une partie acceptée (test non trivial)', cAccepted > 50, cAccepted)

-------------------------------------------------------------------------------
-- 5. Texte de log : jamais de caractère de contrôle, longueur bornée
-------------------------------------------------------------------------------
local tBad = 0
for _ = 1, 3000 do
    local v = math.random(2) == 1 and rstring(400) or rvalue(0)
    local ok, t = pcall(U.cleanText, v, 120)
    if not ok or t:find('%c') or #t > 120 + #'…' then tBad = tBad + 1 end
end
check('cleanText : aucun contrôle, longueur bornée', tBad == 0, tBad)

print(('graine %d — %d tests fuzz OK, %d échec(s)'):format(seed, passed, failed))
os.exit(failed == 0 and 0 or 1)
