--[[
    Adaptateur clés : qbx_vehiclekeys.
    Interface :
      onSpawn(entity, rec)  appelé quand un véhicule persistant réapparaît
    Pour un véhicule possédé, qbx_vehiclekeys gère normalement l'accès du
    propriétaire lui-même. Option Config.Keys.giveToOwnerOnSpawn pour forcer
    la remise des clés. À VÉRIFIER : signature de GiveKeys selon votre version.
]]
local config = require 'config.server'

local M = {}

function M.onSpawn(entity, rec)
    if not config.Keys.giveToOwnerOnSpawn or not rec.citizenid then return end
    local player = exports.qbx_core:GetPlayerByCitizenId(rec.citizenid)
    local src = player and player.PlayerData and player.PlayerData.source
    if not src then return end
    local ok, err = pcall(function()
        exports.qbx_vehiclekeys:GiveKeys(src, entity, true)
    end)
    if not ok then
        print(('^1[qbx_persistence] GiveKeys a échoué : %s^7'):format(err))
    end
end

return M
