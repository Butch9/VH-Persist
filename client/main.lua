--[[
    bluff-persist — point d'entrée client.
    Aucune boucle permanente : uniquement des handlers d'événements.
]]
local config = require 'config.shared'
local Snapshot = require 'client.snapshot'
local Apply = require 'client.apply'
require 'client.menus'
require 'client.debug'

local driving = nil -- véhicule dont on est le conducteur

local function onDriverExit(vehicle)
    if not DoesEntityExist(vehicle) or not NetworkGetEntityIsNetworked(vehicle) then return end
    if Snapshot.isPersistent(vehicle) then
        Snapshot.send(vehicle, 'exit')
    elseif config.Save.autoPersistOwned then
        TriggerServerEvent('bluff-persist:server:candidate', VehToNet(vehicle))
    end
end

--- Boucle légère (1 s) active UNIQUEMENT quand on conduit un véhicule persistant :
--- détecte « moteur coupé ».
local function watchEngine(vehicle)
    if not Snapshot.isPersistent(vehicle) then return end
    CreateThread(function()
        local wasOn = GetIsVehicleEngineRunning(vehicle)
        while driving == vehicle and DoesEntityExist(vehicle) do
            Wait(config.Save.engineCheckInterval)
            if driving ~= vehicle or not DoesEntityExist(vehicle) then break end
            local on = GetIsVehicleEngineRunning(vehicle)
            if wasOn and not on then Snapshot.send(vehicle, 'engine') end
            wasOn = on
        end
    end)
end

lib.onCache('seat', function(seat)
    if seat == -1 and cache.vehicle and driving ~= cache.vehicle then
        driving = cache.vehicle
        -- filet de sécurité : véhicule persistant resté gelé (acquittement perdu, migration) alors
        -- que le staff ne l'a pas gelé → dégelé dès qu'on prend le volant
        if Snapshot.isPersistent(driving) and IsEntityPositionFrozen(driving)
            and not Entity(driving).state['qbxp:frozen'] then
            FreezeEntityPosition(driving, false)
        end
        watchEngine(driving)
    end
end)

lib.onCache('vehicle', function(vehicle, old)
    if old and driving == old and vehicle ~= old then
        driving = nil
        onDriverExit(old)
    end
end)

-- Dégâts : un seul snapshot après une rafale de dégâts (anti-rebond), envoyé
-- par le propriétaire réseau du véhicule.
local pendingDamage = {}

AddEventHandler('gameEventTriggered', function(name, args)
    if name ~= 'CEventNetworkEntityDamage' then return end
    local victim = args[1]
    if not victim or pendingDamage[victim] or GetEntityType(victim) ~= 2 then return end
    local suppressed = Apply.suppressDamage[victim]
    if suppressed then
        if GetGameTimer() < suppressed then return end
        Apply.suppressDamage[victim] = nil
    end
    if not Snapshot.isPersistent(victim) or NetworkGetEntityOwner(victim) ~= cache.playerId then return end
    pendingDamage[victim] = true
    SetTimeout(config.Save.damageDebounce, function()
        pendingDamage[victim] = nil
        if DoesEntityExist(victim) and NetworkGetEntityOwner(victim) == cache.playerId then
            Snapshot.send(victim, 'damage')
        end
    end)
end)

-- Le serveur demande l'état d'un véhicule dont on est propriétaire réseau
RegisterNetEvent('bluff-persist:client:requestSnapshot', function(netId, reqId)
    if not NetworkDoesNetworkIdExist(netId) then return end
    local vehicle = NetToVeh(netId)
    if vehicle == 0 or NetworkGetEntityOwner(vehicle) ~= cache.playerId then return end
    Snapshot.send(vehicle, 'request', reqId)
end)

exports('IsPersistent', function(vehicle)
    return Snapshot.isPersistent(vehicle)
end)
