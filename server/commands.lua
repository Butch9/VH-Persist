--[[
    Commandes staff (ACE via Config.Permissions.group). Toutes sont loguées.
]]
local config = require 'config.server'
local L = require 'shared.locale'
local Store = require 'server.store'
local Bridge = require 'bridge.server'
local Persist = require 'server.persist'

local notify = Bridge.framework.notify

local function currentVehicle(src)
    if src == 0 then return nil end
    local veh = GetVehiclePedIsIn(GetPlayerPed(src), false)
    if not veh or veh == 0 then return nil end
    return veh
end

lib.addCommand(config.Commands.persist, {
    help = L('cmd_persist_help'),
    restricted = config.Permissions.group,
}, function(source)
    if not Store.ready then return notify(source, L('err_not_ready'), 'error') end
    local veh = currentVehicle(source)
    if not veh then return notify(source, L('not_in_vehicle'), 'error') end
    local ok, res = Persist.register(veh, { src = source, trusted = true })
    if ok then
        notify(source, L('persist_ok', res), 'success')
        Bridge.logs.log(source, 'staff:persist', ('véhicule %s rendu persistant'):format(res))
    else
        notify(source, L('persist_fail', L('err_' .. tostring(res))), 'error')
    end
end)

lib.addCommand(config.Commands.unpersist, {
    help = L('cmd_unpersist_help'),
    restricted = config.Permissions.group,
}, function(source)
    if not Store.ready then return notify(source, L('err_not_ready'), 'error') end
    local veh = currentVehicle(source)
    if not veh then return notify(source, L('not_in_vehicle'), 'error') end
    local rec = Store.getByEntity(veh)
    if not rec then return notify(source, L('not_persistent'), 'error') end
    local id = rec.id
    Persist.unregister(id, 'staff')
    notify(source, L('unpersist_ok', id), 'success')
    Bridge.logs.log(source, 'staff:unpersist', ('persistance retirée du véhicule %s (%s)'):format(id, rec.plate))
end)

return true
