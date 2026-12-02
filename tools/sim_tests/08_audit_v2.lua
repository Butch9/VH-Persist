--[[
    Audit v2 : arrêt pendant un flush, ré-adoption, équité, fuzz réseau, autodiagnostic
    Exécuté par tools/sim_test.lua, dans l'ordre, sur le MÊME monde simulé que les fichiers
    précédents. Les objets partagés entre fichiers passent par `ctx` (les natifs simulés
    remplacés pour un test sont toujours restaurés à la fin de ce test).
    luacheck: ignore 211 212 213 311 411 412 421 431 432
]]
local ctx = ...
local R = require 'tools.sim.runtime'
local config = require 'config.server'
local check = ctx.check
local Diagnostics = ctx.Diagnostics
local Persist = ctx.Persist
local Snaps = ctx.Snaps
local Store = ctx.Store
local U = ctx.U
local liveNear = ctx.liveNear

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

-- Plafond global atteint : aucun tri de candidats ; dès qu'une place se libère, les joueurs
-- bloqués par le plafond sont ré-évalués (pas d'attente de la ré-évaluation forcée)
do
    local Streamer = require 'server.streamer'
    R.advance(20000)
    local oldMax = config.Streaming.maxSpawned
    config.Streaming.maxSpawned = Store.liveCount -- plafond atteint
    R.addPlayer(60, 0.0, 0.0)
    R.movePlayer(60, 100.0, 100.0)           -- arrive dans une zone avec des véhicules « en données »
    R.advance(4000)
    local P60 = require('server.proximity').players[60]
    check('plafond atteint : joueur marqué bloqué, rien n\'apparaît', P60 and P60.capBlocked == true
        and Store.liveCount <= config.Streaming.maxSpawned, P60 and tostring(P60.capBlocked))
    config.Streaming.maxSpawned = oldMax      -- des places se libèrent
    local before = Store.liveCount
    R.advance(2 * config.Streaming.tickInterval + 2000) -- bien avant la ré-évaluation forcée (60 s)
    check('place libérée : véhicules apparus sans attendre la ré-évaluation forcée', Store.liveCount > before
        and not P60.capBlocked, ('%d → %d'):format(before, Store.liveCount))
    R.removePlayer(60)
    R.advance(10000)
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

ctx.Diagnostics = Diagnostics
ctx.Persist = Persist
ctx.Snaps = Snaps
ctx.Store = Store
ctx.U = U
ctx.liveNear = liveNear
