--[[
    Tests de scénario CÔTÉ CLIENT sur runtime simulé : lua5.4 tools/client_test.lua
    Exerce client/*.lua : application des props, déformation, validation de
    position, snapshots (sortie, moteur, dégâts, demande serveur), auto-persistance,
    menus ox_lib, overlay de debug ; et la compatibilité du format de déformation
    client avec le validateur serveur.
    Ce n'est pas GTA : les natifs sont simulés de façon simple et déterministe.
    luacheck: ignore
]]
local R = require 'tools.sim.runtime'
json = require 'tools.sim.json'
IsDuplicityVersion = function() return false end

local config = require 'config'
config.Debug = false
config.Logs.console = false

local passed, failed = 0, 0
local function check(name, cond, extra)
    if cond then passed = passed + 1
    else failed = failed + 1 print('ÉCHEC : ' .. name .. (extra and (' — ' .. tostring(extra)) or '')) end
end

-------------------------------------------------------------------------------
-- Runtime client simulé
-------------------------------------------------------------------------------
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
function IsEntityDead() return false end
function GetEntitySubmergedLevel(h) return R.entities[h].submerged or 0.0 end
function GetModelDimensions() return vector3(-1.0, -2.5, -0.5), vector3(1.0, 2.5, 1.0) end
function GetVehicleDeformationAtPos(h, x, y, z)
    local e = R.entities[h]
    local d = e.deform and e.deform[('%.3f:%.3f:%.3f'):format(x, y, z)] or 0.0
    return vector3(d, 0.0, 0.0)
end
function SetVehicleDamage(h, x, y, z, dmg, radius)
    R.damageCalls[#R.damageCalls + 1] = dmg
    local e = R.entities[h]
    e.deform = e.deform or {}
    local k = ('%.3f:%.3f:%.3f'):format(x, y, z)
    e.deform[k] = (e.deform[k] or 0.0) + dmg / 400.0 -- réponse simulée du moteur physique
    e.body = (e.body or 1000.0) - 10.0
end
function GetVehicleHandlingFloat() return 0.7 end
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

-------------------------------------------------------------------------------
require 'client.main'
local L = require 'shared.locale'
local Deform = require 'client.deformation'
local Security = require 'server.security' -- validateur serveur (compatibilité de format)

check('chargement : modules client sans erreur', R.clientNet['qbx_persistence:client:apply'] ~= nil)
check('locales : FR chargé', L('my_vehicles_title') == 'Mes véhicules', L('my_vehicles_title'))
check('commande joueur enregistrée', R.commands[config.Commands.myVehicles] ~= nil)
check('export client IsPersistent', R.myExports.IsPersistent ~= nil)

local function newVehicle(plate, x, y, z)
    local h = CreateVehicleServerSetter(GetHashKey('sultan'), 'automobile', x or 10.0, y or 0.0, z or 30.0, 0.0)
    R.entities[h].plate = plate
    return h, R.entities[h]
end

-------------------------------------------------------------------------------
-- 1. Application des props (+ carburant + ack)
-------------------------------------------------------------------------------
local veh, e = newVehicle('APPLY001')
e.state.persistentId = 11
local U = require 'shared.utils'
local stored = U.canonicalJson({ p = { plate = 'APPLY001', model = e.model, color1 = 7, fuelLevel = 42.5 }, x = { mileage = 10 } })
R.serverSends('qbx_persistence:client:apply', e.netId, 1234, stored, nil, 0)
R.advance(500)
check('apply : setVehicleProperties appelé avec les props', #R.setProps == 1 and R.setProps[1].props.color1 == 7)
check('apply : carburant appliqué', e.fuel == 42.5, e.fuel)
local ack = lastServerEvent('qbx_persistence:server:applied')
check('apply : acquittement avec le jeton', ack and ack.args[1] == e.netId and ack.args[2] == 1234 and ack.args[3] == nil)
check('apply : posé au sol', e.grounded == true)

-- non propriétaire : ignore
local acks = countServerEvents('qbx_persistence:server:applied')
local veh2, e2 = newVehicle('APPLY002')
e2.clientOwner = 2
R.serverSends('qbx_persistence:client:apply', e2.netId, 99, stored, nil, 0)
R.advance(500)
check('apply : ignoré si non propriétaire réseau', countServerEvents('qbx_persistence:server:applied') == acks)

-- props corrompues : pas de plantage, ack quand même (véhicule utilisable)
R.serverSends('qbx_persistence:client:apply', e.netId, 55, '{corrompu', nil, 0)
R.advance(500)
check('apply : JSON corrompu toléré', lastServerEvent('qbx_persistence:server:applied').args[2] == 55)

-------------------------------------------------------------------------------
-- 2. Validation de position
-------------------------------------------------------------------------------
local veh3, e3 = newVehicle('UNDER001', 100.0, 100.0, -60.0)
R.groundAt = function(x, y, z) if z > 0 then return true, 30.0 end return false, 0.0 end
R.serverSends('qbx_persistence:client:apply', e3.netId, 7, stored, nil, 0)
R.advance(500)
local corr = lastServerEvent('qbx_persistence:server:applied').args[3]
check('position : sous la map → correction vers la route', corr and math.abs(corr.x - 115.0) < 0.01 and corr.z > 0, corr and corr.x)

local veh4, e4 = newVehicle('WATER001', 200.0, 200.0, 0.0)
R.groundAt = function() return true, -20.0 end
R.waterAt = function() return true, 2.0 end
R.serverSends('qbx_persistence:client:apply', e4.netId, 8, stored, nil, 0)
R.advance(500)
corr = lastServerEvent('qbx_persistence:server:applied').args[3]
check('position : dans l\'eau → correction', corr ~= nil)

local veh5, e5 = newVehicle('BRIDGE01', 300.0, 300.0, 80.0)
R.groundAt = function() return true, 10.0 end -- sol 70 m plus bas : pont / étage
R.waterAt = function() return false, 0.0 end
R.serverSends('qbx_persistence:client:apply', e5.netId, 9, stored, nil, 0)
R.advance(500)
check('position : pont / étage conservé', lastServerEvent('qbx_persistence:server:applied').args[3] == nil)
R.groundAt = function() return true, 30.0 end

-------------------------------------------------------------------------------
-- 3. Déformation : échantillonnage, compatibilité serveur, réapplication
-------------------------------------------------------------------------------
local vd, ed = newVehicle('DEFORM01')
check('déformation : carrosserie intacte → false', Deform.sample(vd) == false)
ed.body = 700.0
ed.deform = {}
-- enfonce l'avant : quelques points de la grille
local pts = {}
do
    local g = config.Deformation.grid
    local sampleKeys = {}
    local min, max = GetModelDimensions()
    -- on réutilise l'échantillonneur pour connaître les clés de points : 1er passage à vide
    local orig = GetVehicleDeformationAtPos
    GetVehicleDeformationAtPos = function(h, x, y, z)
        sampleKeys[#sampleKeys + 1] = ('%.3f:%.3f:%.3f'):format(x, y, z)
        return vector3(0, 0, 0)
    end
    Deform.sample(vd)
    GetVehicleDeformationAtPos = orig
    pts = sampleKeys
end
check('déformation : nombre de points = surface de la grille', #pts == 90, #pts)
ed.deform[pts[5]] = 0.31
ed.deform[pts[40]] = 0.12
ed.deform[pts[41]] = 0.01 -- sous le seuil : ignoré
local sampled = Deform.sample(vd)
check('déformation : format compact', sampled == '5,7,3|5:0.31:0:0;40:0.12:0:0', sampled)
check('déformation : acceptée par le validateur serveur', Security.sanitizeDeform(sampled) == sampled)

local vr, er = newVehicle('DEFORM02')
local damageBefore = #R.damageCalls
local stored2 = U.canonicalJson({ p = { plate = 'DEFORM02', model = er.model, bodyHealth = 650.0, engineHealth = 900.0 } })
R.serverSends('qbx_persistence:client:apply', er.netId, 10, stored2, sampled, 0)
R.advance(2000)
check('déformation : SetVehicleDamage appelé', #R.damageCalls > damageBefore)
check('déformation : cible atteinte (≥ tolérance)', (er.deform[pts[5]] or 0) >= 0.31 * config.Deformation.tolerance
    and (er.deform[pts[40]] or 0) >= 0.12 * config.Deformation.tolerance, er.deform[pts[5]])
check('déformation : passes bornées', #R.damageCalls - damageBefore <= 2 * config.Deformation.maxPasses)
local last = R.setProps[#R.setProps].props
check('déformation : santés ré-appliquées après', last.bodyHealth == 650.0 and last.engineHealth == 900.0)

-------------------------------------------------------------------------------
-- 4. Snapshots : sortie, moteur coupé, dégâts, demande serveur
-------------------------------------------------------------------------------
local vs, es = newVehicle('SNAP0001')
es.state.persistentId = 21
es.engineOn = true
setCache('vehicle', vs)
setCache('seat', -1)
R.advance(1500)
es.engineOn = false
R.advance(1500)
local snap = lastServerEvent('qbx_persistence:server:snapshot')
check('snapshot : moteur coupé', snap and snap.args[2] == 'engine' and snap.args[1] == es.netId)
check('snapshot : contenu (props, extra, déformation)', snap and snap.args[3].props.plate == 'SNAP0001'
    and snap.args[3].extra.engineOn == false and snap.args[3].deform == false)
setCache('seat', false)
setCache('vehicle', false)
R.advance(200)
snap = lastServerEvent('qbx_persistence:server:snapshot')
check('snapshot : sortie du conducteur', snap and snap.args[2] == 'exit')
local engineSnaps = countServerEvents('qbx_persistence:server:snapshot')
es.engineOn = true
R.advance(3000)
es.engineOn = false
R.advance(3000)
check('snapshot : plus de surveillance moteur hors du véhicule', countServerEvents('qbx_persistence:server:snapshot') == engineSnaps)

-- passager : pas de snapshot à la sortie
setCache('vehicle', vs)
setCache('seat', 0)
setCache('seat', false)
setCache('vehicle', false)
R.advance(200)
check('snapshot : rien pour un passager', countServerEvents('qbx_persistence:server:snapshot') == engineSnaps)

-- dégâts : rafale → un seul snapshot
local before = countServerEvents('qbx_persistence:server:snapshot')
for _ = 1, 6 do TriggerEvent('gameEventTriggered', 'CEventNetworkEntityDamage', { vs, ped.handle }) end
R.advance(config.Save.damageDebounce + 500)
check('dégâts : anti-rebond (1 snapshot)', countServerEvents('qbx_persistence:server:snapshot') == before + 1)
check('dégâts : raison damage', lastServerEvent('qbx_persistence:server:snapshot').args[2] == 'damage')
-- autre événement de jeu ignoré
TriggerEvent('gameEventTriggered', 'CEventNetworkPlayerEnteredVehicle', { vs })
R.advance(config.Save.damageDebounce + 500)
check('dégâts : autres événements ignorés', countServerEvents('qbx_persistence:server:snapshot') == before + 1)

-- dégâts pendant la réapplication de la déformation : ignorés
local vq, eq = newVehicle('SUPPR001')
eq.state.persistentId = 31
local origDamage = SetVehicleDamage
SetVehicleDamage = function(h, ...)
    origDamage(h, ...)
    TriggerEvent('gameEventTriggered', 'CEventNetworkEntityDamage', { h, 0 })
end
local b2 = countServerEvents('qbx_persistence:server:snapshot')
R.serverSends('qbx_persistence:client:apply', eq.netId, 12, U.canonicalJson({ p = { plate = 'SUPPR001' } }), sampled, 0)
R.advance(config.Save.damageDebounce + 1500)
SetVehicleDamage = origDamage
check('dégâts : ignorés pendant/juste après la réapplication', countServerEvents('qbx_persistence:server:snapshot') == b2)

-- demande serveur
R.serverSends('qbx_persistence:client:requestSnapshot', es.netId, 777)
R.advance(200)
snap = lastServerEvent('qbx_persistence:server:snapshot')
check('snapshot : réponse à une demande (reqId)', snap.args[2] == 'request' and snap.args[4] == 777)
es.clientOwner = 2
local b3 = countServerEvents('qbx_persistence:server:snapshot')
R.serverSends('qbx_persistence:client:requestSnapshot', es.netId, 778)
R.advance(200)
check('snapshot : demande ignorée si non propriétaire', countServerEvents('qbx_persistence:server:snapshot') == b3)

-- véhicule non persistant : candidat à l'auto-persistance
local vc, ec = newVehicle('CAND0001')
setCache('vehicle', vc)
setCache('seat', -1)
setCache('seat', false)
setCache('vehicle', false)
R.advance(200)
local cand = lastServerEvent('qbx_persistence:server:candidate')
check('auto-persistance : candidat envoyé', cand and cand.args[1] == ec.netId)

-------------------------------------------------------------------------------
-- 5. Invincibilité (statebag)
-------------------------------------------------------------------------------
R.stateHandlers['qbxp:inv'](('entity:%d'):format(vs), 'qbxp:inv', true)
R.advance(100)
check('statebag qbxp:inv appliquée', es.invincible == true)

-------------------------------------------------------------------------------
-- 6. Menus
-------------------------------------------------------------------------------
R.cbResponses['qbx_persistence:server:getMyVehicles'] = function()
    return {
        { id = 1, plate = 'FAR00001', model = 'sultan', x = 500.0, y = 0.0, z = 30.0, state = 'data' },
        { id = 2, plate = 'NEAR0001', model = 'sultan', x = 10.0, y = 0.0, z = 30.0, state = 'live', destroyed = false },
    }
end
R.commands[config.Commands.myVehicles]()
R.advance(100)
local ctx = R.contexts.qbxp_my_vehicles
check('menu joueur : affiché', R.shown == 'qbxp_my_vehicles' and ctx and #ctx.options == 2)
check('menu joueur : trié par distance', ctx.options[1].title:find('NEAR0001', 1, true) ~= nil)
check('menu joueur : libellé du modèle', ctx.options[1].title:find('Sultan RS', 1, true) ~= nil)
ctx.options[2].onSelect()
check('menu joueur : point GPS', R.waypoints[#R.waypoints][1] == 500.0)
R.cbResponses['qbx_persistence:server:getMyVehicles'] = function() return {} end
R.commands[config.Commands.myVehicles]()
R.advance(100)
check('menu joueur : liste vide → notification', R.notifs[#R.notifs].description == L('my_vehicles_empty'))

-- panneau staff
local actionsCalled = {}
R.cbResponses['qbx_persistence:server:admin:list'] = function(ring)
    return { chunkX = 0, chunkY = 0, bucket = 0, total = 1, vehicles = {
        { id = 5, plate = 'ADM00001', model = 'sultan', x = 1.0, y = 1.0, z = 30.0, state = 'live', dist = 3.0, frozen = false, locked = true, staff = true },
    } }
end
R.cbResponses['qbx_persistence:server:admin:action'] = function(id, action) actionsCalled[#actionsCalled + 1] = action return true end
R.serverSends('qbx_persistence:client:openAdmin')
R.advance(100)
local adm = R.contexts.qbxp_admin
check('panneau : liste affichée', R.shown == 'qbxp_admin' and #adm.options == 3)
adm.options[3].onSelect()
local vm = R.contexts.qbxp_admin_vehicle
check('panneau : sous-menu véhicule', R.shown == 'qbxp_admin_vehicle' and #vm.options == 8)
for _, opt in ipairs(vm.options) do if opt.onSelect then opt.onSelect() end end
R.advance(100)
local joined = table.concat(actionsCalled, ',')
check('panneau : toutes les actions appelées', joined == 'tp,freeze,lock,impound,unpersist,delete', joined)

-- spawn staff
local spawnReq
R.cbResponses['qbx_persistence:server:admin:spawn'] = function(opts) spawnReq = opts return true, 42, 9 end
R.nextInput = { 'Buzzard', 'auto', true, false, true, false }
R.serverSends('qbx_persistence:client:openSpawn')
R.advance(100)
check('spawn : type détecté (hélico) et options', spawnReq and spawnReq.model == 'buzzard' and spawnReq.vtype == 'heli'
    and spawnReq.persistent == true and spawnReq.frozen == true and spawnReq.locked == false)
spawnReq = nil
R.nextInput = { 'nimportequoi', 'auto', true, false, false, false }
R.serverSends('qbx_persistence:client:openSpawn')
R.advance(100)
check('spawn : modèle inconnu bloqué côté client', spawnReq == nil and R.notifs[#R.notifs].type == 'error')
R.nextInput = nil
R.serverSends('qbx_persistence:client:openSpawn')
R.advance(100)
check('spawn : dialogue annulé', spawnReq == nil)

-------------------------------------------------------------------------------
-- 7. Overlay de debug
-------------------------------------------------------------------------------
R.serverSends('qbx_persistence:client:debugToggle', true)
R.serverSends('qbx_persistence:client:debugData', { chunkX = 0, chunkY = 0, bucket = 0, chunkCount = 3, records = 3,
    live = 1, queue = 0, dirty = 0, vehicles = { { 1, 5.0, 5.0, 30.0, 'live', 'ABC', 0, 0 }, { 2, 900.0, 900.0, 30.0, 'data', 'FAR', 0, 0 } } })
R.advance(100)
local drawsOn = R.draws
check('overlay : dessine quand actif', drawsOn > 0)
R.serverSends('qbx_persistence:client:debugToggle', false)
R.advance(100)
local drawsOff = R.draws
R.advance(500)
check('overlay : plus rien quand désactivé (pas de boucle Wait(0))', R.draws == drawsOff)

-- profiling
R.serverSends('qbx_persistence:client:profile', { 'ligne 1', 'ligne 2' })
R.advance(100)
check('profiling : notification staff', R.notifs[#R.notifs].description == 'ligne 1\nligne 2')

-------------------------------------------------------------------------------
-- 8. Aucun thread client permanent au repos
-------------------------------------------------------------------------------
setCache('vehicle', false)
setCache('seat', false)
R.advance(5000)
check('repos : aucun thread client actif', #R.threads == 0, #R.threads)

print(('%d tests client OK, %d échec(s)'):format(passed, failed))
os.exit(failed == 0 and 0 or 1)
