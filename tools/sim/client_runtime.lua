--[[
    Runtime CLIENT simulé (au-dessus de tools/sim/runtime.lua) : natifs client, cache et lib ox_lib.
    Utilisé par tools/client_test.lua et tools/resmon_sim.lua.
    luacheck: ignore
]]
local R = require 'tools.sim.runtime'
json = require 'tools.sim.json'
IsDuplicityVersion = function() return false end

local ME = 1
R.serverEvents = {}
R.clientNet = {}
R.cbResponses = {}
R.contexts, R.shown, R.notifs, R.waypoints, R.damageCalls, R.setProps = {}, nil, {}, {}, {}, {}
R.draws = 0
R.stateHandlers = {}

function RegisterNetEvent(name, fn) R.clientNet[name] = fn end
function TriggerServerEvent(name, ...) R.serverEvents[#R.serverEvents + 1] = { name = name, args = table.pack(...) } end
function R.serverSends(name, ...)
    local fn = assert(R.clientNet[name], 'event client non enregistré : ' .. name)
    local args = table.pack(...)
    CreateThread(function() fn(table.unpack(args, 1, args.n)) end)
end
local function lastServerEvent(name)
    for i = #R.serverEvents, 1, -1 do if R.serverEvents[i].name == name then return R.serverEvents[i] end end
end
local function countServerEvents(name)
    local n = 0
    for _, e in ipairs(R.serverEvents) do if e.name == name then n = n + 1 end end
    return n
end

local ped = R.addPlayer(ME, 0.0, 0.0, 30.0)
cache = { ped = ped.handle, playerId = ME, serverId = ME, vehicle = false, seat = false }
local cacheHandlers = {}
local function setCache(key, value)
    local old = cache[key]
    for _, cb in ipairs(cacheHandlers[key] or {}) do cb(value, old) end
    cache[key] = value
end

lib = {
    onCache = function(key, cb) cacheHandlers[key] = cacheHandlers[key] or {} table.insert(cacheHandlers[key], cb) end,
    getVehicleProperties = function(veh)
        local e = R.entities[veh]
        local p = { plate = e.plate, model = e.model, bodyHealth = e.body or 1000.0, color1 = e.color1 or 0 }
        return p
    end,
    setVehicleProperties = function(veh, props)
        R.setProps[#R.setProps + 1] = { veh = veh, props = props }
        local e = R.entities[veh]
        if props.color1 then e.color1 = props.color1 end
        return true
    end,
    callback = { await = function(name, _, ...)
        local fn = R.cbResponses[name]
        if not fn then error('callback non simulé : ' .. name) end
        return fn(...)
    end },
    registerContext = function(t) R.contexts[t.id] = t end,
    showContext = function(id) R.shown = id end,
    notify = function(t) R.notifs[#R.notifs + 1] = t end,
    inputDialog = function() return R.nextInput end,
    alertDialog = function() return 'confirm' end,
}

-- Natifs client
function PlayerId() return ME end
function NetworkDoesNetworkIdExist(netId) return NetworkGetEntityFromNetworkId(netId) ~= 0 end
function NetToVeh(netId) return NetworkGetEntityFromNetworkId(netId) end
function VehToNet(h) return R.entities[h] and R.entities[h].netId or 0 end
function NetworkGetEntityIsNetworked() return true end
function NetworkGetEntityOwner(h) local e = R.entities[h] return e and (e.clientOwner or ME) or -1 end
function HasCollisionLoadedAroundEntity() return true end
function RequestCollisionAtCoord() end
R.groundAt = function() return true, 30.0 end
R.waterAt = function() return false, 0.0 end
function GetGroundZFor_3dCoord(x, y, z) return R.groundAt(x, y, z) end
function GetWaterHeight(x, y, z) return R.waterAt(x, y, z) end
function GetClosestVehicleNodeWithHeading(x, y, z) return true, vector3(x + 15.0, y, 30.0), 45.0 end
function SetEntityHeading(h, v) R.entities[h].h = v end
function SetVehicleOnGroundProperly(h) R.entities[h].grounded = true end
function SetVehicleFuelLevel(h, v) R.entities[h].fuel = v end
function GetVehicleFuelLevel(h) return R.entities[h].fuel or 50.0 end
function GetIsVehicleEngineRunning(h) return R.entities[h].engineOn == true end
function SetVehicleEngineOn(h, on) R.entities[h].engineOn = on end
function SetVehicleKeepEngineOnWhenAbandoned(h, v) R.entities[h].keepEngine = v end
function IsEntityDead() return false end
function GetEntitySubmergedLevel(h) return R.entities[h].submerged or 0.0 end
function GetModelDimensions() return vector3(-1.0, -2.5, -0.5), vector3(1.0, 2.5, 1.0) end
function GetVehicleDeformationAtPos(h, x, y, z)
    local e = R.entities[h]
    local d = e.deform and e.deform[('%.3f:%.3f:%.3f'):format(x, y, z)] or 0.0
    return vector3(d, 0.0, 0.0)
end
-- Réponse simulée du moteur physique : sans effet sur un véhicule gelé ; un choc donné au
-- point × R.damageScale enfonce le point mesuré (choc depuis l'extérieur de la carrosserie).
R.damageScale = 1.0
function SetVehicleDamage(h, x, y, z, dmg, radius)
    R.damageCalls[#R.damageCalls + 1] = dmg
    local e = R.entities[h]
    if e.frozen then return end
    e.deform = e.deform or {}
    local s = R.damageScale
    local k = ('%.3f:%.3f:%.3f'):format(x / s, y / s, z / s)
    e.deform[k] = (e.deform[k] or 0.0) + dmg / 400.0 -- réponse simulée du moteur physique
    e.body = (e.body or 1000.0) - 10.0
end
function GetVehicleHandlingFloat() return 0.7 end
function IsEntityPositionFrozen(h) return R.entities[h] and R.entities[h].frozen == true or false end
function SetEntityInvincible(h, v) R.entities[h].invincible = v end
function SetVehicleCanBeVisiblyDamaged() end
function AddStateBagChangeHandler(key, _, fn) R.stateHandlers[key] = fn end
function GetEntityFromStateBagName(name) return tonumber(name:match('entity:(%d+)')) or 0 end
R.commands = {}
function RegisterCommand(name, fn) R.commands[name] = fn end
function RegisterKeyMapping() end
function SetNewWaypoint(x, y) R.waypoints[#R.waypoints + 1] = { x, y } end
function GetDisplayNameFromVehicleModel() return 'SULTAN' end
function GetLabelText() return 'Sultan RS' end
local unknownModel = GetHashKey('nimportequoi')
function IsModelInCdimage(h) return h ~= unknownModel end
function IsModelAVehicle() return true end
local buzzard = GetHashKey('buzzard')
function IsThisModelABoat() return false end
function IsThisModelAJetski() return false end
function IsThisModelAHeli(h) return h == buzzard end
function IsThisModelAPlane() return false end
function IsThisModelABike() return false end
function IsThisModelABicycle() return false end
function IsThisModelATrain() return false end
for _, n in ipairs({ 'SetTextFont', 'SetTextScale', 'SetTextColour', 'SetTextOutline', 'SetTextCentre',
    'BeginTextCommandDisplayText', 'AddTextComponentSubstringPlayerName' }) do _G[n] = function() end end
function EndTextCommandDisplayText() R.draws = R.draws + 1 end
function DrawLine() R.draws = R.draws + 1 end
function World3dToScreen2d() return true, 0.5, 0.5 end

R.ME, R.ped, R.setCache = ME, ped, setCache
R.lastServerEvent, R.countServerEvents = lastServerEvent, countServerEvents
function R.newVehicle(plate, x, y, z)
    local h = CreateVehicleServerSetter(GetHashKey('sultan'), 'automobile', x or 10.0, y or 0.0, z or 30.0, 0.0)
    R.entities[h].plate = plate
    return h, R.entities[h]
end

return R
