--[[
    Exclusions : routing buckets et zones (shells, intérieurs) où aucun véhicule
    n'est persistant. Voir Config.Exclusions.
]]
local config = require 'config.server'
local U = require 'shared.utils'

local cfg = config.Exclusions or {}

local Exclusions = {}

local bucketSet = {}
for _, b in ipairs(cfg.buckets or {}) do
    local n = math.tointeger(b)
    if n then bucketSet[n] = true else U.warn('Exclusions.buckets : valeur invalide %s', tostring(b)) end
end

local ranges = {}
for _, r in ipairs(cfg.bucketRanges or {}) do
    local lo, hi = math.tointeger(r[1]), math.tointeger(r[2])
    if lo and hi and lo <= hi then
        ranges[#ranges + 1] = { lo, hi }
    else
        U.warn('Exclusions.bucketRanges : plage invalide')
    end
end

local function point(p)
    if type(p) ~= 'table' and type(p) ~= 'vector3' then return nil end
    local x, y, z = tonumber(p.x), tonumber(p.y), tonumber(p.z)
    if not (x and y and z) then return nil end
    return { x = x, y = y, z = z }
end

--- Valide et normalise une liste de zones (format de Config.Exclusions.zones).
--- label : nom de la section de config, pour les avertissements.
local function compileZones(list, label)
    local zones = {}
    for i, z in ipairs(list or {}) do
        local zone = { name = z.name or ('zone' .. i), bucket = math.tointeger(z.bucket) }
        local valid = false
        if z.minZ then zone.minZ = tonumber(z.minZ) valid = zone.minZ ~= nil end
        if z.maxZ then zone.maxZ = tonumber(z.maxZ) valid = zone.maxZ ~= nil end
        if z.min or z.max then
            local a, b = point(z.min), point(z.max)
            if a and b then
                zone.min = { x = math.min(a.x, b.x), y = math.min(a.y, b.y), z = math.min(a.z, b.z) }
                zone.max = { x = math.max(a.x, b.x), y = math.max(a.y, b.y), z = math.max(a.z, b.z) }
                valid = true
            else
                valid = false
            end
        end
        if z.center or z.radius then
            local c, r = point(z.center), tonumber(z.radius)
            if c and r and r > 0 then
                zone.center, zone.r2 = c, r * r
                valid = true
            else
                valid = false
            end
        end
        if valid then
            zones[#zones + 1] = zone
        else
            U.warn('%s : zone "%s" ignorée (aucune condition valide)', label, zone.name)
        end
    end
    return zones
end
Exclusions.compileZones = compileZones

local function inZone(zone, x, y, z, bucket)
    if zone.bucket and zone.bucket ~= bucket then return false end
    if zone.minZ and z < zone.minZ then return false end
    if zone.maxZ and z > zone.maxZ then return false end
    if zone.min then
        local a, b = zone.min, zone.max
        if x < a.x or x > b.x or y < a.y or y > b.y or z < a.z or z > b.z then return false end
    end
    if zone.center then
        local c = zone.center
        local dx, dy, dz = x - c.x, y - c.y, z - c.z
        if dx * dx + dy * dy + dz * dz > zone.r2 then return false end
    end
    return true
end

--- Nom de la première zone de la liste (compilée) contenant le point, ou nil.
function Exclusions.zoneAt(list, x, y, z, bucket)
    for i = 1, #list do
        if inZone(list[i], x, y, z, bucket or 0) then return list[i].name end
    end
    return nil
end

local zones = compileZones(cfg.zones, 'Exclusions.zones')

Exclusions.enabled = next(bucketSet) ~= nil or #ranges > 0 or #zones > 0

--- Renvoie le nom de l'exclusion qui s'applique, ou nil.
function Exclusions.check(x, y, z, bucket)
    if not Exclusions.enabled then return nil end
    bucket = bucket or 0
    if bucketSet[bucket] then return 'bucket:' .. bucket end
    for i = 1, #ranges do
        if bucket >= ranges[i][1] and bucket <= ranges[i][2] then return 'bucket:' .. bucket end
    end
    return Exclusions.zoneAt(zones, x, y, z, bucket)
end

--- Variante pour une entité serveur.
function Exclusions.checkEntity(entity)
    if not Exclusions.enabled then return nil end
    local c = GetEntityCoords(entity)
    return Exclusions.check(c.x, c.y, c.z, GetEntityRoutingBucket(entity))
end

if Exclusions.enabled then
    U.info('exclusions actives : %d bucket(s), %d plage(s), %d zone(s)',
        (function() local n = 0 for _ in pairs(bucketSet) do n = n + 1 end return n end)(), #ranges, #zones)
end

return Exclusions
