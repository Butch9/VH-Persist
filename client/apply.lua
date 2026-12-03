--[[
    Application des données d'un véhicule persistant qui vient d'apparaître.
    Le serveur n'envoie ces données qu'au propriétaire réseau de l'entité.
]]
local config = require 'config.shared'
local U = require 'shared.utils'
local Bridge = require 'bridge.client'
local Deform = require 'client.deformation'

local cfg = config.Streaming

local Apply = {
    -- entité -> GetGameTimer() jusqu'auquel ses événements de dégâts sont ignorés
    -- (SetVehicleDamage pendant la réapplication déclenche des événements de dégâts)
    suppressDamage = {},
}

local function waitEntity(netId, timeout)
    local deadline = GetGameTimer() + timeout
    while GetGameTimer() < deadline do
        if NetworkDoesNetworkIdExist(netId) then
            local veh = NetToVeh(netId)
            if veh ~= 0 and DoesEntityExist(veh) then return veh end
        end
        Wait(50)
    end
    return nil
end

--- Rallume le moteur d'un véhicule sans conducteur, et le maintient allumé : GTA peut le couper
--- juste après l'apparition (entité encore gelée, réglages appliqués ensuite). Quelques essais
--- espacés, arrêtés dès qu'un conducteur est au volant (c'est alors lui qui décide).
function Apply.restoreEngine(vehicle)
    SetVehicleKeepEngineOnWhenAbandoned(vehicle, true)
    SetVehicleEngineOn(vehicle, true, true, false)
    CreateThread(function()
        for _ = 1, 10 do
            Wait(500)
            if not DoesEntityExist(vehicle) or NetworkGetEntityOwner(vehicle) ~= cache.playerId then return end
            if GetPedInVehicleSeat(vehicle, -1) ~= 0 then return end
            if not GetIsVehicleEngineRunning(vehicle) then SetVehicleEngineOn(vehicle, true, true, false) end
        end
    end)
end

--- Attend que la collision du sol soit chargée autour du véhicule
--- (sinon il tomberait sous la map une fois dégelé).
local function waitCollision(vehicle)
    local c = GetEntityCoords(vehicle)
    local deadline = GetGameTimer() + cfg.collisionTimeout
    while not HasCollisionLoadedAroundEntity(vehicle) and GetGameTimer() < deadline do
        RequestCollisionAtCoord(c.x, c.y, c.z)
        Wait(100)
    end
end

--- Cherche une position sûre (nœud routier le plus proche).
local function safeNode(x, y, z)
    local found, pos, heading = GetClosestVehicleNodeWithHeading(x, y, z, 1, 3.0, 0)
    if found and pos then return pos, heading end
    return nil
end

--- Vérifie la position (sol, eau, sous la map) et renvoie une correction
--- { x, y, z, h } si le véhicule a dû être déplacé, sinon nil.
function Apply.validatePosition(vehicle)
    waitCollision(vehicle)
    local c = GetEntityCoords(vehicle)

    -- Sous la map : un sol existe au-dessus du véhicule
    local underMap = false
    local foundHere, groundHere = GetGroundZFor_3dCoord(c.x, c.y, c.z + 2.0, false)
    if not foundHere then
        local foundAbove, groundAbove = GetGroundZFor_3dCoord(c.x, c.y, c.z + 100.0, false)
        underMap = foundAbove and groundAbove > c.z + 2.0
    elseif groundHere < c.z - 50.0 then
        underMap = false -- pont / étage : on fait confiance à la position sauvegardée
    end

    -- Dans l'eau : surface d'eau au-dessus du véhicule
    local hasWater, waterZ = GetWaterHeight(c.x, c.y, c.z)
    local inWater = hasWater and waterZ > c.z + 0.5

    if underMap or inWater then
        local pos, heading = safeNode(c.x, c.y, c.z)
        if pos then
            SetEntityCoords(vehicle, pos.x, pos.y, pos.z + 0.5, false, false, false, false)
            SetEntityHeading(vehicle, heading)
            SetVehicleOnGroundProperly(vehicle)
            local n = GetEntityCoords(vehicle)
            U.debug('position corrigée (%s) -> %.1f %.1f %.1f', underMap and 'sous la map' or 'eau', n.x, n.y, n.z)
            return { x = n.x, y = n.y, z = n.z, h = GetEntityHeading(vehicle) }
        end
    elseif foundHere and math.abs(c.z - groundHere) < 3.0 then
        SetVehicleOnGroundProperly(vehicle)
    end
    return nil
