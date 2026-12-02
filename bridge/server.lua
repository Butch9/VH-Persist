--[[
    Chargement des adaptateurs côté serveur, selon Config.Bridge.
    Un adaptateur = bridge/<catégorie>/<nom>/server.lua (et client.lua si besoin).
    En cas d'échec de chargement, repli sur l'adaptateur « none » de la catégorie.
]]
local config = require 'config.server'
local U = require 'shared.utils'

local categories = { 'framework', 'garage', 'keys', 'fuel', 'mileage', 'logs' }
-- Catégories sans adaptateur « none » : un échec est bloquant.
local required = { framework = true }

local Bridge = {}

for i = 1, #categories do
    local cat = categories[i]
    local name = config.Bridge[cat] or 'none'
    local ok, mod = pcall(require, ('bridge.%s.%s.server'):format(cat, name))
    if not ok then
        if required[cat] then
            error(('[qbx_persistence] adaptateur %s/%s impossible à charger : %s'):format(cat, name, mod))
        end
        U.warn('Adaptateur %s/%s impossible à charger (%s) : repli sur "none"', cat, name, tostring(mod))
        mod = require(('bridge.%s.none.server'):format(cat))
    end
    Bridge[cat] = mod
    U.debug('bridge %s -> %s', cat, name)
end

return Bridge
