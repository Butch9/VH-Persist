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

return Security
