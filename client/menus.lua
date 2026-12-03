--[[
    Menus ox_lib : « Mes véhicules » (joueur), panneau et spawn (staff).
    Toutes les actions staff sont re-vérifiées côté serveur.
]]
local config = require 'config.shared'
local U = require 'shared.utils'
local L = require 'shared.locale'
local Bridge = require 'bridge.client'

local Menus = {}

local function vehicleLabel(model)
    local hash = GetHashKey(model)
    local name = GetDisplayNameFromVehicleModel(hash)
    if name and name ~= '' and name ~= 'CARNOTFOUND' then
        local label = GetLabelText(name)
        if label and label ~= 'NULL' then return label end
        return name
    end
    return model
end

local function distanceTo(v)
    local c = GetEntityCoords(cache.ped)
    return math.sqrt(U.dist2(c.x, c.y, v.x, v.y))
end

local function stateLabel(v)
    if v.destroyed then return L('state_destroyed') end
    if v.state == 'live' then return L('state_live') end
    return L('state_data')
end

-------------------------------------------------------------------------------
-- Joueur : « Mes véhicules »
-------------------------------------------------------------------------------
function Menus.openMyVehicles()
    local list = lib.callback.await('bluff-persist:server:getMyVehicles', false)
    if list == false then return end -- rate limit
    if not list or #list == 0 then
        Bridge.notify.send({ title = L('my_vehicles_title'), description = L('my_vehicles_empty'), type = 'inform' })
        return
    end

    for i = 1, #list do list[i].dist = distanceTo(list[i]) end
    table.sort(list, function(a, b) return a.dist < b.dist end)

    local options = {}
    for i = 1, #list do
        local v = list[i]
        options[#options + 1] = {
            title = ('%s — %s'):format(vehicleLabel(v.model), v.plate),
            description = L('my_vehicle_desc', stateLabel(v), v.dist),
            icon = v.destroyed and 'car-burst' or 'car',
            iconColor = v.state == 'live' and '#4ade80' or nil,
            onSelect = function()
                SetNewWaypoint(v.x, v.y)
                Bridge.notify.send({ title = L('my_vehicles_title'), description = L('gps_set', v.plate), type = 'success' })
            end,
        }
    end

    lib.registerContext({ id = 'qbxp_my_vehicles', title = L('my_vehicles_title'), options = options })
    lib.showContext('qbxp_my_vehicles')
end

RegisterCommand(config.Commands.myVehicles, function() Menus.openMyVehicles() end, false)
TriggerEvent('chat:addSuggestion', '/' .. config.Commands.myVehicles, L('my_vehicles_title'))
if config.Commands.myVehiclesKey and config.Commands.myVehiclesKey ~= '' then
    RegisterKeyMapping(config.Commands.myVehicles, L('my_vehicles_title'), 'keyboard', config.Commands.myVehiclesKey)
end

-------------------------------------------------------------------------------
-- Staff : panneau
-------------------------------------------------------------------------------
local openAdmin -- déclaration anticipée (les sous-menus reviennent à la liste)

local function doAction(v, action, ring)
    local ok, msg = lib.callback.await('bluff-persist:server:admin:action', false, v.id, action)
    Bridge.notify.send({
        title = L('admin_title'),
        description = ok and L(msg or 'admin_action_ok', action, v.plate) or L('admin_action_fail', action),
        type = ok and 'success' or 'error',
    })
    if ok and action ~= 'tp' then openAdmin(ring) end
end

local function openVehicleMenu(v, ring)
    local id = 'qbxp_admin_vehicle'
    lib.registerContext({
        id = id,
        title = ('#%d — %s'):format(v.id, v.plate),
        menu = 'qbxp_admin',
        options = {
            { title = L('admin_info'), icon = 'circle-info', readOnly = true,
              description = L('admin_info_desc', vehicleLabel(v.model), stateLabel(v),
                v.citizenid or L('admin_staff_vehicle'), v.dist, v.bucket) },
            { title = L('admin_tp'), icon = 'location-arrow', onSelect = function() doAction(v, 'tp', ring) end },
            { title = L('admin_gps'), icon = 'map-pin', onSelect = function() SetNewWaypoint(v.x, v.y) end },
            { title = v.frozen and L('admin_unfreeze') or L('admin_freeze'), icon = 'snowflake',
              onSelect = function() doAction(v, v.frozen and 'unfreeze' or 'freeze', ring) end },
            { title = v.locked and L('admin_unlock') or L('admin_lock'), icon = 'lock',
              onSelect = function() doAction(v, 'lock', ring) end },
            { title = L('admin_impound'), icon = 'truck-pickup', onSelect = function()
                if lib.alertDialog({ header = L('admin_impound'), content = L('admin_confirm', v.plate), cancel = true }) == 'confirm' then
                    doAction(v, 'impound', ring)
                end
            end },
            { title = L('admin_unpersist'), icon = 'link-slash', onSelect = function() doAction(v, 'unpersist', ring) end },
            { title = L('admin_delete'), icon = 'trash', iconColor = '#f87171', onSelect = function()
                if lib.alertDialog({ header = L('admin_delete'), content = L('admin_confirm', v.plate), cancel = true }) == 'confirm' then
                    doAction(v, 'delete', ring)
                end
            end },
        },
    })
    lib.showContext(id)
