--[[
    Charge et invariants : lissage, trafic PNJ, compteurs, index, /pprofile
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
local Snapshots = ctx.Snapshots
local Store = ctx.Store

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
config.Save.fullIngestBacklog = 20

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

-- partagé avec les fichiers suivants
ctx.AntiDupe = AntiDupe
ctx.Diagnostics = Diagnostics
ctx.Snapshots = Snapshots
ctx.Store = Store
