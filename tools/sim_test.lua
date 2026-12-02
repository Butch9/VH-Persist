--[[
    Tests de scénario sur runtime simulé : lua5.4 tools/sim_test.lua (depuis la racine).
    luacheck: ignore 111 112 113 121 122
]]
local R = require 'tools.sim.runtime'
local config = require 'config.server'
config.Debug = false
config.Logs.console = false
config.Streaming.maxPerPlayer = 80
config.Streaming.maxSpawned = 350
-- file des snapshots modifiés accélérée pour des tests rapides (cadence réelle testée au §24)
config.Save.fullIngestPerSecond = 20
config.Policies.waterZones = { { name = 'lac', center = { x = 7000.0, y = 7000.0, z = 25.0 }, radius = 50.0, maxZ = 30.0 } }
config.Exclusions = {
    buckets = { 77 },
    bucketRanges = { { 5000, 5999 } },
    zones = {
        { name = 'ciel', minZ = 1000.0 },
        { name = 'boite', min = { x = 4000.0, y = 4000.0, z = 0.0 }, max = { x = 4100.0, y = 4100.0, z = 100.0 } },
        { name = 'sphere_b9', center = { x = 6000.0, y = 6000.0, z = 30.0 }, radius = 20.0, bucket = 9 },
    },
}

local passed, failed = 0, 0
local function check(name, cond, extra)
    if cond then passed = passed + 1
    else failed = failed + 1 print('ÉCHEC : ' .. name .. (extra and (' — ' .. tostring(extra)) or '')) end
end

-- État garage simulé : par défaut tout véhicule joueur est « sorti » (0)
local garageState = {}
R.sqlSingle = function(q, params)
    if q:find('AS state, ') and q:find('WHERE') and not q:find('AS id') then
        local s = garageState[params[1]]
        if s == 'deleted' then return nil end
        return { state = s or 0, citizenid = 'CIT' .. params[1] }
    end
    if q:find('AS id, ') then -- lookupByPlate
        local plate = params[1]
        local vid = R.plateToVehicleId and R.plateToVehicleId[plate]
        if vid then return { id = vid, citizenid = 'CIT' .. vid, state = garageState[vid] or 0, model = 'sultan' } end
        return nil
    end
    return nil
end

-- Clients simulés : acquittent l'application, répondent aux demandes de snapshot
R.clientHandlers = {
    ['qbx_persistence:client:apply'] = function(target, netId, token)
        R.clientSends(target, 'qbx_persistence:server:applied', netId, token, nil)
    end,
    ['qbx_persistence:client:requestSnapshot'] = function(target, netId, reqId)
        local h = NetworkGetEntityFromNetworkId(netId)
        local e = R.entities[h]
        if not e then return end
        R.clientSends(target, 'qbx_persistence:server:snapshot', netId, 'request',
            { props = { plate = e.plate, model = e.model, bodyHealth = 1000.0 }, extra = { engineOn = false } }, reqId)
    end,
}

-- 400 véhicules dans le chunk (0,0) : grille 20 x 20 espacée de 12 m
R.plateToVehicleId = {}
for i = 1, 400 do
    local gx, gy = (i - 1) % 20, (i - 1) // 20
    local owned = i % 2 == 0
    local plate = ('SIM%05d'):format(i)
    R.db.rows[#R.db.rows + 1] = {
        id = i, vehicle_id = owned and (1000 + i) or nil, citizenid = owned and ('CIT' .. (1000 + i)) or nil,
        plate = plate, model = 'sultan', model_hash = GetHashKey('sultan'), vtype = 'automobile',
        x = 5.0 + gx * 12.0, y = 5.0 + gy * 12.0, z = 30.0, heading = 90.0,
        chunk_x = 0, chunk_y = 0, bucket = 0, flags = owned and 0 or 16, props_hash = 777, last_interaction = os.time(),
    }
    if owned then R.plateToVehicleId[plate] = 1000 + i end
end
-- un véhicule enregistré dans une zone désormais exclue (shell dans le ciel) : retiré au démarrage
R.db.rows[#R.db.rows + 1] = {
    id = 401, vehicle_id = nil, citizenid = nil, plate = 'SIMSKY', model = 'sultan', model_hash = GetHashKey('sultan'),
    vtype = 'automobile', x = 50.0, y = 50.0, z = 1500.0, heading = 0.0, chunk_x = 0, chunk_y = 0, bucket = 0,
    flags = 16, props_hash = 777, last_interaction = os.time(),
}
R.setNextId(500)

-- Boot
require 'server.main'
local Store = require 'server.store'
local Streamer = require 'server.streamer'
local Persist = require 'server.persist'

