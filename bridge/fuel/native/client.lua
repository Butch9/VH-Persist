local M = {}

function M.set(vehicle, level)
    if type(level) ~= 'number' then return end
    SetVehicleFuelLevel(vehicle, level + 0.0)
end

function M.get(vehicle)
    return GetVehicleFuelLevel(vehicle)
end

return M
