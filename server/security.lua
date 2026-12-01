--[[
    Sécurité : résolution et validation de tout ce qui vient d'un client.
    Le serveur est autoritaire : un client ne peut que rapporter l'état d'un
    véhicule qu'il possède (réseau) ou conduit, à distance cohérente.
]]
local config = require 'config'
local Store = require 'server.store'
local Bridge = require 'bridge.server'

local Security = {}

local function log(src, event, message)
    Bridge.logs.log(src, event, message)
end
Security.log = log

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

--- Le joueur est-il propriétaire réseau ou conducteur de l'entité, et assez proche ?
function Security.canReport(src, entity)
    local ped = GetPlayerPed(src)
    if not ped or ped == 0 then return false, 'no_ped' end
    local isOwner = NetworkGetEntityOwner(entity) == src
    local isDriver = GetPedInVehicleSeat(entity, -1) == ped
    if not isOwner and not isDriver then return false, 'not_owner' end
    local dist = #(GetEntityCoords(ped) - GetEntityCoords(entity))
    if dist > config.Security.maxReportDistance then return false, 'too_far' end
    return true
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
