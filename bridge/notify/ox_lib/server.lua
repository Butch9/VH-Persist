--[[
    Adaptateur notifications : ox_lib (lib.notify chez le joueur).
    Interface serveur :
      send(src, message, kind)   kind ∈ inform | success | error | warning
    Depuis la console serveur (src = 0), le message est affiché.
]]
local M = {}

function M.send(src, message, kind)
    if src == 0 then print(message) return end
    if type(src) ~= 'number' or src < 0 then return end
    TriggerClientEvent('ox_lib:notify', src, { description = message, type = kind or 'inform' })
end

return M