end

RegisterNetEvent('bluff-persist:client:apply', function(netId, token, propsJson, deform, flags)
    local vehicle = waitEntity(netId, 3000)
    if not vehicle or NetworkGetEntityOwner(vehicle) ~= cache.playerId then return end

    local data
    if type(propsJson) == 'string' and propsJson ~= '' then
        local ok, decoded = pcall(json.decode, propsJson)
        data = ok and decoded or nil
    end

    if data and type(data.p) == 'table' then
        lib.setVehicleProperties(vehicle, data.p)
        Bridge.fuel.set(vehicle, data.p.fuelLevel)
        if type(data.x) == 'table' and data.x.mileage then Bridge.mileage.set(vehicle, data.x.mileage) end
    end

    if type(deform) == 'string' and deform ~= '' then
        Apply.suppressDamage[vehicle] = GetGameTimer() + 60000
        Deform.apply(vehicle, deform)
        -- SetVehicleDamage modifie aussi les santés et peut casser des éléments :
        -- on ré-applique l'état d'usure enregistré.
        if data and type(data.p) == 'table' and DoesEntityExist(vehicle) then
            local p = data.p
            lib.setVehicleProperties(vehicle, {
                bodyHealth = p.bodyHealth, engineHealth = p.engineHealth, tankHealth = p.tankHealth,
                windows = p.windows, doors = p.doors, tyres = p.tyres,
            })
        end
    end

    if not DoesEntityExist(vehicle) or NetworkGetEntityOwner(vehicle) ~= cache.playerId then return end
    local correction = Apply.validatePosition(vehicle)

    -- Dégel local dès la position validée (le serveur dégèle aussi à l'acquittement) : un véhicule
    -- resté gelé ne roule plus et son moteur ne démarre pas. Sauf gel voulu par le staff.
    if not Entity(vehicle).state['qbxp:frozen'] then FreezeEntityPosition(vehicle, false) end
    if config.Save.restoreEngineState and type(flags) == 'number' and U.hasFlag(flags, U.FLAGS.ENGINE) then
        Apply.restoreEngine(vehicle)
    end
    if Apply.suppressDamage[vehicle] then
        Apply.suppressDamage[vehicle] = GetGameTimer() + 3000
        -- nettoyage même si aucun dégât n'arrive ensuite (pas de fuite)
        SetTimeout(3500, function()
            local untilMs = Apply.suppressDamage[vehicle]
            if untilMs and untilMs <= GetGameTimer() then Apply.suppressDamage[vehicle] = nil end
        end)
    end
    U.debug('apply netId=%s ok', netId)
    TriggerServerEvent('bluff-persist:server:applied', netId, token, correction)
end)

-- Invincibilité : appliquée localement par chaque client qui a l'entité.
-- À VÉRIFIER : comportement lors d'une migration de propriétaire.
AddStateBagChangeHandler('qbxp:inv', nil, function(bagName, _, value)
    -- l'entité peut ne pas encore exister côté client : attente dans un thread,
    -- jamais dans le handler lui-même
    CreateThread(function()
        local entity = GetEntityFromStateBagName(bagName)
        local deadline = GetGameTimer() + 2000
        while entity == 0 and GetGameTimer() < deadline do
            Wait(100)
            entity = GetEntityFromStateBagName(bagName)
        end
        if entity == 0 then return end
        SetEntityInvincible(entity, value == true)
        SetVehicleCanBeVisiblyDamaged(entity, value ~= true)
    end)
end)

return Apply
