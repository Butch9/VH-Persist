--[[
    Streaming : arrivée, hystérésis, départ, retour, plafonds, suppression externe, rangement
    Exécuté par tools/sim_test.lua, dans l'ordre, sur le MÊME monde simulé que les fichiers
    précédents. Les objets partagés entre fichiers passent par `ctx` (les natifs simulés
    remplacés pour un test sont toujours restaurés à la fin de ce test).
    luacheck: ignore 211 212 213 311 411 412 421 431 432
]]
local ctx = ...
local R = require 'tools.sim.runtime'
local config = require 'config.server'
local check = ctx.check
local Store = ctx.Store
local countState = ctx.countState
local garageState = ctx.garageState
local vehicleEntities = ctx.vehicleEntities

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

-- partagé avec les fichiers suivants
ctx.Store = Store
ctx.countState = countState
ctx.garageState = garageState
ctx.vehicleEntities = vehicleEntities
