--[[
    Fonctions : exports, menus, panneau staff, spawn staff, politiques, abandon, exclusions
    Exécuté par tools/sim_test.lua, dans l'ordre, sur le MÊME monde simulé que les fichiers
    précédents. Les objets partagés entre fichiers passent par `ctx` (les natifs simulés
    remplacés pour un test sont toujours restaurés à la fin de ce test).
    luacheck: ignore 211 212 213 311 411 412 421 431 432
]]
local ctx = ...
local R = require 'tools.sim.runtime'
local config = require 'config.server'
local check = ctx.check
local Persist = ctx.Persist
local Store = ctx.Store
local someLive = ctx.someLive

-- 16. Exports (on rejoint le véhicule téléporté au test précédent)
R.movePlayer(1, someLive.x + 2.0, someLive.y)
R.advance(10000)
local ex = R.myExports
local isP, pid = ex.IsPersistent(someLive.entity)
check('export IsPersistent', isP == true and pid == someLive.id)
check('export IsPersistent (non persistant)', ex.IsPersistent(123456) == false)
local mine = ex.GetPersistentVehicles(someLive.citizenid)
check('export GetPersistentVehicles', #mine == 1 and mine[1].plate == someLive.plate, #mine)
local fsOk
CreateThread(function() fsOk = ex.ForceSave(someLive.id) end)
R.advance(3000)
check('export ForceSave', fsOk == true)

-- 17. Menu joueur
R.exports.qbx_core = { GetPlayer = function(src) return { PlayerData = { citizenid = someLive.citizenid, source = src } } end,
    GetPlayerByCitizenId = function(cid) return { PlayerData = { citizenid = cid, source = 1 } } end }
local myList
CreateThread(function() myList = R.callbacks['bluff-persist:server:getMyVehicles'](1) end)
R.advance(600)
check('menu joueur : liste de ses véhicules', type(myList) == 'table' and #myList == 1 and myList[1].id == someLive.id)

-- 18. Panneau staff
local listRes
CreateThread(function() listRes = R.callbacks['bluff-persist:server:admin:list'](1, 0) end)
R.advance(600)
check('panneau : liste du chunk', type(listRes) == 'table' and listRes.total > 0 and #listRes.vehicles > 0)
local frOk
CreateThread(function() frOk = R.callbacks['bluff-persist:server:admin:action'](1, someLive.id, 'freeze') end)
R.advance(600)
check('panneau : gel', frOk == true and (someLive.flags & Store.F.FROZEN) ~= 0 and R.entities[someLive.entity].frozen == true)
CreateThread(function() R.callbacks['bluff-persist:server:admin:action'](1, someLive.id, 'unfreeze') end)
R.advance(600)
check('panneau : dégel', (someLive.flags & Store.F.FROZEN) == 0 and R.entities[someLive.entity].frozen == false)
local badAction
CreateThread(function() badAction = R.callbacks['bluff-persist:server:admin:action'](1, someLive.id, 'explode') end)
R.advance(600)
check('panneau : action inconnue refusée', badAction == false)
-- non staff
local oldAce = IsPlayerAceAllowed
IsPlayerAceAllowed = function() return false end
local denied
CreateThread(function() denied = R.callbacks['bluff-persist:server:admin:list'](1, 0) end)
R.advance(600)
check('panneau : refusé sans permission', denied == false)
IsPlayerAceAllowed = oldAce

-- 19. Spawn staff persistant
local spOk, spNet, spId
CreateThread(function()
    spOk, spNet, spId = R.callbacks['bluff-persist:server:admin:spawn'](1, { model = 'sultan', vtype = 'automobile', persistent = true, locked = true })
end)
R.advance(3000)
check('spawn staff persistant', spOk == true and spId and Store.get(spId) ~= nil and (Store.get(spId).flags & Store.F.STAFF) ~= 0, spNet)
local badSpawn
CreateThread(function() badSpawn = R.callbacks['bluff-persist:server:admin:spawn'](1, { model = "x'; DROP TABLE" }) end)
R.advance(600)
check('spawn staff : modèle invalide refusé', badSpawn == false)

-- 20. Politique « détruit » : confirmée par l'état serveur
local wreck
for _, rec in pairs(Store.records) do if rec.spawnState == 'live' and rec.vehicleId and rec ~= someLive then wreck = rec break end end
local we = R.entities[wreck.entity]
R.movePlayer(1, wreck.x + 2.0, wreck.y)
R.advance(3000)
-- le client prétend « détruit » mais le serveur voit un moteur intact : ignoré
R.clientSends(1, 'bluff-persist:server:snapshot', we.netId, 'damage', { props = { plate = we.plate, model = we.model }, extra = { destroyed = true } })
R.advance(config.Policies.delay * 1000 + 2000)
check('détruit : non confirmé par le serveur → ignoré', Store.get(wreck.id) ~= nil)
we.engine = -4000.0
R.advance(3000)
local notifBefore = 0
for _, ev in ipairs(R.clientEvents) do if ev.name == 'ox_lib:notify' then notifBefore = notifBefore + 1 end end
R.clientSends(1, 'bluff-persist:server:snapshot', we.netId, 'damage', { props = { plate = we.plate, model = we.model, color1 = 3 }, extra = { destroyed = true } })
R.advance(config.Policies.delay * 1000 + 2000)
local notifAfter = 0
for _, ev in ipairs(R.clientEvents) do if ev.name == 'ox_lib:notify' then notifAfter = notifAfter + 1 end end
-- défaut 'keep' : l'épave reste telle quelle (ni fourrière ni réparation)
check('détruit (keep) : véhicule conservé', Store.get(wreck.id) ~= nil and DoesEntityExist(wreck.entity))
check('détruit (keep) : marqué détruit', (wreck.flags & Store.F.DESTROYED) ~= 0, wreck.flags)
check('détruit (keep) : aucune notification', notifAfter == notifBefore)
check('détruit (keep) : moteur laissé à son état d\'épave', we.engine == -4000.0, we.engine)
-- réparé (mécano / /fix) : plus marqué détruit
we.engine = 1000.0
R.advance(3000)
R.clientSends(1, 'bluff-persist:server:snapshot', we.netId, 'damage',
    { props = { plate = we.plate, model = we.model, color1 = 4 }, extra = { destroyed = false } })
R.advance(600)
check('détruit (keep) : marque retirée après réparation', (wreck.flags & Store.F.DESTROYED) == 0, wreck.flags)

-- politique « fourrière » (réglable) : toujours fonctionnelle
local destroyedDefault = config.Policies.destroyed
config.Policies.destroyed = 'impound'
we.engine = -4000.0
R.advance(3000)
R.clientSends(1, 'bluff-persist:server:snapshot', we.netId, 'damage',
    { props = { plate = we.plate, model = we.model, color1 = 5 }, extra = { destroyed = true } })
R.advance(config.Policies.delay * 1000 + 2000)
notifAfter = 0
for _, ev in ipairs(R.clientEvents) do if ev.name == 'ox_lib:notify' then notifAfter = notifAfter + 1 end end
check('détruit (impound) : fourrière après le délai', Store.get(wreck.id) == nil)
check('détruit (impound) : entité supprimée', R.entities[wreck.entity or -1] == nil)
check('détruit (impound) : propriétaire notifié', notifAfter > notifBefore)
config.Policies.destroyed = destroyedDefault

-- 20 bis. Notifications serveur : bandeau bluff-ui quand la ressource tourne, sinon ox_lib
do
    local Bridge = require 'bridge.server'
    local function lastEvent()
        local ev = R.clientEvents[#R.clientEvents]
        return ev and ev.name, ev and ev.args
    end
    R.resourceStates['bluff-ui'] = 'started'
    Bridge.notify.send(1, 'msg', 'success')
    local name, args = lastEvent()
    check('notify bluff-ui : event bluff-ui:notifier', name == 'bluff-ui:notifier', name)
    check('notify bluff-ui : type converti', args and type(args[1]) == 'table' and args[1].type == 'succes'
        and args[1].message == 'msg')
    R.resourceStates['bluff-ui'] = nil
    Bridge.notify.send(1, 'msg2', 'error')
    name = lastEvent()
    check('notify bluff-ui arrêtée : repli ox_lib:notify', name == 'ox_lib:notify', name)
end

-- 21. Abandon
local Policies = require 'server.policies'
local old
for _, rec in pairs(Store.records) do if rec.spawnState == 'data' and rec.vehicleId then old = rec break end end
old.lastInteraction = os.time() - 8 * 86400
local recent
for _, rec in pairs(Store.records) do if rec.spawnState == 'data' and rec.vehicleId and rec ~= old then recent = rec break end end
local nAb
CreateThread(function() nAb = Policies.checkAbandoned() end)
R.advance(math.ceil(Store.maxId / 40) * 100 + 1000) -- parcours étalé (40 ids / 100 ms)
check('abandon : véhicule ancien envoyé en fourrière', Store.get(old.id) == nil and nAb >= 1, nAb)
check('abandon : véhicule récent conservé', Store.get(recent.id) ~= nil)

-- 22. Pas de dérive de la déformation après respawn
local dr
for _, rec in pairs(Store.records) do if rec.vehicleId then dr = rec break end end
R.movePlayer(1, dr.x + 2.0, dr.y)
R.advance(15000)
local de = R.entities[dr.entity]
-- simule un véhicule respawné (props + déformation appliquées)
dr.deformPristine = true
R.clientSends(1, 'bluff-persist:server:snapshot', de.netId, 'exit',
    { props = { plate = de.plate, model = de.model }, deform = '5,7,3|2:0.3:0:0' })
R.advance(600)
check('respawn : déformation ré-appliquée non ré-échantillonnée', (Store.getHeavy(dr.id).deform or '') ~= '5,7,3|2:0.3:0:0')
R.advance(10000)
R.clientSends(1, 'bluff-persist:server:snapshot', de.netId, 'damage',
    { props = { plate = de.plate, model = de.model }, deform = '5,7,3|2:0.3:0:0' })
R.advance(600)
check('respawn : nouveaux dégâts pris en compte', (Store.getHeavy(dr.id).deform or ''):find('2:0.3:0:0', 1, true) ~= nil,
    Store.getHeavy(dr.id).deform)
-- réapplication plus faible puis nouveau choc ailleurs : le point 2 garde 0.3, le point 9 s'ajoute
R.advance(3000)
R.clientSends(1, 'bluff-persist:server:snapshot', de.netId, 'damage',
    { props = { plate = de.plate, model = de.model, color1 = 6 }, deform = '5,7,3|2:0.1:0:0;9:0:0.2:0' })
R.advance(600)
local merged = Store.getHeavy(dr.id).deform or ''
check('déformation : une mesure plus faible ne réduit pas l\'enregistrée', merged:find('2:0.3:0:0', 1, true) ~= nil, merged)
check('déformation : nouveaux points ajoutés', merged:find('9:0:0.2:0', 1, true) ~= nil, merged)
-- carrosserie réparée (mesure « intacte ») : déformation effacée
R.advance(3000)
R.clientSends(1, 'bluff-persist:server:snapshot', de.netId, 'damage',
    { props = { plate = de.plate, model = de.model, color1 = 7 }, deform = false })
R.advance(600)
check('déformation : effacée après réparation', Store.getHeavy(dr.id).deform == nil, Store.getHeavy(dr.id).deform)

-- 23. Exclusions (shells / intérieurs)
local Exclusions = require 'server.exclusions'
check('exclusion : bucket listé', Exclusions.check(0, 0, 30, 77) == 'bucket:77')
check('exclusion : plage de buckets', Exclusions.check(0, 0, 30, 5500) == 'bucket:5500')
check('exclusion : altitude', Exclusions.check(0, 0, 1500, 0) == 'ciel')
check('exclusion : boîte', Exclusions.check(4050, 4050, 30, 0) == 'boite')
check('exclusion : sphère limitée à un bucket', Exclusions.check(6005, 6000, 30, 9) == 'sphere_b9' and Exclusions.check(6005, 6000, 30, 0) == nil)
check('exclusion : hors zone', Exclusions.check(100, 100, 30, 0) == nil and Exclusions.check(100, 100, 30, 76) == nil)
check('exclusion : purge au démarrage', Store.get(401) == nil and Store.getByPlate('SIMSKY') == nil)

-- /persist / SetPersistent refusé dans une zone exclue
local skyVeh = CreateVehicleServerSetter(GetHashKey('sultan'), 'automobile', 300.0, 300.0, 1500.0, 0.0)
SetVehicleNumberPlateText(skyVeh, 'SKY00001')
local exOk, exErr
CreateThread(function() exOk, exErr = Persist.register(skyVeh, {}) end)
R.advance(600)
check('exclusion : enregistrement refusé', exOk == false and exErr == 'excluded_zone', exErr)
DeleteEntity(skyVeh)

-- auto-persistance : refusée dans la zone, acceptée hors zone (témoin)
R.plateToVehicleId['SHELL01'] = 9001
R.plateToVehicleId['OUTSIDE1'] = 9002
R.movePlayer(1, 4050.0, 4050.0)
R.advance(2000)
local shellVeh = CreateVehicleServerSetter(GetHashKey('sultan'), 'automobile', 4052.0, 4050.0, 30.0, 0.0)
SetVehicleNumberPlateText(shellVeh, 'SHELL01')
R.clientSends(1, 'bluff-persist:server:candidate', R.entities[shellVeh].netId)
R.advance(500)
check('exclusion : pas d\'auto-persistance dans un shell', Store.getByPlate('SHELL01') == nil)
R.movePlayer(1, 3000.0, 3000.0)
R.advance(2000)
local outVeh = CreateVehicleServerSetter(GetHashKey('sultan'), 'automobile', 3002.0, 3000.0, 30.0, 0.0)
SetVehicleNumberPlateText(outVeh, 'OUTSIDE1')
R.clientSends(1, 'bluff-persist:server:candidate', R.entities[outVeh].netId)
R.advance(500)
local outRec = Store.getByPlate('OUTSIDE1')
check('exclusion : témoin hors zone persistant', outRec ~= nil)

-- véhicule persistant conduit dans un shell : persistance retirée, entité conservée
R.entities[outVeh].x, R.entities[outVeh].y = 4060.0, 4060.0
R.movePlayer(1, 4058.0, 4060.0)
R.advance(4000) -- le tick est étalé sur l'intervalle
check('exclusion : persistance retirée en entrant dans la zone', Store.get(outRec.id) == nil)
check('exclusion : entité conservée', DoesEntityExist(outVeh) and Entity(outVeh).state.persistentId == nil)

-- véhicule persistant passé dans un bucket exclu (téléporté dans un shell instancié)
local bRec
R.movePlayer(1, 120.0, 120.0)
R.advance(15000)
for _, rec in pairs(Store.records) do if rec.spawnState == 'live' then bRec = rec break end end
local bEnt = bRec.entity
SetEntityRoutingBucket(bEnt, 77)
-- bucket changé sans déplacement : relu une lecture froide sur 4
R.advance(4 * config.Streaming.coldPollEvery * config.Streaming.tickInterval + 2000)
check('exclusion : bucket exclu → persistance retirée', Store.get(bRec.id) == nil and DoesEntityExist(bEnt))

-- partagé avec les fichiers suivants
ctx.Persist = Persist
ctx.Policies = Policies
ctx.Store = Store
ctx.someLive = someLive
