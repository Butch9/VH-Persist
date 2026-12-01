--[[
    Construction et envoi des snapshots d'état d'un véhicule persistant.
    Appelé uniquement sur événement (sortie, moteur coupé, dégâts, demande serveur).
]]
local Bridge = require 'bridge.client'
local Deform = require 'client.deformation'

local Snapshot = {}

function Snapshot.isPersistent(vehicle)
    return vehicle and vehicle ~= 0 and DoesEntityExist(vehicle)
        and Entity(vehicle).state.persistentId ~= nil
end

function Snapshot.build(vehicle)
    local props = lib.getVehicleProperties(vehicle)
    if not props then return nil end
    local fuel = Bridge.fuel.get(vehicle)
    if fuel then props.fuelLevel = fuel end
    return {
        props = props,
        extra = {
            mileage = Bridge.mileage.get(vehicle),
            engineOn = GetIsVehicleEngineRunning(vehicle),
            -- informations pour les politiques « détruit / dans l'eau » (server/policies.lua)
            destroyed = IsEntityDead(vehicle) or GetVehicleEngineHealth(vehicle) <= -3900.0,
            submerged = GetEntitySubmergedLevel(vehicle),
        },
        -- string = déformé, false = intact, nil = désactivé (inchangé côté serveur)
        deform = Deform.sample(vehicle),
    }
end

--- Envoie un snapshot au serveur. reason ∈ exit | engine | damage | request
function Snapshot.send(vehicle, reason, reqId)
    if not Snapshot.isPersistent(vehicle) or not NetworkGetEntityIsNetworked(vehicle) then return false end
    local payload = Snapshot.build(vehicle)
    if not payload then return false end
    TriggerServerEvent('qbx_persistence:server:snapshot', VehToNet(vehicle), reason, payload, reqId)
    return true
end

return Snapshot
