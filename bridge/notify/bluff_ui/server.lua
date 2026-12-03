--[[
    Adaptateur notifications : bluff-ui (bandeau de notifications de Bluff RP).
    Le serveur notifie un joueur avec l'event client `bluff-ui:notifier`.
    Repli sur ox_lib si bluff-ui n'est pas démarrée (serveur sans Bluff RP, redémarrage en cours).
]]
local oxlib = require 'bridge.notify.ox_lib.server'

local RESOURCE = 'bluff-ui'
-- types ox_lib → types du bandeau Bluff (info | succes | alerte | erreur)
local TYPES = { inform = 'info', success = 'succes', warning = 'alerte', error = 'erreur' }

local M = {}

function M.send(src, message, kind)
    if src == 0 or GetResourceState(RESOURCE) ~= 'started' then return oxlib.send(src, message, kind) end
    if type(src) ~= 'number' or src < 0 then return end
    TriggerClientEvent('bluff-ui:notifier', src, { type = TYPES[kind] or 'info', message = message })
end

return M
