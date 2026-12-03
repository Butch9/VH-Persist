--[[
    Adaptateur notifications : bluff-ui (export client `notifier`).
    Reçoit le format de lib.notify ({ title, description, type, duration }) et le convertit.
    Repli sur ox_lib si bluff-ui n'est pas démarrée.
]]
local oxlib = require 'bridge.notify.ox_lib.client'

local RESOURCE = 'bluff-ui'
local TYPES = { inform = 'info', success = 'succes', warning = 'alerte', error = 'erreur' }

local M = {}

function M.send(data)
    if type(data) ~= 'table' then return end
    if GetResourceState(RESOURCE) ~= 'started' then return oxlib.send(data) end
    local ok = pcall(function()
        exports[RESOURCE]:notifier({
            type = TYPES[data.type] or 'info',
            titre = data.title,
            message = data.description,
            duree = data.duration,
        })
    end)
    if not ok then oxlib.send(data) end
end

return M
