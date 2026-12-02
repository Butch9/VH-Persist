--[[
    Sécurité : résolution et validation de tout ce qui vient d'un client.
    Le serveur est autoritaire : un client ne peut que rapporter l'état d'un
    véhicule qu'il possède (réseau) ou conduit, à distance cohérente.
]]
local config = require 'config.server'
local Store = require 'server.store'
local Bridge = require 'bridge.server'

local U = require 'shared.utils'

local Security = { stats = { rateLimited = 0, rejected = 0, alerts = 0 } }

local function log(src, event, message)
    Bridge.logs.log(src, event, message)
end
Security.log = log

-------------------------------------------------------------------------------
-- Avertissements (strikes) : comptés par joueur sur 5 minutes
-------------------------------------------------------------------------------
local strikes = {} -- src -> { count, since, alerted }
local STRIKE_WINDOW = 300000

--- Enregistre un comportement suspect. `logIt` = false pour ne pas journaliser chaque occurrence.
--- Journalisation bornée : au plus strikesBeforeAlert lignes par joueur et par fenêtre de 5 min,
--- puis une seule alerte (un client qui spamme ne peut pas inonder la console ni le webhook).
function Security.strike(src, reason, details, logIt)
    if not src or src <= 0 then return end
    Security.stats.rejected = Security.stats.rejected + 1
    local now = GetGameTimer()
    local s = strikes[src]
    if not s or now - s.since > STRIKE_WINDOW then
        s = { count = 0, since = now }
        strikes[src] = s
    end
    s.count = s.count + 1
    if logIt ~= false and s.count <= config.Security.strikesBeforeAlert then
        log(src, 'security', ('%s%s'):format(reason, details and (' : ' .. details) or ''))
    end
    if s.count >= config.Security.strikesBeforeAlert and not s.alerted then
        s.alerted = true
        Security.stats.alerts = Security.stats.alerts + 1
        log(src, 'security:alert', ('%d avertissements en 5 min (dernier : %s)'):format(s.count, reason))
    end
end

-------------------------------------------------------------------------------
-- Rate limiting : seau à jetons par joueur et par clé
-------------------------------------------------------------------------------
local buckets = {} -- src -> key -> { tokens, last }

function Security.allow(src, key)
    local rule = config.Security.rateLimits[key]
    if not rule then return true end
    local now = GetGameTimer()
    local pb = buckets[src]
    if not pb then pb = {} buckets[src] = pb end
    local b = pb[key]
    if not b then
        b = { tokens = rule.burst, last = now }
        pb[key] = b
    else
        b.tokens = math.min(rule.burst, b.tokens + (now - b.last) / 1000 * rule.rate)
        b.last = now
    end
    if b.tokens < 1 then
        Security.stats.rateLimited = Security.stats.rateLimited + 1
        -- on ne journalise pas chaque dépassement (inonderait les logs) : seulement les alertes
        Security.strike(src, 'rate-limit:' .. key, nil, false)
        U.debug('rate limit %s pour %s', key, src)
        return false
    end
    b.tokens = b.tokens - 1
    return true
end

AddEventHandler('playerDropped', function()
    local src = tonumber(source)
    buckets[src] = nil
    strikes[src] = nil
end)

--- Résout un netId envoyé par un client en (entity, rec) persistant valide.
function Security.resolve(netId)
    if math.type(netId) ~= 'integer' or netId <= 0 or netId > 0xFFFF then return nil end
    local entity = NetworkGetEntityFromNetworkId(netId)
    if not entity or entity == 0 or not DoesEntityExist(entity) then return nil end
    local rec = Store.getByEntity(entity)
    if not rec then return entity, nil end
    -- la statebag doit correspondre à l'index serveur
    if Entity(entity).state.persistentId ~= rec.id then return entity, nil end
    return entity, rec
end

--- Joueur qui a créé l'entité (véhicule apparu côté client), ou nil si elle a été créée
--- par le serveur (garages, ce script…). Un véhicule joueur légitime est toujours créé
--- par le serveur sous Qbox : une copie créée par un client est un clone.
--- À VÉRIFIER : NetworkGetFirstEntityOwner renvoie -1 pour une entité créée par le serveur.
local hasFirstOwner = type(NetworkGetFirstEntityOwner) == 'function'
function Security.createdByClient(entity)
    if not hasFirstOwner then return nil end
    local ok, first = pcall(NetworkGetFirstEntityOwner, entity)
    if ok and math.type(first) == 'integer' and first > 0 then return first end
    return nil
end

-- Portée max d'une réponse à une demande du serveur : le propriétaire réseau d'un véhicule
-- qui despawn est par définition loin (> despawnRadius), mais dans la portée OneSync (~424 m).
local REQUEST_MAX_DISTANCE = 450.0

