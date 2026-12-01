--[[
    Adaptateur framework : Qbox (qbx_core).
    Interface :
      getCitizenId(src) -> string|nil
      getSourceByCitizenId(citizenid) -> number|nil
      getVehicleInfo(hash) -> { model = string, type = string }|nil
      notify(src, message, type)
      isStaff(src) -> boolean
]]
local M = {}

M.STAFF_ACE = 'qbx_persistence.staff'

function M.getCitizenId(src)
    local player = exports.qbx_core:GetPlayer(src)
    return player and player.PlayerData and player.PlayerData.citizenid or nil
end

function M.getSourceByCitizenId(citizenid)
    if not citizenid then return nil end
    local player = exports.qbx_core:GetPlayerByCitizenId(citizenid)
    return player and player.PlayerData and player.PlayerData.source or nil
end

-- Table des véhicules partagée de qbx_core (shared/vehicles.lua), indexée par hash.
-- À VÉRIFIER : présence du champ `type` dans votre version de qbx_core.
local byHash
function M.getVehicleInfo(hash)
    if byHash == nil then
        local ok, res = pcall(function() return exports.qbx_core:GetVehiclesByHash() end)
        byHash = (ok and type(res) == 'table') and res or false
    end
    local v = byHash and byHash[hash]
    if not v then return nil end
    return { model = v.model, type = v.type }
end

function M.notify(src, message, kind)
    if not src or src <= 0 then return end
    TriggerClientEvent('ox_lib:notify', src, { description = message, type = kind or 'inform' })
end

function M.isStaff(src)
    if src == 0 then return true end -- console serveur
    return IsPlayerAceAllowed(src, M.STAFF_ACE)
end

return M
