--[[
    Adaptateur garage vide : aucun véhicule n'est considéré comme « possédé ».
    Seuls les véhicules staff sont alors persistables.
]]
local M = { enabled = false }

function M.lookupByPlate() return false end
function M.getState() return nil end
function M.getStatesForPersisted() return {} end
function M.setState() return false end
function M.plateExists() return false end
function M.originOf() return nil end

return M
