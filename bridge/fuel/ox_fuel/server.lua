--[[
    Adaptateur carburant : ox_fuel (statebag d'entité `fuel`).
    Interface serveur :
      onSpawn(entity, level)  initialise le carburant d'un véhicule réapparu
      get(entity) -> number|nil
]]
local M = {}

function M.onSpawn(entity, level)
    if type(level) ~= 'number' then return end
    Entity(entity).state:set('fuel', level, true)
end

function M.get(entity)
    local v = Entity(entity).state.fuel
    return type(v) == 'number' and v or nil
end

return M
