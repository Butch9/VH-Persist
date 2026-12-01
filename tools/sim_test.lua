--[[
    Tests de scénario sur runtime simulé : lua5.4 tools/sim_test.lua (depuis la racine).
    luacheck: ignore 111 112 113 121 122
]]
local R = require 'tools.sim.runtime'
local config = require 'config'
config.Debug = false
config.Logs.console = false
config.Streaming.maxPerPlayer = 80
config.Streaming.maxSpawned = 350
-- file des snapshots modifiés accélérée pour des tests rapides (cadence réelle testée au §24)
config.Save.fullIngestPerSecond = 20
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

R.readyFn()
R.advance(500)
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
local ext = CreateVehicleServerSetter(GetHashKey('sultan'), 'automobile', 3000.0, 3000.0, 30.0, 0.0)
SetVehicleNumberPlateText(ext, targetPlate)
R.movePlayer(1, target.x, target.y)
R.advance(20000)
local now = Store.getByPlate(targetPlate)
check('anti-dupe : ancien record remplacé', Store.get(targetId) == nil)
check('anti-dupe : persistance transférée à l\'entité vivante', now and now.entity == ext, now and now.entity)
local count = 0
for _, e in pairs(R.entities) do if e.kind == 'vehicle' and e.plate == targetPlate then count = count + 1 end end
check('anti-dupe : une seule entité avec cette plaque', count == 1, count)

-- 9. Doublon d'un véhicule persistant EN JEU (filet de sécurité périodique)
local liveRec
for _, rec in pairs(Store.records) do if rec.spawnState == 'live' and rec.vehicleId then liveRec = rec break end end
local livePlate, oldEntity = liveRec.plate, liveRec.entity
local clone = CreateVehicleServerSetter(GetHashKey('sultan'), 'automobile', liveRec.x + 3.0, liveRec.y, 30.0, 0.0)
SetVehicleNumberPlateText(clone, livePlate)
R.advance(20000)
local after = Store.getByPlate(livePlate)
check('doublon en jeu : ancienne copie supprimée', not DoesEntityExist(oldEntity))
check('doublon en jeu : la copie récente est persistante', after and after.entity == clone, after and after.entity)

-- 10. Plaque clonée sur un autre modèle : refus
local fake = CreateVehicleServerSetter(GetHashKey('adder'), 'automobile', 0.0, 0.0, 30.0, 0.0)
SetVehicleNumberPlateText(fake, livePlate)
local okFake, errFake
CreateThread(function() okFake, errFake = Persist.register(fake, { preferNew = true }) end)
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
sendSnap({ plate = e.plate, model = e.model, color1 = 9 })
R.advance(600)
R.failTransactions = true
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

print(('Streamer : dernier tick %.3f ms, max %.3f ms, file max %d'):format(
    Streamer.stats.lastTickMs, Streamer.stats.maxTickMs, Streamer.stats.queuePeak))
print(('%d tests OK, %d échec(s)'):format(passed, failed))
os.exit(failed == 0 and 0 or 1)
