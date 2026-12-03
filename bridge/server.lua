--[[
    Chargement des adaptateurs côté serveur, selon Config.Bridge.
    Un adaptateur = bridge/<catégorie>/<nom>/server.lua (et client.lua si besoin).
    En cas d'échec de chargement, repli sur l'adaptateur « none » de la catégorie.
]]
local config = require 'config.server'
local U = require 'shared.utils'

local categories = { 'framework', 'garage', 'keys', 'fuel', 'mileage', 'logs', 'notify' }
-- Adaptateur de repli quand celui de la config ne se charge pas (« none » par défaut).
local fallback = { notify = 'ox_lib' }
-- Catégories sans adaptateur « none » : un échec est bloquant.
local required = { framework = true }

local Bridge = {}

for i = 1, #categories do
    local cat = categories[i]
    local name = config.Bridge[cat] or 'none'
    local ok, mod = pcall(require, ('bridge.%s.%s.server'):format(cat, name))
    if not ok then
        if required[cat] then
            error(('[bluff-persist] adaptateur %s/%s impossible à charger : %s'):format(cat, name, mod))
        end
        local repli = fallback[cat] or 'none'
        U.warn('Adaptateur %s/%s impossible à charger (%s) : repli sur "%s"', cat, name, tostring(mod), repli)
        mod = require(('bridge.%s.%s.server'):format(cat, repli))
    end
    Bridge[cat] = mod
    U.debug('bridge %s -> %s', cat, name)
end

return Bridge