-- getStatesForPersisted (query multi-lignes) : on renvoie les véhicules joueurs « sortis »
local origQuery = MySQL.query.await
MySQL.query.await = function(q, p)
    if q:find('INNER JOIN persist_vehicles') then
        local rows = {}
        for _, r in ipairs(R.db.rows) do
            if r.vehicle_id then rows[#rows + 1] = { id = r.vehicle_id, state = 0, citizenid = r.citizenid } end
        end
        return rows
    end
    return origQuery(q, p)
end

-- 0. Avant la fin du démarrage : tous les points d'entrée refusent le travail
local Diagnostics = require 'server.diagnostics'
do
    R.addPlayer(50, 9000.0, 9000.0)
    local pre = CreateVehicleServerSetter(GetHashKey('sultan'), 'automobile', 9001.0, 9000.0, 30.0, 0.0)
    SetVehicleNumberPlateText(pre, 'SIM00001') -- plaque d'un véhicule persistant en base
    R.entities[pre].driver = R.players[50].ped
    local inserts0 = R.db.inserts
    R.clientSends(50, 'qbx_persistence:server:candidate', R.entities[pre].netId)
    R.clientSends(50, 'qbx_persistence:server:snapshot', R.entities[pre].netId, 'exit', { props = {} })
    R.clientSends(50, 'qbx_persistence:server:applied', R.entities[pre].netId, 1, nil)
    local okExp, errExp
    CreateThread(function() okExp, errExp = R.myExports.SetPersistent(pre, true) end)
    local myList, staffList
    CreateThread(function() myList = R.callbacks['qbx_persistence:server:getMyVehicles'](50) end)
    CreateThread(function() staffList = R.callbacks['qbx_persistence:server:admin:list'](50, 0) end)
    R.advance(1000)
    check('avant démarrage : export SetPersistent refusé', okExp == false and errExp == 'not_ready', errExp)
    check('avant démarrage : aucune insertion en base', R.db.inserts == inserts0)
    check('avant démarrage : callbacks refusés', myList == false and staffList == false)
    check('avant démarrage : ForceSave refusé', R.myExports.ForceSave(1) == false)
    check('avant démarrage : statut « non prêt »', R.myExports.GetStatus().ready == false)
    DeleteEntity(pre)
    R.removePlayer(50)
end

R.readyFn()
R.advance(500)
check('autodiagnostic : sain après le démarrage', select(2, Diagnostics.run()) == 0, table.concat(Diagnostics.run(), ' | '))
check('boot : 400 véhicules chargés', Store.count == 400, Store.count)
check('boot : aucune entité sans joueur', Store.liveCount == 0)

local function vehicleEntities()
    local n = 0
    for _, e in pairs(R.entities) do if e.kind == 'vehicle' then n = n + 1 end end
    return n
end

local function countState(state)
    local n = 0
    for _, rec in pairs(Store.records) do if rec.spawnState == state then n = n + 1 end end
    return n
end

-- 1. Un joueur arrive au milieu du parking
R.addPlayer(1, 120.0, 120.0)
R.advance(1700)
check('montée progressive (budget par passage)', Store.liveCount > 0 and Store.liveCount < 80, Store.liveCount)
R.advance(15000)
check('plafond par joueur respecté', Store.liveCount == 80, Store.liveCount)
check('toutes les entités en jeu sont appliquées', countState('live') == 80, countState('live'))
check('entités = records en jeu', vehicleEntities() == 80, vehicleEntities())

-- les plus proches d'abord
local maxLive, minData = 0, math.huge
for _, rec in pairs(Store.records) do
    local d = math.sqrt((rec.x - 120) ^ 2 + (rec.y - 120) ^ 2)
    if rec.spawnState == 'live' then maxLive = math.max(maxLive, d)
    elseif rec.spawnState == 'data' and d <= config.Streaming.spawnRadius then minData = math.min(minData, d) end
end
check('priorité au plus proche', maxLive <= minData + 0.01, ('%.1f vs %.1f'):format(maxLive, minData))

-- pas de doublon de plaque
local plates, dup = {}, false
for _, e in pairs(R.entities) do
    if e.kind == 'vehicle' then
        if plates[e.plate] then dup = true end
        plates[e.plate] = true
    end
end
check('aucun doublon de plaque', not dup)
check('orphan mode KeepEntity', (function()
    for _, e in pairs(R.entities) do if e.kind == 'vehicle' and e.orphan ~= 2 then return false end end
    return true
end)())
check('dégel après application', (function()
    for _, e in pairs(R.entities) do if e.kind == 'vehicle' and e.frozen then return false end end
    return true
end)())

-- 2. Hystérésis : un véhicule à ~170 m reste en jeu
local probe
for _, rec in pairs(Store.records) do if rec.spawnState == 'live' then probe = rec break end end
R.movePlayer(1, probe.x + 170.0, probe.y)
R.advance(5000)
check('hystérésis : pas de despawn entre spawn et despawn radius', probe.spawnState == 'live', probe.spawnState)

-- 3. Départ du joueur : tout disparaît, positions sauvegardées
local SnapshotsEarly = require 'server.snapshots'
-- véhicules restés garés (jamais utilisés depuis leur dernier snapshot) : aucune demande au client
local requestsBefore = 0
for _, ev in ipairs(R.clientEvents) do if ev.name == 'qbx_persistence:client:requestSnapshot' then requestsBefore = requestsBefore + 1 end end
-- un véhicule « utilisé » (déplacé depuis son dernier snapshot) : snapshot final demandé
local usedRec
for _, rec in pairs(Store.records) do if rec.spawnState == 'live' and rec.x < 100 then usedRec = rec break end end
usedRec.activeSinceSnap = true
local snapsBeforeDespawn = SnapshotsEarly.stats.snapshots
-- le propriétaire réseau simulé (joueur le plus proche dans 424 m) reste joignable pendant le despawn
R.movePlayer(1, 380.0, 120.0)
-- véhicules garés encore dans un chunk proche : ré-examinés à leur tranche (≤ coldPollEvery ticks)
R.advance(config.Streaming.coldPollEvery * config.Streaming.tickInterval + 6000)
local requestsAfter = 0
for _, ev in ipairs(R.clientEvents) do if ev.name == 'qbx_persistence:client:requestSnapshot' then requestsAfter = requestsAfter + 1 end end
check('despawn : snapshot final reçu pour un véhicule utilisé', SnapshotsEarly.stats.snapshots > snapsBeforeDespawn,
    SnapshotsEarly.stats.snapshots - snapsBeforeDespawn)
check('despawn : aucune demande pour les véhicules restés garés', requestsAfter - requestsBefore == 1, requestsAfter - requestsBefore)
check('despawn : véhicule utilisé bien despawné', usedRec.spawnState == 'data')
R.movePlayer(1, 5000.0, 5000.0)
R.advance(10000)
check('despawn par éloignement', Store.liveCount == 0 and vehicleEntities() == 0, Store.liveCount)
check('aucun record bloqué', countState('data') == 400, countState('data'))

-- 4. Retour : réapparition
R.movePlayer(1, 120.0, 120.0)
R.advance(20000)
check('réapparition au retour', Store.liveCount == 80, Store.liveCount)

-- 5. Plafond global avec plusieurs joueurs
config.Streaming.maxSpawned = 100
R.addPlayer(2, 60.0, 200.0)
R.addPlayer(3, 200.0, 60.0)
R.advance(30000)
check('plafond global respecté', Store.liveCount <= 100, Store.liveCount)
config.Streaming.maxSpawned = 350
R.removePlayer(2)
R.removePlayer(3)

-- 6. Suppression externe d'un véhicule « sorti » → réapparition
-- (plafond par joueur relevé : des véhicules spawnés pour les joueurs 2 et 3 sont restés
-- dans le rayon de despawn du joueur 1, le plafond l'empêcherait sinon de réapparaître)
config.Streaming.maxPerPlayer = 200
R.advance(10000)
local victim, best = nil, math.huge
for _, rec in pairs(Store.records) do
    local d = (rec.x - 120) ^ 2 + (rec.y - 120) ^ 2
    if rec.spawnState == 'live' and rec.vehicleId and d < best then victim, best = rec, d end
end
local victimId = victim.id
DeleteEntity(victim.entity)
check('suppression externe : mise en attente', victim.spawnState == 'hold', victim.spawnState)
R.advance(12000)
check('suppression externe : réapparition', Store.get(victimId) and Store.get(victimId).spawnState == 'live',
    Store.get(victimId) and Store.get(victimId).spawnState)

-- 7. Rangement au garage → persistance retirée
victim = Store.get(victimId)
garageState[victim.vehicleId] = 1
DeleteEntity(victim.entity)
R.advance(5000)
check('rangement garage : persistance retirée', Store.get(victimId) == nil)

-- 8. Anti-dupe : le véhicule « en données » est déjà en jeu (sorti du garage ailleurs)
local target
for _, rec in pairs(Store.records) do
    if rec.spawnState == 'data' and rec.vehicleId then target = rec break end
end
local targetPlate, targetId = target.plate, target.id
-- copie SANS preuve d'origine (pas créée par le garage) : rien n'est transféré ni supprimé, pas de doublon
local ext = CreateVehicleServerSetter(GetHashKey('sultan'), 'automobile', 3000.0, 3000.0, 30.0, 0.0)
SetVehicleNumberPlateText(ext, targetPlate)
R.movePlayer(1, target.x, target.y)
R.advance(20000)
check('anti-dupe : copie non prouvée → persistance conservée', Store.get(targetId) ~= nil and Store.getByEntity(ext) == nil)
local copies = 0
for _, e in pairs(R.entities) do if e.kind == 'vehicle' and e.plate == targetPlate then copies = copies + 1 end end
check('anti-dupe : copie non prouvée → pas de second spawn', copies == 1 and DoesEntityExist(ext), copies)
-- même copie, créée par le garage pour CE véhicule (statebag serveur vehicleid) : transfert
Entity(ext).state:set('vehicleid', target.vehicleId, false)
R.advance(65000)
local now = Store.getByPlate(targetPlate)
check('anti-dupe : ancien record remplacé', Store.get(targetId) == nil)
check('anti-dupe : persistance transférée à l\'entité vivante', now and now.entity == ext, now and now.entity)
local count = 0
for _, e in pairs(R.entities) do if e.kind == 'vehicle' and e.plate == targetPlate then count = count + 1 end end
check('anti-dupe : une seule entité avec cette plaque', count == 1, count)

-- 9. Doublon d'un véhicule persistant EN JEU (filet de sécurité périodique) : le véhicule
--    persistant n'est JAMAIS remplacé (même par une copie créée par le serveur), la copie est supprimée
local liveRec
for _, rec in pairs(Store.records) do if rec.spawnState == 'live' and rec.vehicleId then liveRec = rec break end end
local livePlate, oldEntity = liveRec.plate, liveRec.entity
local clone = CreateVehicleServerSetter(GetHashKey('sultan'), 'automobile', liveRec.x + 3.0, liveRec.y, 30.0, 0.0)
SetVehicleNumberPlateText(clone, livePlate)
Entity(clone).state:set('vehicleid', liveRec.vehicleId, false) -- même avec une « preuve » d'origine
R.advance(20000)
local after = Store.getByPlate(livePlate)
check('doublon en jeu : véhicule persistant conservé', DoesEntityExist(oldEntity) and after and after.entity == oldEntity)
check('doublon en jeu : copie supprimée', not DoesEntityExist(clone))

-- 10. Plaque clonée sur un autre modèle : refus
local fake = CreateVehicleServerSetter(GetHashKey('adder'), 'automobile', 0.0, 0.0, 30.0, 0.0)
SetVehicleNumberPlateText(fake, livePlate)
local okFake, errFake
CreateThread(function() okFake, errFake = Persist.register(fake, { trusted = true }) end)
R.advance(600)
check('plaque clonée sur autre modèle refusée', okFake == false and errFake == 'model_mismatch', errFake)
DeleteEntity(fake)

-- 11. Write-behind : flush par lots, delta, reprise après échec
local Saver = require 'server.saver'
local Snapshots = require 'server.snapshots'
R.advance(31000) -- un flush complet
check('flush : plus rien de sale après un flush', Saver.dirtyCount == 0, Saver.dirtyCount)
local someLive
for _, rec in pairs(Store.records) do if rec.spawnState == 'live' and rec.vehicleId then someLive = rec break end end
local snapBefore = Snapshots.stats.snapshots
local e = R.entities[someLive.entity]
local function sendSnap(props)
    R.clientSends(1, 'qbx_persistence:server:snapshot', e.netId, 'exit',
        { props = props, extra = { engineOn = false } })
end
local function playerAt(x, y) R.movePlayer(1, x, y) end
playerAt(someLive.x + 2.0, someLive.y)
R.advance(2000)
sendSnap({ plate = e.plate, model = e.model, color1 = 5 })
R.advance(600)
check('snapshot reçu', Snapshots.stats.snapshots == snapBefore + 1, Snapshots.stats.snapshots)
check('snapshot modifié → record sale (PROPS)', (someLive.dirty & Store.D.PROPS) ~= 0, someLive.dirty)
R.advance(31000)
check('flush → record propre', someLive.dirty == 0 and Saver.dirtyCount == 0, someLive.dirty)
check('flush groupé en transaction', (R.db.lastTransactionSize or 0) >= 2, R.db.lastTransactionSize)
sendSnap({ model = e.model, color1 = 5, plate = e.plate })
R.advance(600)
-- (META reste marqué : une sortie de véhicule met à jour last_interaction)
check('snapshot identique (ordre des clés différent) → props non réécrites', someLive.dirty & Store.D.PROPS == 0, someLive.dirty)

-- même contenu renvoyé : chemin rapide (ni assainissement ni sérialisation)
local fastBefore = Snapshots.stats.fastPath
sendSnap({ model = e.model, color1 = 5, plate = e.plate })
R.advance(600)
check('empreinte : snapshot identique traité par le chemin rapide', Snapshots.stats.fastPath == fastBefore + 1, Snapshots.stats.fastPath - fastBefore)

-- plaque incohérente : rejet
local snaps = Snapshots.stats.snapshots
sendSnap({ plate = 'FAUSSE', model = e.model })
R.advance(600)
check('snapshot avec plaque incohérente rejeté', Snapshots.stats.snapshots == snaps)

-- échec de transaction : les bits sont conservés
R.failTransactions = true
sendSnap({ plate = e.plate, model = e.model, color1 = 9 })
R.advance(31000)
check('échec du flush : changements conservés', (someLive.dirty & Store.D.PROPS) ~= 0 and Saver.stats.failures > 0)
R.failTransactions = false
R.advance(31000)
check('flush suivant : changements écrits', someLive.dirty == 0)

-- 12. Véhicule poussé sans conducteur → snapshot quand il s'immobilise
local snaps2 = Snapshots.stats.snapshots
e.x = e.x + 4.0
-- véhicule garé (« froid ») : position relue au plus tard après coldPollEvery ticks
R.advance(config.Streaming.coldPollEvery * config.Streaming.tickInterval + 4000)
check('poussé puis immobile → snapshot demandé', Snapshots.stats.snapshots > snaps2, Snapshots.stats.snapshots - snaps2)
check('position mise à jour', math.abs(someLive.x - e.x) < 0.01)

-- 13. Un client non propriétaire et non conducteur ne peut pas envoyer de snapshot
R.addPlayer(9, someLive.x + 10.0, someLive.y) -- le joueur 1 (à 2 m) reste propriétaire réseau
local snaps3 = Snapshots.stats.snapshots
R.clientSends(9, 'qbx_persistence:server:snapshot', e.netId, 'exit', { props = { plate = e.plate, model = e.model, color1 = 1 } })
R.advance(600)
check('snapshot d\'un non-propriétaire refusé', Snapshots.stats.snapshots == snaps3)
R.removePlayer(9)

-- 14. Déformation : validation et stockage séparé
local Security = require 'server.security'
check('déformation valide normalisée', Security.sanitizeDeform('5,7,3|12:0.1:-0.2:0;3:0.05:0:0') == '5,7,3|3:0.05:0:0;12:0.1:-0.2:0')
check('déformation : index hors grille rejeté', Security.sanitizeDeform('5,7,3|500:0.1:0:0') == nil)
check('déformation : valeur aberrante rejetée', Security.sanitizeDeform('5,7,3|1:9:0:0') == nil)
check('déformation : index en double rejeté', Security.sanitizeDeform('5,7,3|1:0.1:0:0;1:0.2:0:0') == nil)
check('déformation : grille absurde rejetée', Security.sanitizeDeform('99,7,3|1:0.1:0:0') == nil)
check('déformation : injection rejetée', Security.sanitizeDeform("5,7,3|1:0.1:0:0'); DROP TABLE x;--") == nil)
check('déformation : trop longue rejetée', Security.sanitizeDeform('5,7,3|' .. ('1:0.1:0:0;'):rep(1000)) == nil)
check('déformation : false = intacte', Security.sanitizeDeform(false) == false)

R.movePlayer(1, someLive.x + 2.0, someLive.y)
R.advance(2000)
R.clientSends(1, 'qbx_persistence:server:snapshot', e.netId, 'damage',
    { props = { plate = e.plate, model = e.model, color1 = 9 }, deform = '5,7,3|4:0.2:0:-0.1' })
R.advance(600)
check('déformation : stockée et marquée', (someLive.dirty & Store.D.DEFORM) ~= 0 and (someLive.flags & Store.F.DEFORMED) ~= 0)
check('déformation : en cache lourd', Store.getHeavy(someLive.id).deform == '5,7,3|4:0.2:0:-0.1')
R.advance(31000)
local before = R.db.transactions
R.clientSends(1, 'qbx_persistence:server:snapshot', e.netId, 'damage',
    { props = { plate = e.plate, model = e.model, color1 = 9 }, deform = '5,7,3|4:0.2:0:-0.1' })
R.advance(600)
check('déformation identique : rien à écrire', (someLive.dirty & Store.D.DEFORM) == 0)
R.clientSends(1, 'qbx_persistence:server:snapshot', e.netId, 'damage',
    { props = { plate = e.plate, model = e.model, color1 = 9 }, deform = false })
R.advance(600)
check('réparation : déformation supprimée', (someLive.dirty & Store.D.DEFORM) ~= 0 and (someLive.flags & Store.F.DEFORMED) == 0
    and Store.getHeavy(someLive.id).deform == nil)
R.advance(31000)
check('réparation : flush effectué', R.db.transactions > before and someLive.dirty == 0)

-- 15. Sécurité
R.advance(31000)
local function snapCount() return Snapshots.stats.snapshots end
-- props invalides
local c0 = snapCount()
R.clientSends(1, 'qbx_persistence:server:snapshot', e.netId, 'exit', { props = { plate = e.plate, model = e.model, modEngine = 999 } })
R.advance(600)
check('props : index de mod hors bornes rejeté', snapCount() == c0)
R.clientSends(1, 'qbx_persistence:server:snapshot', e.netId, 'exit', { props = { plate = e.plate, model = e.model, bodyHealth = 99999 } })
R.advance(600)
check('props : santé hors bornes rejetée', snapCount() == c0)
R.clientSends(1, 'qbx_persistence:server:snapshot', e.netId, 'exit', { props = { plate = e.plate, model = e.model, color1 = { 1, 2 } } })
R.advance(600)
check('props : couleur mal formée rejetée', snapCount() == c0)
-- clés inconnues : scalaire conservé, table ignorée
R.advance(10000)
R.clientSends(1, 'qbx_persistence:server:snapshot', e.netId, 'exit',
    { props = { plate = e.plate, model = e.model, futureKey = 3, evil = { nested = ('x'):rep(100) }, bodyHealth = 1000.0004 } })
R.advance(600)
local heavy = Store.getHeavy(someLive.id)
check('props : clé inconnue scalaire conservée, table ignorée', heavy.props:find('"futureKey":3', 1, true) ~= nil and heavy.props:find('evil', 1, true) == nil, heavy.props)
check('props : santé bornée à 1000', heavy.props:find('"bodyHealth":1000', 1, true) ~= nil)
-- taille max
R.advance(10000)
local big = { plate = e.plate, model = e.model }
for i = 1, 190 do big['k' .. i] = ('y'):rep(30) end
local c1 = snapCount()
local oldMax = config.Security.maxPropsSize
config.Security.maxPropsSize = 2000 -- les bornes de l'assainissement empêchent déjà d'atteindre 16 Ko
R.clientSends(1, 'qbx_persistence:server:snapshot', e.netId, 'exit', { props = big })
R.advance(600)
config.Security.maxPropsSize = oldMax
check('props : JSON trop gros rejeté', snapCount() == c1)
-- réponse « request » sans demande en attente
R.advance(10000)
local c2 = snapCount()
R.clientSends(1, 'qbx_persistence:server:snapshot', e.netId, 'request', { props = { plate = e.plate, model = e.model } }, 424242)
R.advance(600)
check('snapshot « request » non sollicité ignoré', snapCount() == c2)
-- rate limit : 30 snapshots d'affilée
R.advance(20000)
local c3 = snapCount()
local rl0 = require('server.security').stats.rateLimited
for _ = 1, 30 do
    R.clientSends(1, 'qbx_persistence:server:snapshot', e.netId, 'damage', { props = { plate = e.plate, model = e.model } })
end
R.advance(600)
local accepted = snapCount() - c3
local Sec = require 'server.security'
-- 30 envoyés : ~8 passent le rate limit (réserve), et la file fusionne les snapshots du même véhicule
check('rate limit : rafale plafonnée', accepted >= 1 and accepted <= 9, accepted)
local limited = Sec.stats.rateLimited - rl0
check('rate limit : ~22 envois sur 30 refusés', limited >= 20 and limited <= 24, limited)
-- netId invalide / type incorrect
R.clientSends(1, 'qbx_persistence:server:snapshot', 'abc', 'exit', {})
R.clientSends(1, 'qbx_persistence:server:applied', 99999999, 1, nil)
R.advance(600)
check('entrées mal typées ignorées sans erreur', true)
-- téléportation
local logsBefore = #R.logs
e.x = e.x + 1000.0
R.advance(config.Streaming.coldPollEvery * config.Streaming.tickInterval + 2000)
local found = false
for i = logsBefore + 1, #R.logs do if R.logs[i]:find('téléporté', 1, true) then found = true end end
check('téléportation détectée et loguée', found)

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
CreateThread(function() myList = R.callbacks['qbx_persistence:server:getMyVehicles'](1) end)
R.advance(600)
check('menu joueur : liste de ses véhicules', type(myList) == 'table' and #myList == 1 and myList[1].id == someLive.id)

-- 18. Panneau staff
local listRes
CreateThread(function() listRes = R.callbacks['qbx_persistence:server:admin:list'](1, 0) end)
R.advance(600)
check('panneau : liste du chunk', type(listRes) == 'table' and listRes.total > 0 and #listRes.vehicles > 0)
local frOk
CreateThread(function() frOk = R.callbacks['qbx_persistence:server:admin:action'](1, someLive.id, 'freeze') end)
R.advance(600)
check('panneau : gel', frOk == true and (someLive.flags & Store.F.FROZEN) ~= 0 and R.entities[someLive.entity].frozen == true)
CreateThread(function() R.callbacks['qbx_persistence:server:admin:action'](1, someLive.id, 'unfreeze') end)
R.advance(600)
check('panneau : dégel', (someLive.flags & Store.F.FROZEN) == 0 and R.entities[someLive.entity].frozen == false)
local badAction
CreateThread(function() badAction = R.callbacks['qbx_persistence:server:admin:action'](1, someLive.id, 'explode') end)
R.advance(600)
check('panneau : action inconnue refusée', badAction == false)
-- non staff
local oldAce = IsPlayerAceAllowed
IsPlayerAceAllowed = function() return false end
local denied
CreateThread(function() denied = R.callbacks['qbx_persistence:server:admin:list'](1, 0) end)
R.advance(600)
check('panneau : refusé sans permission', denied == false)
IsPlayerAceAllowed = oldAce

-- 19. Spawn staff persistant
local spOk, spNet, spId
CreateThread(function()
    spOk, spNet, spId = R.callbacks['qbx_persistence:server:admin:spawn'](1, { model = 'sultan', vtype = 'automobile', persistent = true, locked = true })
end)
R.advance(3000)
check('spawn staff persistant', spOk == true and spId and Store.get(spId) ~= nil and (Store.get(spId).flags & Store.F.STAFF) ~= 0, spNet)
local badSpawn
CreateThread(function() badSpawn = R.callbacks['qbx_persistence:server:admin:spawn'](1, { model = "x'; DROP TABLE" }) end)
R.advance(600)
check('spawn staff : modèle invalide refusé', badSpawn == false)

-- 20. Politique « détruit » : confirmée par l'état serveur
local wreck
for _, rec in pairs(Store.records) do if rec.spawnState == 'live' and rec.vehicleId and rec ~= someLive then wreck = rec break end end
local we = R.entities[wreck.entity]
R.movePlayer(1, wreck.x + 2.0, wreck.y)
R.advance(3000)
-- le client prétend « détruit » mais le serveur voit un moteur intact : ignoré
R.clientSends(1, 'qbx_persistence:server:snapshot', we.netId, 'damage', { props = { plate = we.plate, model = we.model }, extra = { destroyed = true } })
R.advance(config.Policies.delay * 1000 + 2000)
check('détruit : non confirmé par le serveur → ignoré', Store.get(wreck.id) ~= nil)
we.engine = -4000.0
R.advance(3000)
local notifBefore = 0
for _, ev in ipairs(R.clientEvents) do if ev.name == 'ox_lib:notify' then notifBefore = notifBefore + 1 end end
R.clientSends(1, 'qbx_persistence:server:snapshot', we.netId, 'damage', { props = { plate = we.plate, model = we.model, color1 = 3 }, extra = { destroyed = true } })
R.advance(config.Policies.delay * 1000 + 2000)
local notifAfter = 0
for _, ev in ipairs(R.clientEvents) do if ev.name == 'ox_lib:notify' then notifAfter = notifAfter + 1 end end
check('détruit : fourrière après le délai', Store.get(wreck.id) == nil)
check('détruit : entité supprimée', R.entities[wreck.entity or -1] == nil)
check('détruit : propriétaire notifié', notifAfter > notifBefore)

-- 21. Abandon
local Policies = require 'server.policies'
local old
for _, rec in pairs(Store.records) do if rec.spawnState == 'data' and rec.vehicleId then old = rec break end end
old.lastInteraction = os.time() - 8 * 86400
local recent
for _, rec in pairs(Store.records) do if rec.spawnState == 'data' and rec.vehicleId and rec ~= old then recent = rec break end end
local nAb
CreateThread(function() nAb = Policies.checkAbandoned() end)
R.advance(500)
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
R.clientSends(1, 'qbx_persistence:server:snapshot', de.netId, 'exit',
    { props = { plate = de.plate, model = de.model }, deform = '5,7,3|2:0.3:0:0' })
R.advance(600)
check('respawn : déformation ré-appliquée non ré-échantillonnée', (Store.getHeavy(dr.id).deform or '') ~= '5,7,3|2:0.3:0:0')
R.advance(10000)
R.clientSends(1, 'qbx_persistence:server:snapshot', de.netId, 'damage',
    { props = { plate = de.plate, model = de.model }, deform = '5,7,3|2:0.3:0:0' })
R.advance(600)
check('respawn : nouveaux dégâts pris en compte', Store.getHeavy(dr.id).deform == '5,7,3|2:0.3:0:0')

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
R.clientSends(1, 'qbx_persistence:server:candidate', R.entities[shellVeh].netId)
R.advance(500)
check('exclusion : pas d\'auto-persistance dans un shell', Store.getByPlate('SHELL01') == nil)
R.movePlayer(1, 3000.0, 3000.0)
R.advance(2000)
local outVeh = CreateVehicleServerSetter(GetHashKey('sultan'), 'automobile', 3002.0, 3000.0, 30.0, 0.0)
SetVehicleNumberPlateText(outVeh, 'OUTSIDE1')
R.clientSends(1, 'qbx_persistence:server:candidate', R.entities[outVeh].netId)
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

-- 24. Lissage : une rafale de snapshots modifiés est traitée à la cadence configurée
config.Save.fullIngestPerSecond = 2
R.movePlayer(1, 120.0, 120.0)
R.advance(15000)
local burst = {}
for _, rec in pairs(Store.records) do
    -- à portée de rapport (≤ 60 m du joueur)
    if rec.spawnState == 'live' and #burst < 8 and (rec.x - 120) ^ 2 + (rec.y - 120) ^ 2 < 50 * 50 then
        burst[#burst + 1] = rec
    end
end
local done0 = Snapshots.stats.snapshots
for i, rec in ipairs(burst) do
    local be = R.entities[rec.entity]
    R.clientSends(1, 'qbx_persistence:server:snapshot', be.netId, 'damage',
        { props = { plate = be.plate, model = be.model, color1 = 100 + i } })
end
R.advance(1100)
local after1s = Snapshots.stats.snapshots - done0
check('lissage : ~2 snapshots modifiés traités par seconde', after1s >= 1 and after1s <= 3, after1s)
R.advance(5000)
check('lissage : toute la rafale traitée ensuite', Snapshots.stats.snapshots - done0 == #burst, Snapshots.stats.snapshots - done0)
config.Save.fullIngestPerSecond = 20

-- 25. Trafic PNJ : plaques non suivies (anti-dupe), véhicules de scripts toujours suivis
local AntiDupe = require 'server.antidupe'
local ign0 = AntiDupe.stats.ambientIgnored
local npc = R.spawnTraffic(150.0, 150.0, 'NPCTRAF1')
local scripted = CreateVehicleServerSetter(GetHashKey('sultan'), 'automobile', 160.0, 150.0, 30.0, 0.0)
SetVehicleNumberPlateText(scripted, 'SCRIPT01')
R.advance(6000)
check('trafic PNJ : ignoré à la création', AntiDupe.stats.ambientIgnored == ign0 + 1)
check('trafic PNJ : plaque non suivie', AntiDupe.tracked('NPCTRAF1') == nil)
check('véhicule de script : plaque suivie', AntiDupe.tracked('SCRIPT01') == scripted)
CreateThread(AntiDupe.rebuild)
R.advance(1000)
check('reconstruction : trafic toujours ignoré, script suivi',
    AntiDupe.tracked('NPCTRAF1') == nil and AntiDupe.tracked('SCRIPT01') == scripted)
-- natif absent / type 0 : suivi par sécurité
R.entities[npc].popType = 0
SetVehicleNumberPlateText(npc, 'NPCTRAF2')
TriggerEvent('entityCreated', npc)
R.advance(6000)
check('type de population inconnu : suivi (comportement sûr)', AntiDupe.tracked('NPCTRAF2') == npc)
-- un PNJ volé dont la plaque est celle d'un véhicule joueur « sorti » reste auto-persistable (sans l'index)
DeleteEntity(npc)
DeleteEntity(scripted)

-- 26. Invariant : compteurs par chunk (données / en jeu) cohérents avec l'état réel
local bad = 0
for bucket, chunks in pairs(Store.chunks) do
    for key, c in pairs(chunks) do
        local d, nd, n = 0, 0, 0
        for id in pairs(c.ids) do
            local rec = Store.records[id]
            n = n + 1
            if rec and rec.spawnState == 'data' then
                d = d + 1
                if not c.data[id] then bad = bad + 1 end
            else
                nd = nd + 1
            end
        end
        local inData = 0
        for _ in pairs(c.data) do inData = inData + 1 end
        -- cellules : chaque véhicule « en données » dans exactement sa cellule
        local inCells = 0
        for k, set in pairs(c.cells) do
            for id in pairs(set) do
                inCells = inCells + 1
                local rec = Store.records[id]
                if not c.data[id] or not rec or rec.cell ~= k then bad = bad + 1 end
            end
        end
        if inCells ~= c.dataCount then bad = bad + 1 end
        if d ~= c.dataCount or nd ~= c.nonData or n ~= c.count or inData ~= c.dataCount then bad = bad + 1 end
    end
end
check('compteurs et cellules par chunk cohérents après tous les scénarios', bad == 0, bad)
local diag, diagTotal = Diagnostics.run()
check('autodiagnostic : sain après tous les scénarios', diagTotal == 0, table.concat(diag, ' | '))

-- Index par propriétaire cohérent avec les records
local badCit, indexed = 0, 0
for cid, set in pairs(Store.byCitizen) do
    for id in pairs(set) do
        indexed = indexed + 1
        local rec = Store.records[id]
        if not rec or rec.citizenid ~= cid then badCit = badCit + 1 end
    end
end
local withOwner = 0
for _, rec in pairs(Store.records) do if rec.citizenid then withOwner = withOwner + 1 end end
check('index par propriétaire cohérent', badCit == 0 and indexed == withOwner, ('%d/%d'):format(indexed, withOwner))

-- Changement de propriétaire détecté au contrôle garage : index + sauvegarde
local own
for _, rec in pairs(Store.records) do if rec.vehicleId and rec.spawnState == 'data' then own = rec break end end
local previousOwner = own.citizenid
local okSet = Store.setCitizen(own, 'NOUVEAU1')
check('changement de propriétaire : index mis à jour', okSet and Store.idsOf('NOUVEAU1')[own.id] and not (Store.idsOf(previousOwner) or {})[own.id])

-- 27. /pprofile : toutes les statistiques sont lisibles (pas de valeur manquante)
local profOk, profLines = pcall(require('server.admin').profile)
check('/pprofile : statistiques complètes', profOk and type(profLines) == 'table' and #profLines >= 8, profLines)
R.commands[config.Commands.profile](0, {}, '')
check('/pprofile depuis la console : sans erreur', true)

-- 28. Audit sécurité / robustesse (v2.0.0)
local U = require 'shared.utils'
local Main = require 'server.main'
check('statut : prêt après le démarrage', R.myExports.GetStatus().ready == true and R.myExports.GetStatus().error == nil)
check('garde-fou purge : 400/400 obsolètes → annulée', Main.purgeLooksWrong(400, 400) == true)
check('garde-fou purge : 3/400 obsolètes → autorisée', Main.purgeLooksWrong(3, 400) == false)
check('garde-fou purge : 8/8 obsolètes (petit serveur) → autorisée', Main.purgeLooksWrong(8, 8) == false)

local function securityLogs(from)
    local n = 0
    for i = from + 1, #R.logs do if R.logs[i]:find('^security') then n = n + 1 end end
    return n
end
local function liveNear(exclude)
    for _, rec in pairs(Store.records) do
        if rec.spawnState == 'live' and rec.applied and rec.vehicleId and not exclude[rec] then return rec end
    end
end

-- S1 : « dans l'eau » rapporté par le client mais véhicule à terre → aucune fourrière
local dry = liveNear({})
local dv = R.entities[dry.entity]
R.movePlayer(1, dry.x + 2.0, dry.y)
R.advance(3000)
local realReq = R.clientHandlers['qbx_persistence:client:requestSnapshot']
R.clientHandlers['qbx_persistence:client:requestSnapshot'] = function(to, netId, reqId)
    local ent = R.entities[NetworkGetEntityFromNetworkId(netId)]
    if not ent then return end
    R.clientSends(to, 'qbx_persistence:server:snapshot', netId, 'request',
        { props = { plate = ent.plate, model = ent.model }, extra = { submerged = 1.0 } }, reqId)
end
R.clientSends(1, 'qbx_persistence:server:snapshot', dv.netId, 'damage',
    { props = { plate = dv.plate, model = dv.model, color1 = 7 }, extra = { submerged = 1.0 } })
R.advance(config.Policies.delay * 1000 + 3000)
check('eau : immersion falsifiée à terre ignorée', Store.get(dry.id) ~= nil and DoesEntityExist(dry.entity))
-- S1 : véhicule réellement sous le niveau de la mer → politique appliquée
dv.z = -3.0
R.advance(3000)
R.clientSends(1, 'qbx_persistence:server:snapshot', dv.netId, 'damage',
    { props = { plate = dv.plate, model = dv.model, color1 = 8 }, extra = { submerged = 1.0 } })
R.advance(config.Policies.delay * 1000 + 3000)
check('eau : immersion confirmée par la position serveur → fourrière', Store.get(dry.id) == nil)
R.clientHandlers['qbx_persistence:client:requestSnapshot'] = realReq
-- zones d'eau (lacs) : position dans la zone déclarée
local lake = CreateVehicleServerSetter(GetHashKey('sultan'), 'automobile', 7000.0, 7000.0, 29.0, 0.0)
check('eau : zone d\'eau déclarée reconnue', Policies.serverSaysInWater(lake) == true)
R.entities[lake].z = 31.0
check('eau : au-dessus de la surface de la zone → non', Policies.serverSaysInWater(lake) == false)
DeleteEntity(lake)

-- S2 : clone de plaque créé par un client → le vrai véhicule reste, le clone est supprimé
local legit = liveNear({})
R.movePlayer(1, legit.x + 2.0, legit.y)
R.advance(3000)
local legitEntity = legit.entity
local logs0 = #R.logs
local clone2 = CreateVehicleServerSetter(GetHashKey('sultan'), 'automobile', legit.x + 4.0, legit.y, 30.0, 0.0)
R.createdBy(clone2, 1)
SetVehicleNumberPlateText(clone2, legit.plate)
TriggerEvent('entityCreated', clone2)
R.advance(20000)
check('clone client : véhicule légitime conservé', Store.get(legit.id) and legit.entity == legitEntity and DoesEntityExist(legitEntity))
check('clone client : clone supprimé', not DoesEntityExist(clone2))
check('clone client : signalé (sécurité)', securityLogs(logs0) >= 1 and AntiDupe.stats.copies >= 1)
-- S2 : même clone signalé via « candidate » (le tricheur descend de son clone)
local clone3 = CreateVehicleServerSetter(GetHashKey('sultan'), 'automobile', legit.x + 4.0, legit.y, 30.0, 0.0)
R.createdBy(clone3, 1)
SetVehicleNumberPlateText(clone3, legit.plate)
R.plateToVehicleId = R.plateToVehicleId or {}
R.plateToVehicleId[legit.plate] = legit.vehicleId
local okReg, errReg
CreateThread(function() okReg, errReg = Persist.register(clone3, { trusted = true }) end)
R.advance(600)
check('clone client : jamais préféré à l\'entité en jeu', okReg == false and errReg == 'plate_conflict', errReg)
R.entities[clone3].driver = R.players[1].ped
local strikes0 = Sec.stats.rejected
R.clientSends(1, 'qbx_persistence:server:candidate', R.entities[clone3].netId)
R.advance(1500)
check('candidate avec plaque clonée : refusé + avertissement', Store.get(legit.id) and legit.entity == legitEntity
    and Store.getByEntity(clone3) == nil and Sec.stats.rejected > strikes0)
if DoesEntityExist(clone3) then DeleteEntity(clone3) end

-- S4 : réponse à une demande en attente, mais pour un AUTRE véhicule → refusée
local reqA, reqB = legit, liveNear({ [legit] = true })
local Snaps = require 'server.snapshots'
R.clientHandlers['qbx_persistence:client:requestSnapshot'] = function() end -- le client « oublie » de répondre
local pendingId
CreateThread(function() Snaps.requestSnapshot(reqA, 5000) end)
R.advance(50)
for i = #R.clientEvents, 1, -1 do
    local ev = R.clientEvents[i]
    if ev.name == 'qbx_persistence:client:requestSnapshot' then pendingId = ev.args[2] break end
end
local snapsBefore, rej0 = Snaps.stats.snapshots, Sec.stats.rejected
local eb = R.entities[reqB.entity]
R.clientSends(NetworkGetEntityOwner(reqA.entity), 'qbx_persistence:server:snapshot', eb.netId, 'request',
    { props = { plate = eb.plate, model = eb.model, color1 = 99 } }, pendingId)
R.advance(600)
check('demande croisée : snapshot d\'un autre véhicule refusé', Snaps.stats.snapshots == snapsBefore and Sec.stats.rejected > rej0, pendingId)
R.advance(5000)
R.clientHandlers['qbx_persistence:client:requestSnapshot'] = realReq

-- S5 : correction de position non finie ou absurde → ignorée (et la sauvegarde reste possible)
local base = { x = 100.0, y = 100.0, z = 30.0 }
check('correction : NaN refusé', Sec.validCorrection({ x = 100.0, y = 100.0, z = 0 / 0, h = 0.0 }, base) == nil)
check('correction : infini refusé', Sec.validCorrection({ x = 100.0, y = 100.0, z = 30.0, h = math.huge }, base) == nil)
check('correction : altitude absurde refusée', Sec.validCorrection({ x = 100.0, y = 100.0, z = 1e30, h = 0.0 }, base) == nil)
check('correction : saut vertical > 100 m refusé', Sec.validCorrection({ x = 100.0, y = 100.0, z = 250.0, h = 0.0 }, base) == nil)
local okFix = Sec.validCorrection({ x = 101.0, y = 99.0, z = 29.4, h = 725.0 }, base)
check('correction : valeur plausible acceptée, cap normalisé', okFix and okFix.z == 29.4 and okFix.h == 5.0)
local applyHandler = R.clientHandlers['qbx_persistence:client:apply']
R.clientHandlers['qbx_persistence:client:apply'] = function(to, netId, token)
    R.clientSends(to, 'qbx_persistence:server:applied', netId, token, { x = 0 / 0, y = 1.0, z = math.huge, h = 0 / 0 })
end
R.movePlayer(1, 1500.0, 1500.0) -- tout despawn
R.advance(30000)
R.movePlayer(1, 0.0, 0.0)       -- tout respawn avec des corrections empoisonnées
R.advance(15000)
local badPos = 0
for _, rec in pairs(Store.records) do
    if not (U.finite(rec.x) and U.finite(rec.y) and U.finite(rec.z) and U.finite(rec.h)) then badPos = badPos + 1 end
end
check('corrections empoisonnées : aucune position non finie en mémoire', badPos == 0, badPos)
check('corrections empoisonnées : véhicules quand même apparus', Store.liveCount > 0, Store.liveCount)
R.clientHandlers['qbx_persistence:client:apply'] = applyHandler

-- S3 : un client qui spamme des envois mal formés n'inonde pas les logs
R.advance(310000) -- nouvelle fenêtre d'avertissements
local logs1 = #R.logs
for _ = 1, 200 do R.clientSends(2, 'qbx_persistence:server:snapshot', 1, 'n/a', 'pas une table') end
R.advance(600)
check('spam mal formé : logs bornés', securityLogs(logs1) <= config.Security.strikesBeforeAlert + 1, securityLogs(logs1))
-- staff : un non-staff qui spamme le panneau est limité avant d'être journalisé
local realAce = IsPlayerAceAllowed
IsPlayerAceAllowed = function() return false end
local logs2 = #R.logs
for _ = 1, 200 do R.callbacks['qbx_persistence:server:admin:list'](3, 0) end
IsPlayerAceAllowed = realAce
check('spam panneau staff : logs bornés', securityLogs(logs2) <= config.Security.strikesBeforeAlert + 1, securityLogs(logs2))

-- S3 : webhook Discord (file plafonnée, mentions neutralisées, texte nettoyé)
local realConvar, realHttp = GetConvar, PerformHttpRequest
GetConvar = function(name, def) if name == config.Logs.webhookConvar then return 'https://discord.invalid/x' end return realConvar(name, def) end
local posts = {}
PerformHttpRequest = function(_, _, _, body) posts[#posts + 1] = body end
local hook = dofile('bridge/logs/ox_lib/server.lua')
GetConvar = realConvar
for i = 1, 500 do hook.log(1, 'security', 'invalid:modA@everyone `code` [lien](http://x)\n' .. i) end
local qsize, qdropped = hook.queueState()
check('webhook : file plafonnée à 200', qsize == 200 and qdropped == 300, ('%d / %d'):format(qsize, qdropped))
R.advance(2100)
local body = posts[1] or ''
check('webhook : mentions désactivées', body:find('"allowed_mentions":{"parse":[]}', 1, true) ~= nil, body)
check('webhook : @everyone neutralisé', not body:find('@everyone', 1, true), body)
check('webhook : retours à la ligne du client retirés', not body:find('(http://x)\\n1', 1, true))
R.advance(2100 * 25)
check('webhook : file vidée par paquets, ignorés signalés', select(1, hook.queueState()) == 0
    and table.concat(posts):find('ignoré', 1, true) ~= nil, #posts)
PerformHttpRequest = realHttp

-- R5 : arrêt en cours → aucune lecture base bloquante (données lourdes absentes du cache)
local Sv = require 'server.saver'
local cold
for _, rec in pairs(Store.records) do if rec.spawnState == 'data' and not Store.getHeavy(rec.id) then cold = rec break end end
Sv.stopping = true
check('arrêt : ensureHeavy ne touche pas la base', cold and Sv.ensureHeavy(cold) == nil)
Sv.stopping = false

-- R6 : empreintes de props dans la plage d'une colonne INT signée
local outOfRange = 0
for _, rec in pairs(Store.records) do
    if rec.propsHash < -2147483648 or rec.propsHash > 2147483647 then outOfRange = outOfRange + 1 end
end
check('props_hash : entiers 32 bits signés', outOfRange == 0, outOfRange)

do
-- 29. Audit v2 : arrêt pendant un flush, ré-adoption, eau sans entité, équité, fuzz réseau
local DBm = require 'server.db'
local Sv2 = require 'server.saver'

-- R3 : arrêt de la ressource PENDANT un flush périodique découpé → rien n'est perdu
R.advance(31000) -- flush périodique terminé, état propre
local marked = {}
for _, rec in pairs(Store.records) do
    if #marked < 60 then
        rec.lastInteraction = rec.lastInteraction + 1
        Sv2.markDirty(rec, Store.D.META)
        marked[#marked + 1] = rec.id
    end
end
local sentIds = {}
local realAsync = DBm.transactionAsync
DBm.transactionAsync = function(qs) for _, q in ipairs(qs) do sentIds[q.values[#q.values]] = true end end
local realTx = DBm.transaction
DBm.transaction = function() Wait(10000) return true end -- flush « en cours » (base lente)
CreateThread(function() Sv2.flush(true) end)
R.advance(1500)                                          -- en plein milieu de la collecte
local inflightNow = 0
for _ in pairs(Sv2.inflight) do inflightNow = inflightNow + 1 end
check('flush en cours : écritures suivies (inflight)', inflightNow > 0, inflightNow)
Sv2.flushAsync()                                          -- onResourceStop
local missing = 0
for _, id in ipairs(marked) do if not sentIds[id] then missing = missing + 1 end end
check('arrêt pendant un flush : tous les véhicules modifiés envoyés', missing == 0, missing)
DBm.transactionAsync = realAsync
DBm.transaction = realTx
R.advance(15000)

-- R3 : une erreur Lua au milieu d'un flush ne perd aucun changement
local victim2 = Store.records[marked[1]]
Sv2.markDirty(victim2, Store.D.META)
DBm.transaction = function() error('panne simulée') end
Sv2.flush()
DBm.transaction = realTx
check('erreur pendant un flush : changements restaurés', victim2.dirty ~= 0 and next(Sv2.inflight) == nil)
check('flush suivant : écrit', Sv2.flush() == true and victim2.dirty == 0)

-- R6 : ré-adoption au démarrage (redémarrage de la ressource)
local Spawner2 = require 'server.spawner'
local d1, d2
for _, rec in pairs(Store.records) do
    if rec.spawnState == 'data' and not rec.vehicleId then
        if not d1 then d1 = rec elseif not d2 then d2 = rec break end
    end
end
if not d2 then
    for _, rec in pairs(Store.records) do
        if rec.spawnState == 'data' and rec ~= d1 then d2 = rec break end
    end
end
local applied = CreateVehicleServerSetter(d1.hash, 'automobile', d1.x, d1.y, d1.z, 0.0)
Entity(applied).state:set('persistentId', d1.id, true)
Entity(applied).state:set('qbxp:ready', true, true)
FreezeEntityPosition(applied, true)
local naked = CreateVehicleServerSetter(d2.hash, 'automobile', d2.x, d2.y, d2.z, 0.0)
Entity(naked).state:set('persistentId', d2.id, true) -- props jamais appliquées (pas de qbxp:ready)
FreezeEntityPosition(naked, true)
Spawner2.adoptExisting()
check('ré-adoption : véhicule appliqué repris et dégelé', d1.entity == applied and R.entities[applied].frozen == false)
check('ré-adoption : véhicule « nu » supprimé (sera recréé proprement)', not DoesEntityExist(naked) and d2.entity == nil)
R.advance(3000)

-- S1 : véhicule réellement dans l'eau, mais il disparaît (despawn) avant la fin du délai → rien
local sea = liveNear({})
local se = R.entities[sea.entity]
R.movePlayer(1, sea.x + 2.0, sea.y)
R.advance(3000)
se.z = -3.0
R.clientSends(1, 'qbx_persistence:server:snapshot', se.netId, 'damage',
    { props = { plate = se.plate, model = se.model, color1 = 11 }, extra = { submerged = 1.0 } })
R.advance(1000)
R.movePlayer(1, sea.x + 3000.0, sea.y) -- le joueur s'éloigne : despawn
R.advance(config.Policies.delay * 1000 + 5000)
check('eau : entité disparue pendant le délai → aucune fourrière', Store.get(sea.id) ~= nil)

-- S2 : copie d'un véhicule staff : autre modèle refusé même pour un appelant de confiance
local staffRec
for _, rec in pairs(Store.records) do if not rec.vehicleId and rec.spawnState == 'data' then staffRec = rec break end end
if staffRec then
    local other = CreateVehicleServerSetter(GetHashKey('adder'), 'automobile', 9500.0, 9500.0, 30.0, 0.0)
    SetVehicleNumberPlateText(other, staffRec.plate)
    local okS, errS
    CreateThread(function() okS, errS = Persist.register(other, { trusted = true }) end)
    R.advance(600)
    check('véhicule staff : copie d\'un autre modèle refusée', okS == false and errS == 'model_mismatch', errS)
    DeleteEntity(other)
else
    check('véhicule staff disponible pour le test', false)
end

-- P1 : un joueur ne peut pas occuper toute la file d'ingestion
R.movePlayer(1, 0.0, 0.0)
R.advance(20000)
local oldCap, oldRate = config.Save.maxQueuedPerPlayer, config.Save.fullIngestPerSecond
config.Save.maxQueuedPerPlayer, config.Save.fullIngestPerSecond = 2, 0.01
local oldBacklog = config.Save.backlogThreshold
config.Save.backlogThreshold = 1000
local dropped0 = Snaps.stats.dropped
local sentN = 0
for _, rec in pairs(Store.records) do
    if rec.spawnState == 'live' and rec.applied and sentN < 6 and U.dist2(rec.x, rec.y, 0.0, 0.0) < 40.0 * 40.0 then
        local en = R.entities[rec.entity]
        en.driver = R.players[1].ped
        R.clientSends(1, 'qbx_persistence:server:snapshot', en.netId, 'exit',
            { props = { plate = en.plate, model = en.model, color1 = 40 + sentN } })
        sentN = sentN + 1
    end
end
R.advance(300)
check('file : plafond par joueur appliqué', sentN == 6 and Snaps.stats.dropped - dropped0 == sentN - 2, ('%d envoyés, %d refusés'):format(sentN, Snaps.stats.dropped - dropped0))
-- arriéré : débit relevé automatiquement
config.Save.maxQueuedPerPlayer, config.Save.backlogThreshold = oldCap, 0
local q0 = Snaps.queueSize()
R.advance(1000)
check('file : arriéré résorbé au débit relevé', Snaps.queueSize() < q0 or q0 == 0, ('%d → %d'):format(q0, Snaps.queueSize()))
config.Save.fullIngestPerSecond, config.Save.backlogThreshold = oldRate, oldBacklog
for _, rec in pairs(Store.records) do if rec.entity and R.entities[rec.entity] then R.entities[rec.entity].driver = nil end end
R.advance(10000)
end

do
-- Fuzz réseau : 3 000 envois aléatoires (types, netIds, raisons, payloads) de 3 joueurs
math.randomseed(4242)
local function rv(depth)
    local k = math.random(depth > 2 and 6 or 8)
    if k == 1 then return math.random(-5, 70000) end
    if k == 2 then return (math.random() - 0.5) * 1e6 end
    if k == 3 then return ({ 0 / 0, math.huge, -math.huge, 1e39 })[math.random(4)] end
    if k == 4 then return ({ 'exit', 'engine', 'damage', 'request', '', ('x'):rep(300) })[math.random(6)] end
    if k == 5 then return math.random(2) == 1 end
    if k == 6 then return nil end
    local t = {}
    for _ = 1, math.random(0, 6) do
        local key = rv(depth + 1)
        if key == nil or key ~= key then key = 'k' end -- clé de table : ni nil ni NaN
        t[key] = rv(depth + 1)
    end
    return t
end
local netIds = {}
for _, rec in pairs(Store.records) do if rec.netId then netIds[#netIds + 1] = rec.netId end end
local evNames = { 'qbx_persistence:server:snapshot', 'qbx_persistence:server:applied', 'qbx_persistence:server:candidate' }
for _, src in ipairs({ 1, 2, 3 }) do if not R.players[src] then R.addPlayer(src, 0.0, 0.0) end end
-- rate limits levés : chaque envoi atteint réellement la validation
local savedLimits = config.Security.rateLimits
config.Security.rateLimits = {}
local accepted0 = Snaps.stats.snapshots
for i = 1, 3000 do
    local src = math.random(1, 3)
    local netId = (#netIds > 0 and math.random(3) > 1) and netIds[math.random(#netIds)] or rv(0)
    local name = evNames[math.random(#evNames)]
    if name:find('snapshot') and math.random(2) == 1 and #netIds > 0 then
        -- presque valide : vrai propriétaire, bonne plaque, bon modèle, reste aléatoire
        local nid = netIds[math.random(#netIds)]
        local ent = NetworkGetEntityFromNetworkId(nid)
        local en = R.entities[ent]
        local owner = en and NetworkGetEntityOwner(ent) or -1
        if en and owner > 0 then
            local props = { plate = en.plate, model = en.model }
            local valid = { bodyHealth = 812.5, fuelLevel = 43.2, color1 = { 10, 20, 30 }, modEngine = 3,
                extras = { ['1'] = true }, tyres = { ['0'] = 1 }, windows = { 2 }, neonColor = { 255, 0, 0 }, futur = 7 }
            local keys = { 'bodyHealth', 'fuelLevel', 'color1', 'modEngine', 'extras', 'tyres', 'windows', 'neonColor', 'futur' }
            for _ = 1, math.random(0, 4) do
                local k = keys[math.random(#keys)]
                props[k] = math.random(3) > 1 and valid[k] or rv(1) -- surtout valide, parfois hostile
            end
            local reasons = { 'exit', 'engine', 'damage' }
            R.clientSends(owner, name, nid, reasons[math.random(3)],
                { props = props, extra = math.random(2) == 1 and rv(1) or { engineOn = true, submerged = rv(1) }, deform = rv(1) })
        end
    elseif name:find('snapshot') then
        local payload = math.random(3) > 1 and { props = rv(0), extra = rv(0), deform = rv(1) } or rv(0)
        R.clientSends(src, name, netId, rv(0), payload, rv(0))
    elseif name:find('applied') then
        R.clientSends(src, name, netId, rv(0), rv(0))
    else
        R.clientSends(src, name, netId)
    end
    if i % 100 == 0 then R.advance(200) end
end
config.Security.rateLimits = savedLimits
R.advance(40000)
print(('fuzz réseau : %d snapshots acceptés sur 3 000 envois'):format(Snaps.stats.snapshots - accepted0))
local fd, fdTotal = Diagnostics.run()
check('fuzz réseau : aucun crash, état sain', fdTotal == 0, table.concat(fd, ' | '))
local badPos2 = 0
for _, rec in pairs(Store.records) do if not (U.finite(rec.z) and U.finite(rec.h)) then badPos2 = badPos2 + 1 end end
check('fuzz réseau : aucune position corrompue', badPos2 == 0, badPos2)
check('fuzz réseau : sauvegarde toujours possible', require('server.saver').flush() == true)
end

-- /pcheck et export SelfCheck
local okSelf, totalSelf = R.myExports.SelfCheck()
check('SelfCheck : état sain', okSelf == true and totalSelf == 0, totalSelf)
R.commands[config.Commands.check](0, {}, '')
check('/pcheck depuis la console : sans erreur', true)
-- l'autodiagnostic détecte bien une corruption (index plaque)
local anyRec = next(Store.records) and Store.records[next(Store.records)]
local savedPlate = Store.byPlate[anyRec.plate]
Store.byPlate[anyRec.plate] = nil
check('autodiagnostic : corruption d\'index détectée', select(2, Diagnostics.run()) > 0)
Store.byPlate[anyRec.plate] = savedPlate

print(('Streamer : dernier tick %.3f ms, max %.3f ms, file max %d'):format(
    Streamer.stats.lastTickMs, Streamer.stats.maxTickMs, Streamer.stats.queuePeak))
print(('%d tests OK, %d échec(s)'):format(passed, failed))
os.exit(failed == 0 and 0 or 1)
