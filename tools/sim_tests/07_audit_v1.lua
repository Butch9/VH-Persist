--[[
    Audit v1 : eau, copies de plaque, demandes croisées, corrections, logs, webhook
    Exécuté par tools/sim_test.lua, dans l'ordre, sur le MÊME monde simulé que les fichiers
    précédents. Les objets partagés entre fichiers passent par `ctx` (les natifs simulés
    remplacés pour un test sont toujours restaurés à la fin de ce test).
    luacheck: ignore 211 212 213 311 411 412 421 431 432
]]
local ctx = ...
local R = require 'tools.sim.runtime'
local config = require 'config.server'
local check = ctx.check
local AntiDupe = ctx.AntiDupe
local Persist = ctx.Persist
local Policies = ctx.Policies
local Sec = ctx.Sec
local Store = ctx.Store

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
-- (politique « fourrière » forcée le temps du test : le défaut est 'keep')
local waterDefault = config.Policies.water
config.Policies.water = 'impound'
local dry = liveNear({})
local dv = R.entities[dry.entity]
R.movePlayer(1, dry.x + 2.0, dry.y)
R.advance(3000)
local realReq = R.clientHandlers['bluff-persist:client:requestSnapshot']
R.clientHandlers['bluff-persist:client:requestSnapshot'] = function(to, netId, reqId)
    local ent = R.entities[NetworkGetEntityFromNetworkId(netId)]
    if not ent then return end
    R.clientSends(to, 'bluff-persist:server:snapshot', netId, 'request',
        { props = { plate = ent.plate, model = ent.model }, extra = { submerged = 1.0 } }, reqId)
end
R.clientSends(1, 'bluff-persist:server:snapshot', dv.netId, 'damage',
    { props = { plate = dv.plate, model = dv.model, color1 = 7 }, extra = { submerged = 1.0 } })
R.advance(config.Policies.delay * 1000 + 3000)
check('eau : immersion falsifiée à terre ignorée', Store.get(dry.id) ~= nil and DoesEntityExist(dry.entity))
-- S1 : véhicule réellement sous le niveau de la mer → politique appliquée
dv.z = -3.0
R.advance(3000)
R.clientSends(1, 'bluff-persist:server:snapshot', dv.netId, 'damage',
    { props = { plate = dv.plate, model = dv.model, color1 = 8 }, extra = { submerged = 1.0 } })
R.advance(config.Policies.delay * 1000 + 3000)
check('eau : immersion confirmée par la position serveur → fourrière', Store.get(dry.id) == nil)
config.Policies.water = waterDefault
R.clientHandlers['bluff-persist:client:requestSnapshot'] = realReq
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
R.clientSends(1, 'bluff-persist:server:candidate', R.entities[clone3].netId)
R.advance(1500)
check('candidate avec plaque clonée : refusé + avertissement', Store.get(legit.id) and legit.entity == legitEntity
    and Store.getByEntity(clone3) == nil and Sec.stats.rejected > strikes0)
if DoesEntityExist(clone3) then DeleteEntity(clone3) end

-- S4 : réponse à une demande en attente, mais pour un AUTRE véhicule → refusée
local reqA, reqB = legit, liveNear({ [legit] = true })
local Snaps = require 'server.snapshots'
R.clientHandlers['bluff-persist:client:requestSnapshot'] = function() end -- le client « oublie » de répondre
local pendingId
CreateThread(function() Snaps.requestSnapshot(reqA, 5000) end)
R.advance(50)
for i = #R.clientEvents, 1, -1 do
    local ev = R.clientEvents[i]
    if ev.name == 'bluff-persist:client:requestSnapshot' then pendingId = ev.args[2] break end
end
local snapsBefore, rej0 = Snaps.stats.snapshots, Sec.stats.rejected
local eb = R.entities[reqB.entity]
R.clientSends(NetworkGetEntityOwner(reqA.entity), 'bluff-persist:server:snapshot', eb.netId, 'request',
    { props = { plate = eb.plate, model = eb.model, color1 = 99 } }, pendingId)
R.advance(600)
check('demande croisée : snapshot d\'un autre véhicule refusé', Snaps.stats.snapshots == snapsBefore and Sec.stats.rejected > rej0, pendingId)
R.advance(5000)
R.clientHandlers['bluff-persist:client:requestSnapshot'] = realReq

-- S5 : correction de position non finie ou absurde → ignorée (et la sauvegarde reste possible)
local base = { x = 100.0, y = 100.0, z = 30.0 }
check('correction : NaN refusé', Sec.validCorrection({ x = 100.0, y = 100.0, z = 0 / 0, h = 0.0 }, base) == nil)
check('correction : infini refusé', Sec.validCorrection({ x = 100.0, y = 100.0, z = 30.0, h = math.huge }, base) == nil)
check('correction : altitude absurde refusée', Sec.validCorrection({ x = 100.0, y = 100.0, z = 1e30, h = 0.0 }, base) == nil)
check('correction : saut vertical > 100 m refusé', Sec.validCorrection({ x = 100.0, y = 100.0, z = 250.0, h = 0.0 }, base) == nil)
local okFix = Sec.validCorrection({ x = 101.0, y = 99.0, z = 29.4, h = 725.0 }, base)
check('correction : valeur plausible acceptée, cap normalisé', okFix and okFix.z == 29.4 and okFix.h == 5.0)
local applyHandler = R.clientHandlers['bluff-persist:client:apply']
R.clientHandlers['bluff-persist:client:apply'] = function(to, netId, token)
    R.clientSends(to, 'bluff-persist:server:applied', netId, token, { x = 0 / 0, y = 1.0, z = math.huge, h = 0 / 0 })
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
R.clientHandlers['bluff-persist:client:apply'] = applyHandler

-- S3 : un client qui spamme des envois mal formés n'inonde pas les logs
R.advance(310000) -- nouvelle fenêtre d'avertissements
local logs1 = #R.logs
for _ = 1, 200 do R.clientSends(2, 'bluff-persist:server:snapshot', 1, 'n/a', 'pas une table') end
R.advance(600)
check('spam mal formé : logs bornés', securityLogs(logs1) <= config.Security.strikesBeforeAlert + 1, securityLogs(logs1))
-- staff : un non-staff qui spamme le panneau est limité avant d'être journalisé
local realAce = IsPlayerAceAllowed
IsPlayerAceAllowed = function() return false end
local logs2 = #R.logs
for _ = 1, 200 do R.callbacks['bluff-persist:server:admin:list'](3, 0) end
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

-- partagé avec les fichiers suivants
ctx.AntiDupe = AntiDupe
ctx.Persist = Persist
ctx.Policies = Policies
ctx.Sec = Sec
ctx.Snaps = Snaps
ctx.Store = Store
ctx.U = U
ctx.liveNear = liveNear