--- Le joueur est-il propriétaire réseau ou conducteur de l'entité, et assez proche ?
--- serverRequested = réponse à une demande du serveur : propriétaire réseau obligatoire, portée élargie.
function Security.canReport(src, entity, serverRequested)
    local ped = GetPlayerPed(src)
    if not ped or ped == 0 then return false, 'no_ped' end
    local isOwner = NetworkGetEntityOwner(entity) == src
    local isDriver = GetPedInVehicleSeat(entity, -1) == ped
    if serverRequested then
        if not isOwner then return false, 'not_owner' end
    elseif not isOwner and not isDriver then
        return false, 'not_owner'
    end
    local maxDist = serverRequested and REQUEST_MAX_DISTANCE or config.Security.maxReportDistance
    local dist = #(GetEntityCoords(ped) - GetEntityCoords(entity))
    if dist > maxDist then return false, 'too_far' end
    return true
end

--- Correction de position envoyée par le client qui a appliqué les props (véhicule
--- recalé sur le sol). Acceptée seulement si : nombres finis, à moins de 50 m de la
--- position connue, altitude plausible et à moins de 50 m de la connue. Renvoie { x, y, z, h } ou nil.
--- (Une valeur NaN / inf / énorme ferait échouer la sauvegarde de tout un lot.)
function Security.validCorrection(c, rec)
    if type(c) ~= 'table' then return nil end
    local x, y, z, h = U.finite(c.x), U.finite(c.y), U.finite(c.z), U.finite(c.h)
    if not (x and y and z and h) then return nil end
    if U.dist2(x, y, rec.x, rec.y) > 50.0 * 50.0 then return nil end
    if z < U.MIN_Z or z > U.MAX_Z or math.abs(z - rec.z) > 50.0 then return nil end
    return { x = x, y = y, z = z, h = h % 360.0 }
end

-------------------------------------------------------------------------------
-- Assainissement des props (lib.getVehicleProperties)
-- Liste blanche typée et bornée. Une clé connue invalide = rejet du snapshot.
-------------------------------------------------------------------------------
local function isInt(v, lo, hi)
    return math.type(v) == 'integer' and v >= lo and v <= hi
end

local function num(v, lo, hi, decimals)
    if type(v) ~= 'number' or v ~= v then return nil end
    if v < lo or v > hi then return nil end
    return decimals and U.round(v, decimals) or v
end

local function rgb(v)
    if type(v) ~= 'table' or #v ~= 3 then return nil end
    for i = 1, 3 do if not isInt(v[i], 0, 255) then return nil end end
    return { v[1], v[2], v[3] }
end

-- Validateurs : renvoient la valeur nettoyée, ou nil si invalide
local V = {}
V.int = function(lo, hi) return function(v) if isInt(v, lo, hi) then return v end end end
V.num = function(lo, hi, d) return function(v) return num(v, lo, hi, d) end end
V.bool = function(v) if type(v) == 'boolean' then return v end end
V.health = function(v) -- -4000..1000 (léger dépassement flottant toléré puis borné)
    local x = num(v, -4000, 1001, 0)
    if x and x > 1000 then x = 1000 end
    return x
end
V.color = function(v) -- index de palette ou {r,g,b}
    if isInt(v, 0, 255) then return v end
    return rgb(v)
end
V.rgb = rgb
V.neonEnabled = function(v)
    if type(v) ~= 'table' or #v > 4 then return nil end
    local out = {}
    for i = 1, #v do
        if type(v[i]) ~= 'boolean' then return nil end
        out[i] = v[i]
    end
    return out
