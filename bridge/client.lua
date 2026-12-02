--[[
    Chargement des adaptateurs côté client (seules certaines catégories en ont).
]]
local config = require 'config.shared'
local U = require 'shared.utils'

local categories = { 'fuel', 'mileage' }

local Bridge = {}

for i = 1, #categories do
    local cat = categories[i]
    local name = config.Bridge[cat] or 'none'
    local ok, mod = pcall(require, ('bridge.%s.%s.client'):format(cat, name))
    if not ok then
        U.warn('Adaptateur client %s/%s impossible à charger (%s) : repli', cat, name, tostring(mod))
        mod = require(('bridge.%s.%s.client'):format(cat, cat == 'fuel' and 'native' or 'none'))
    end
    Bridge[cat] = mod
end

return Bridge