end

openAdmin = function(ring)
    local data = lib.callback.await('bluff-persist:server:admin:list', false, ring or 0)
    if not data then return end

    local options = {
        { title = ring == 1 and L('admin_view_chunk') or L('admin_view_ring'), icon = 'border-all',
          onSelect = function() openAdmin(ring == 1 and 0 or 1) end },
        { title = L('admin_spawn'), icon = 'plus', onSelect = function() Menus.openSpawn() end },
    }
    for i = 1, #data.vehicles do
        local v = data.vehicles[i]
        options[#options + 1] = {
            title = ('#%d %s — %s'):format(v.id, vehicleLabel(v.model), v.plate),
            description = ('%s · %.0f m%s%s'):format(stateLabel(v), v.dist,
                v.frozen and (' · ' .. L('flag_frozen')) or '', v.staff and (' · ' .. L('flag_staff')) or ''),
            icon = v.state == 'live' and 'car' or 'database',
            arrow = true,
            onSelect = function() openVehicleMenu(v, ring) end,
        }
    end

    lib.registerContext({
        id = 'qbxp_admin',
        title = L('admin_list_title', data.chunkX, data.chunkY, data.bucket, data.total),
        options = options,
    })
    lib.showContext('qbxp_admin')
end

RegisterNetEvent('bluff-persist:client:openAdmin', function() openAdmin(0) end)

-------------------------------------------------------------------------------
-- Staff : spawn avec options
-------------------------------------------------------------------------------
local function detectType(hash)
    if IsThisModelABoat(hash) or IsThisModelAJetski(hash) then return 'boat' end
    if IsThisModelAHeli(hash) then return 'heli' end
    if IsThisModelAPlane(hash) then return 'plane' end
    if IsThisModelABike(hash) or IsThisModelABicycle(hash) then return 'bike' end
    if IsThisModelATrain(hash) then return 'train' end
    return 'automobile'
end

function Menus.openSpawn()
    local input = lib.inputDialog(L('spawn_title'), {
        { type = 'input', label = L('spawn_model'), placeholder = 'sultan', required = true },
        { type = 'select', label = L('spawn_type'), default = 'auto', options = {
            { value = 'auto', label = L('spawn_type_auto') },
            { value = 'automobile', label = 'automobile' }, { value = 'bike', label = 'bike' },
            { value = 'boat', label = 'boat' }, { value = 'heli', label = 'heli' },
            { value = 'plane', label = 'plane' }, { value = 'submarine', label = 'submarine' },
            { value = 'trailer', label = 'trailer' }, { value = 'train', label = 'train' },
        } },
        { type = 'checkbox', label = L('spawn_persistent'), checked = true },
        { type = 'checkbox', label = L('spawn_locked') },
        { type = 'checkbox', label = L('spawn_frozen') },
        { type = 'checkbox', label = L('spawn_invincible') },
    })
    if not input then return end

    local model = tostring(input[1] or ''):lower()
    local hash = GetHashKey(model)
    if not IsModelInCdimage(hash) or not IsModelAVehicle(hash) then
        Bridge.notify.send({ title = L('spawn_title'), description = L('spawn_bad_model', model), type = 'error' })
        return
    end
    local vtype = input[2] == 'auto' and detectType(hash) or input[2]

    local ok, netIdOrErr, id = lib.callback.await('bluff-persist:server:admin:spawn', false, {
        model = model, vtype = vtype, persistent = input[3] == true,
        locked = input[4] == true, frozen = input[5] == true, invincible = input[6] == true,
    })
    if ok then
        Bridge.notify.send({ title = L('spawn_title'), description = id and L('spawn_ok_persistent', model, id) or L('spawn_ok', model), type = 'success' })
    else
        Bridge.notify.send({ title = L('spawn_title'), description = L('spawn_fail', tostring(netIdOrErr)), type = 'error' })
    end
end

RegisterNetEvent('bluff-persist:client:openSpawn', function() Menus.openSpawn() end)

-------------------------------------------------------------------------------
-- Profiling (affichage côté staff)
-------------------------------------------------------------------------------
RegisterNetEvent('bluff-persist:client:profile', function(lines)
    if type(lines) ~= 'table' then return end
    for i = 1, #lines do print('[bluff-persist] ' .. tostring(lines[i])) end
    Bridge.notify.send({ title = L('profile_title'), description = table.concat(lines, '\n'), type = 'inform', duration = 15000 })
end)

return Menus