end
V.intList = function(lo, hi, maxLen) -- liste d'index (vitres/portes cassées)
    return function(v)
        if type(v) ~= 'table' then return nil end
        local out, n = {}, 0
        for k, x in pairs(v) do
            if math.type(k) ~= 'integer' or not isInt(x, lo, hi) then return nil end
            n = n + 1
            if n > maxLen then return nil end
            out[#out + 1] = x
        end
        table.sort(out)
        return out
    end
end
V.extras = function(v) -- { [id] = 0|1 ou bool selon la version d'ox_lib }, id 0..20
    if type(v) ~= 'table' then return nil end
    local out, n = {}, 0
    for k, x in pairs(v) do
        local id = math.tointeger(tonumber(k))
        if not id or id < 0 or id > 20 or not (type(x) == 'boolean' or isInt(x, 0, 1)) then return nil end
        n = n + 1
        if n > 21 then return nil end
        out[tostring(id)] = x
    end
    return out
end
V.tyres = function(v) -- { [index] = 1|2 } (crevé / détruit), index 0..7
    if type(v) ~= 'table' then return nil end
    local out, n = {}, 0
    for k, x in pairs(v) do
        local id = math.tointeger(tonumber(k))
        if not id or id < 0 or id > 7 or not isInt(x, 1, 2) then return nil end
        n = n + 1
        if n > 8 then return nil end
        out[tostring(id)] = x
    end
    return out
end

local schema = {
    plateIndex       = V.int(0, 20),
    bodyHealth       = V.health,
    engineHealth     = V.health,
    tankHealth       = V.health,
    fuelLevel        = V.num(0, 100, 1),
    oilLevel         = V.num(0, 100, 1),
    dirtLevel        = V.num(0, 15, 1),
    paintType1       = V.int(-1, 20),
    paintType2       = V.int(-1, 20),
    color1           = V.color,
    color2           = V.color,
    pearlescentColor = V.int(-1, 255),
    interiorColor    = V.int(-1, 255),
    dashboardColor   = V.int(-1, 255),
    wheelColor       = V.int(-1, 255),
    wheelWidth       = V.num(0, 10, 3),
    wheelSize        = V.num(0, 10, 3),
    wheels           = V.int(-1, 20),
    windowTint       = V.int(-1, 20),
    xenonColor       = V.int(-1, 255),
    neonEnabled      = V.neonEnabled,
    neonColor        = V.rgb,
    tyreSmokeColor   = V.rgb,
    extras           = V.extras,
    livery           = V.int(-1, 255),
    windows          = V.intList(0, 7, 8),
    doors            = V.intList(0, 7, 8),
    tyres            = V.tyres,
    leftHeadlight    = V.bool,
    rightHeadlight   = V.bool,
    frontBumper      = V.bool,
    rearBumper       = V.bool,
    bulletProofTyres = V.bool,
    driftTyres       = V.bool,
}

-- Toutes les clés « mod* » (modSpoilers, modLivery, modTurbo…) : index -1..255 ou booléen
local function modValue(v)
    if type(v) == 'boolean' then return v end
    if isInt(v, -1, 255) then return v end
    return nil
end

local function unknownScalar(v)
    local t = type(v)
    if t == 'boolean' then return v end
    if t == 'number' and v == v and v >= -100000 and v <= 100000 then return v end
    if t == 'string' and #v <= 32 then return v end
    return nil
end

--- Nettoie les props reçues d'un client. Renvoie (table) ou (nil, raison).
--- `model` et `plate` sont vérifiés par l'appelant (comparés au record serveur).
function Security.sanitizeProps(props)
    if type(props) ~= 'table' then return nil, 'type' end
    local out, count = {}, 0
    for k, v in pairs(props) do
        count = count + 1
        if count > 200 then return nil, 'too_many_keys' end
        if type(k) ~= 'string' or #k > 40 then return nil, 'key' end
        if k == 'model' then
            -- comparé ensuite au record par l'appelant ; ici : entier 32 bits seulement
            if type(v) ~= 'number' or not math.tointeger(v) then return nil, 'invalid:model' end
            out[k] = math.tointeger(v)
        elseif k == 'plate' then
            if type(v) ~= 'string' or #v > 16 then return nil, 'invalid:plate' end
            out[k] = v
        else
            local validator = schema[k]
            if validator then
                local clean = validator(v)
                if clean == nil then return nil, 'invalid:' .. k end
                out[k] = clean
            elseif k:match('^mod%u') then
                local clean = modValue(v)
                if clean == nil then return nil, 'invalid:' .. k end
                out[k] = clean
            elseif config.Security.keepUnknownProps then
                local clean = unknownScalar(v)
                if clean ~= nil then out[k] = clean end
            end
        end
    end
    return out
end

-------------------------------------------------------------------------------
-- Déformation : "gx,gy,gz|i:dx:dy:dz;..." (voir client/deformation.lua)
-- Renvoie la chaîne normalisée, false (intact) ou nil + raison (rejet).
-------------------------------------------------------------------------------
local function surfacePoints(gx, gy, gz)
    local total = gx * gy * gz
    local inner = math.max(gx - 2, 0) * math.max(gy - 2, 0) * math.max(gz - 2, 0)
    return total - inner
end

function Security.sanitizeDeform(value)
    if value == false then return false end
    if type(value) ~= 'string' then return nil, 'type' end
    if #value > config.Deformation.maxChars then return nil, 'size' end
    local gx, gy, gz, body = value:match('^(%d+),(%d+),(%d+)|(.+)$')
    gx, gy, gz = tonumber(gx), tonumber(gy), tonumber(gz)
    if not gx or gx < 1 or gx > 12 or gy < 1 or gy > 12 or gz < 1 or gz > 12 then return nil, 'grid' end
    local maxIndex = surfacePoints(gx, gy, gz)

    local parts, seen = {}, {}
    for entry in body:gmatch('[^;]+') do
        local i, dx, dy, dz = entry:match('^(%d+):([%-%d%.e]+):([%-%d%.e]+):([%-%d%.e]+)$')
        i, dx, dy, dz = tonumber(i), tonumber(dx), tonumber(dy), tonumber(dz)
        if not (i and dx and dy and dz) then return nil, 'entry' end
        if i < 1 or i > maxIndex or seen[i] then return nil, 'index' end
        if math.abs(dx) > 3.0 or math.abs(dy) > 3.0 or math.abs(dz) > 3.0 then return nil, 'range' end
        seen[i] = true
        parts[#parts + 1] = { i, dx, dy, dz }
    end
    if #parts == 0 then return false end
    table.sort(parts, function(a, b) return a[1] < b[1] end)

    local out = {}
    for k = 1, #parts do
        local e = parts[k]
        out[k] = ('%d:%g:%g:%g'):format(e[1], e[2], e[3], e[4])
    end
    return ('%d,%d,%d|%s'):format(gx, gy, gz, table.concat(out, ';'))
end

return Security
