--[[
    Adaptateur clés : qbx_vehiclekeys.
    Interface :
      onSpawn(entity, rec)      appelé quand un véhicule persistant réapparaît
      setLocked(entity, locked) aligne le verrouillage de qbx_vehiclekeys sur l'état enregistré
      isLocked(entity)          état de verrouillage actuel (source de vérité de qbx_vehiclekeys)
    Pour un véhicule possédé, qbx_vehiclekeys gère normalement l'accès du
    propriétaire lui-même. Option Config.Keys.giveToOwnerOnSpawn pour forcer
    la remise des clés. À VÉRIFIER : signature de GiveKeys selon votre version.
]]
local config = require 'config.server'
local U = require 'shared.utils'

local M = {}

--- qbx_vehiclekeys garde l'état des portières dans le statebag répliqué `doorslockstate`
--- (1 = ouvert, 2 = fermé). Une entité qui n'en a pas est traitée comme un véhicule de PNJ :
--- à la première approche, son verrouillage est tiré au sort (spawnLockedIfParked, 75 % par
--- défaut). Un véhicule persistant recréé doit donc recevoir ce statebag tout de suite.
function M.setLocked(entity, locked)
    if not DoesEntityExist(entity) then return end
    local ok, err = pcall(function()
        exports.qbx_vehiclekeys:SetLockState(entity, locked and 'lock' or 'unlock')
    end)
    if not ok then
        -- export absent (autre version) : même statebag, posé directement
        U.warn('SetLockState indisponible (%s) : statebag doorslockstate posé directement', tostring(err))
        Entity(entity).state:set('doorslockstate', U.lockStatus(locked), true)
    end
end

--- Le statebag fait foi (qbx_vehiclekeys le pose à chaque verrouillage et le client s'y
--- resynchronise) ; repli sur le natif tant qu'il n'existe pas.
function M.isLocked(entity)
    local status = Entity(entity).state.doorslockstate
    if math.type(status) ~= 'integer' then status = GetVehicleDoorLockStatus(entity) end
    return U.isLockedStatus(status)
end

function M.onSpawn(entity, rec)
    if not config.Keys.giveToOwnerOnSpawn or not rec.citizenid then return end
    local player = exports.qbx_core:GetPlayerByCitizenId(rec.citizenid)
    local src = player and player.PlayerData and player.PlayerData.source
    if not src then return end
    local ok, err = pcall(function()
        exports.qbx_vehiclekeys:GiveKeys(src, entity, true)
    end)
    if not ok then
        print(('^1[bluff-persist] GiveKeys a échoué : %s^7'):format(err))
    end
end

return M
