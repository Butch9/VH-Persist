--[[
    Sauvegarde : write-behind, échec, véhicule poussé, rapporteur, déformation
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

-- partagé avec les fichiers suivants
ctx.Snapshots = Snapshots
ctx.Store = Store
ctx.e = e
ctx.someLive = someLive
