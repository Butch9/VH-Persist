--[[
    Déformation de carrosserie : échantillonnage et réapplication.

    Format stocké : "gx,gy,gz|i:dx:dy:dz;i:dx:dy:dz;..."
      - gx,gy,gz : grille utilisée (les points sont recalculés à partir du modèle,
        on ne stocke donc que l'index du point et son vecteur de déformation)
      - seuls les points déformés au-delà du seuil sont présents
      - valeurs arrondies (Deformation.decimals)

    Limites : approximation (SetVehicleDamage ne permet pas d'imposer une
    direction ni une forme exacte), dépend du modèle, coût ponctuel au spawn.
]]
local config = require 'config.shared'
local U = require 'shared.utils'

local cfg = config.Deformation

local Deform = {}

local pointsCache = {} -- "model:gx:gy:gz" -> { vector3, ... }

--- Points d'échantillonnage (surface de la boîte englobante), déterministes.
local function getPoints(model, gx, gy, gz)
    local key = ('%d:%d:%d:%d'):format(model, gx, gy, gz)
    local pts = pointsCache[key]
    if pts then return pts end

    local min, max = GetModelDimensions(model)
    local cx, cy, cz = (min.x + max.x) / 2, (min.y + max.y) / 2, (min.z + max.z) / 2
    local inset = cfg.inset
    pts = {}
    for ix = 0, gx - 1 do
        for iy = 0, gy - 1 do
            for iz = 0, gz - 1 do
                if ix == 0 or ix == gx - 1 or iy == 0 or iy == gy - 1 or iz == 0 or iz == gz - 1 then
                    local tx = gx > 1 and ix / (gx - 1) or 0.5
                    local ty = gy > 1 and iy / (gy - 1) or 0.5
                    local tz = gz > 1 and iz / (gz - 1) or 0.5
                    local x = min.x + (max.x - min.x) * tx
                    local y = min.y + (max.y - min.y) * ty
                    local z = min.z + (max.z - min.z) * tz
                    pts[#pts + 1] = vector3(cx + (x - cx) * inset, cy + (y - cy) * inset, cz + (z - cz) * inset)
                end
            end
        end
    end
    pointsCache[key] = pts
    return pts
end

local function fmt(v)
    local r = U.round(v, cfg.decimals)
    if r == 0 then return '0' end
    return ('%g'):format(r)
end

--- Échantillonne la déformation.
--- Renvoie : string (déformé), false (non déformé), nil (désactivé).
function Deform.sample(vehicle)
    if not cfg.enabled then return nil end
    -- Carrosserie intacte : rien à mesurer (et la déformation éventuelle a été réparée)
    if GetVehicleBodyHealth(vehicle) >= 999.9 then return false end

    local g = cfg.grid
    local pts = getPoints(GetEntityModel(vehicle), g.x, g.y, g.z)
    local parts = {}
    local threshold = cfg.threshold
    for i = 1, #pts do
        local p = pts[i]
        local d = GetVehicleDeformationAtPos(vehicle, p.x, p.y, p.z)
        if #d >= threshold then
            parts[#parts + 1] = ('%d:%s:%s:%s'):format(i, fmt(d.x), fmt(d.y), fmt(d.z))
        end
    end
    if #parts == 0 then return false end
    return ('%d,%d,%d|%s'):format(g.x, g.y, g.z, table.concat(parts, ';'))
end

--- Décode une chaîne de déformation : gx, gy, gz, { {i, dx, dy, dz}, ... }
local function decode(data)
    local gx, gy, gz, body = data:match('^(%d+),(%d+),(%d+)|(.*)$')
    if not gx then return nil end
    local entries = {}
    for i, dx, dy, dz in body:gmatch('(%d+):([%-%d%.e]+):([%-%d%.e]+):([%-%d%.e]+)') do
        entries[#entries + 1] = { tonumber(i), tonumber(dx), tonumber(dy), tonumber(dz) }
    end
    return tonumber(gx), tonumber(gy), tonumber(gz), entries
end

--- Chocs successifs de SetVehicleDamage jusqu'à approcher la déformation cible.
--- Mesuré en jeu (Sultan) : un choc hors carrosserie avec un grand rayon enfonce le point visé
--- d'environ 0,004 m par unité de force, mais déforme aussi tout le véhicule (≈ 10 × plus au total).
--- Un choc par point (29 chocs) écrasait donc la voiture (11,7 m obtenus pour 2,2 m visés).
--- On frappe un seul point à la fois, le plus en retard, puis on remesure tout : les chocs
--- suivants ne complètent que ce qui manque encore.
local function applyPasses(vehicle, data)
    local gx, gy, gz, entries = decode(data)
    if not gx or #entries == 0 then return end

    local pts = getPoints(GetEntityModel(vehicle), gx, gy, gz)
    local targets = {}
    for i = 1, #entries do
        local e = entries[i]
        local p = pts[e[1]]
        if p and e[2] and e[3] and e[4] then
            local mag = math.sqrt(e[2] * e[2] + e[3] * e[3] + e[4] * e[4])
            targets[#targets + 1] = { p = p, mag = mag }
        end
    end
    if #targets == 0 then return end

    -- Les véhicules peu déformables (multiplicateur bas) demandent plus de force
    local handlingMult = GetVehicleHandlingFloat(vehicle, 'CHandlingData', 'fDeformationDamageMult')
    if not handlingMult or handlingMult <= 0.05 then handlingMult = 0.05 end
    local force = cfg.damageMultiplier / handlingMult
    local s = cfg.positionScale

    for hit = 1, cfg.maxPasses do
        if not DoesEntityExist(vehicle) then return end
        local worst, worstCur, worstDeficit, remaining = nil, 0, 0, 0
        for i = 1, #targets do
            local t = targets[i]
            if not t.stuck then
                local cur = #GetVehicleDeformationAtPos(vehicle, t.p.x, t.p.y, t.p.z)
                if cur < t.mag * cfg.tolerance then
                    remaining = remaining + 1
                    local deficit = t.mag - cur
                    if deficit > worstDeficit then worst, worstCur, worstDeficit = t, cur, deficit end
                end
            end
        end
        U.debug('déformation choc %d : %d/%d points à compléter', hit, remaining, #targets)
        if not worst then break end
        SetVehicleDamage(vehicle, worst.p.x * s, worst.p.y * s, worst.p.z * s, worstDeficit * force, cfg.radius, true)
        Wait(cfg.passDelay)
        if not DoesEntityExist(vehicle) then return end
        -- point qui ne bouge plus (zone rigide, choc trop faible) : abandonné, pas de boucle inutile
        local after = #GetVehicleDeformationAtPos(vehicle, worst.p.x, worst.p.y, worst.p.z)
        if after - worstCur < 0.005 then worst.stuck = true end
    end
end

-- Une seule réapplication à la fois : plusieurs véhicules déformés qui apparaissent
-- ensemble sont traités l'un après l'autre (charge client lissée)
local busy = false

--- Ré-applique la déformation (bloquant : plusieurs passes sur quelques frames).
function Deform.apply(vehicle, data)
    if not cfg.enabled or type(data) ~= 'string' or data == '' then return end
    local waited = 0
    while busy and waited < 10000 do
        Wait(100)
        waited = waited + 100
    end
    busy = true
    -- Véhicule gelé par le serveur jusqu'à l'acquittement : sans physique active, SetVehicleDamage
    -- n'a aucun effet. Dégel local le temps des passes (collision déjà chargée) ; il n'est regelé
    -- que s'il est gelé par le staff (statebag qbxp:frozen), sinon il resterait figé.
    local frozen = IsEntityPositionFrozen(vehicle)
    if frozen then FreezeEntityPosition(vehicle, false) end
    local ok, err = pcall(applyPasses, vehicle, data)
    if frozen and DoesEntityExist(vehicle) and Entity(vehicle).state['qbxp:frozen'] then
        FreezeEntityPosition(vehicle, true)
    end
    busy = false
    if not ok then U.debug('déformation : %s', tostring(err)) end
end

return Deform
