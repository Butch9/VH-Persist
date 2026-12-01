--[[
    Adaptateur carburant client : ox_fuel.
      set(vehicle, level)   get(vehicle) -> number
]]
local M = {}

function M.set(vehicle, level)
    if type(level) ~= 'number' then return end
    SetVehicleFuelLevel(vehicle, level + 0.0)
end

function M.get(vehicle)
    local v = Entity(vehicle).state.fuel
    if type(v) == 'number' then return v end
    return GetVehicleFuelLevel(vehicle)
end

return M
