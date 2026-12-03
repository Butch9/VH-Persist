local U = require 'shared.utils'

local M = {}
function M.onSpawn() end
function M.setLocked() end -- le natif SetVehicleDoorsLocked suffit sans ressource de clés
function M.isLocked(entity) return U.isLockedStatus(GetVehicleDoorLockStatus(entity)) end
return M
