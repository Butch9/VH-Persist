--[[
    qbx_persistence — point d'entrée client.
    Aucune boucle permanente : uniquement des handlers d'événements.
]]
local config = require 'config'
local Snapshot = require 'client.snapshot'
require 'client.apply'

local driving = nil -- véhicule dont on est le conducteur

local function onDriverExit(vehicle)
    if not DoesEntityExist(vehicle) or not NetworkGetEntityIsNetworked(vehicle) then return end
    if Snapshot.isPersistent(vehicle) then
        Snapshot.send(vehicle, 'exit')
    elseif config.Save.autoPersistOwned then
        TriggerServerEvent('qbx_persistence:server:candidate', VehToNet(vehicle))
    end
end

lib.onCache('seat', function(seat)
    if seat == -1 and cache.vehicle then
        driving = cache.vehicle
    end
end)

lib.onCache('vehicle', function(vehicle, old)
    if old and driving == old and vehicle ~= old then
        driving = nil
        onDriverExit(old)
    end
end)

-- Le serveur demande l'état d'un véhicule dont on est propriétaire réseau
RegisterNetEvent('qbx_persistence:client:requestSnapshot', function(netId, reqId)
    if not NetworkDoesNetworkIdExist(netId) then return end
    local vehicle = NetToVeh(netId)
    if vehicle == 0 or NetworkGetEntityOwner(vehicle) ~= cache.playerId then return end
    Snapshot.send(vehicle, 'request', reqId)
end)

exports('IsPersistent', function(vehicle)
    return Snapshot.isPersistent(vehicle)
end)
