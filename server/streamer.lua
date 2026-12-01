--[[
    Streamer : activation des véhicules persistés par proximité des joueurs.

    Tick (Streaming.tickInterval) :
      1. positions des joueurs → index joueurs par chunk (par bucket)
      2. ré-évaluation du SPAWN seulement pour les joueurs qui ont bougé de plus
         de moveThreshold, changé de chunk/bucket, ou dont un chunk voisin a
         changé (signature de versions) ; ré-évaluation forcée tous les N ticks
      3. passe de DESPAWN sur les seules entités en jeu (≤ maxSpawned), avec
         hystérésis : despawnRadius > spawnRadius
    File de spawn : tas min trié par distance au joueur, consommée par une
    boucle séparée avec budget par passage, plafond global et plafond par joueur.
]]
local config = require 'config'
local U = require 'shared.utils'
local Store = require 'server.store'
local Bridge = require 'bridge.server'
local Spawner = require 'server.spawner'
local Persist = require 'server.persist'
local Saver = require 'server.saver'
local Exclusions = require 'server.exclusions'

local cfg = config.Streaming
local records = Store.records

local Streamer = {
    stats = { lastTickMs = 0, maxTickMs = 0, evaluated = 0, ticks = 0, queuePeak = 0,
        -- temps cumulés par phase (ms), pour /pprofile
        phase = { players = 0, eval = 0, live = 0, sweep = 0 } },
}

-- Validation de la config (hystérésis obligatoire)
if cfg.despawnRadius <= cfg.spawnRadius then
    U.warn('Streaming.despawnRadius (%s) doit être > spawnRadius (%s) : corrigé à %s',
        cfg.despawnRadius, cfg.spawnRadius, cfg.spawnRadius + 50.0)
    cfg.despawnRadius = cfg.spawnRadius + 50.0
end

local spawnR2 = cfg.spawnRadius * cfg.spawnRadius
local despawnR2 = cfg.despawnRadius * cfg.despawnRadius
local recheckR2 = (cfg.spawnRadius * 1.15) ^ 2
local moveT2 = cfg.moveThreshold * cfg.moveThreshold
local spawnRing = U.ringFor(cfg.spawnRadius)
local chunkSize = config.Chunks.size
local floor = math.floor
local HUGE = math.huge
local despawnRing = U.ringFor(cfg.despawnRadius)

-- Décalages de clé des chunks voisins, précalculés : clé(cx+dx, cy+dy) = clé(cx, cy) + dx*65536 + dy
-- (évite des milliers d'appels à U.chunkKey par tick)
local function ringOffsets(ring)
    local out = {}
    for dx = -ring, ring do
        for dy = -ring, ring do out[#out + 1] = dx * 65536 + dy end
    end
    return out
end
local spawnOffsets = ringOffsets(spawnRing)
local despawnOffsets = ringOffsets(despawnRing)
local nSpawnOffsets, nDespawnOffsets = #spawnOffsets, #despawnOffsets

-- Étalement : le travail d'un tick est découpé en tranches de sliceBudgetMs, séparées par
-- une attente calculée pour répartir le tick sur ~60 % de l'intervalle. resmon voit
-- ainsi une charge lisse au lieu d'un pic toutes les tickInterval ms.
local slicer = { t = 0, waited = 0, slices = 0, prevSlices = 1, waitMs = 0, deadline = 0 }
local sliceBudget = cfg.sliceBudgetMs or 0.08

local function sliceBegin()
    slicer.prevSlices = math.max(slicer.slices, 1)
    slicer.slices, slicer.waited = 0, 0
    slicer.waitMs = math.floor(cfg.tickInterval * 0.8 / slicer.prevSlices)
    -- échéance : au-delà, les tranches restantes s'enchaînent image par image
    slicer.deadline = GetGameTimer() + math.floor(cfg.tickInterval * 0.8)
    slicer.t = U.nowMs()
end

local yieldCounter = 0

--- heavy = true après une unité de travail lourde (évaluation d'un joueur) : contrôle immédiat
local function maybeYield(heavy)
    -- l'horloge n'est consultée qu'une unité légère sur 8
    yieldCounter = yieldCounter + 1
    if not heavy and yieldCounter % 8 ~= 0 then return end
    local nowMs = U.nowMs()
    if nowMs - slicer.t < sliceBudget then return end
    Wait(math.max(0, math.min(slicer.waitMs, slicer.deadline - GetGameTimer())))
    local after = U.nowMs()
    slicer.waited = slicer.waited + (after - nowMs)
    slicer.slices = slicer.slices + 1
    slicer.t = after
end
Streamer.maybeYield = maybeYield

-------------------------------------------------------------------------------
-- File de spawn : tas binaire min sur d2 (entrées paresseuses invalidées par seq)
-------------------------------------------------------------------------------
local heap, hsize, seqCounter = {}, 0, 0
local inflight = 0 -- spawns en cours (création de l'entité)

local function hpush(d2, id, seq, src)
    hsize = hsize + 1
    local i = hsize
    heap[i] = { d2, id, seq, src }
    while i > 1 do
        local parent = i // 2
        if heap[parent][1] <= heap[i][1] then break end
        heap[parent], heap[i] = heap[i], heap[parent]
        i = parent
    end
end

local function hpop()
    if hsize == 0 then return nil end
    local top = heap[1]
    heap[1] = heap[hsize]
    heap[hsize] = nil
    hsize = hsize - 1
    local i = 1
    while true do
        local l, r, smallest = i * 2, i * 2 + 1, i
        if l <= hsize and heap[l][1] < heap[smallest][1] then smallest = l end
        if r <= hsize and heap[r][1] < heap[smallest][1] then smallest = r end
        if smallest == i then break end
        heap[smallest], heap[i] = heap[i], heap[smallest]
        i = smallest
    end
    return top
end

local function enqueue(rec, d2, src)
    seqCounter = seqCounter + 1
    Store.setState(rec, 'queued')
    rec.queueSeq = seqCounter
    hpush(d2, rec.id, seqCounter, src)
    if hsize > Streamer.stats.queuePeak then Streamer.stats.queuePeak = hsize end
end

function Streamer.queueSize()
    return hsize
end

-------------------------------------------------------------------------------
-- Joueurs
-------------------------------------------------------------------------------
local players = {}      -- src -> état
local playerIndex = {}  -- bucket -> chunkKey -> { p, ... } (mis à jour quand un joueur change de chunk)


local function neighbourSignature(p)
    local b = Store.chunks[p.bucket]
    if not b then return 0 end
    local sig, key = 0, p.ckey
    for i = 1, nSpawnOffsets do
        local c = b[key + spawnOffsets[i]]
        if c then sig = sig + c.version end
    end
    return sig
end

--- Distance² au joueur le plus proche (même bucket) via l'index par chunk.
local function nearestPlayerD2(x, y, bucket, ring)
    local b = playerIndex[bucket]
    if not b then return HUGE end
    local offsets, n = spawnOffsets, nSpawnOffsets
    if ring ~= spawnRing then offsets, n = despawnOffsets, nDespawnOffsets end
    local key = (floor(x / chunkSize) + 32768) * 65536 + (floor(y / chunkSize) + 32768)
    local best = HUGE
    for i = 1, n do
        local list = b[key + offsets[i]]
        if list then
            for j = 1, #list do
                local q = list[j]
                local dx, dy = q.x - x, q.y - y
                local d = dx * dx + dy * dy
                if d < best then best = d end
            end
        end
    end
    return best
end
Streamer.nearestPlayerD2 = nearestPlayerD2

-- vrai quand un joueur a changé de chunk ou de bucket, est arrivé ou parti :
-- les chunks « proches » (despawn) doivent alors être recalculés
local playersLayoutChanged = true
-- incrémentée quand au moins un joueur a bougé (> 1 m) : les distances en cache sont périmées
local moveEpoch = 0

-- Liste des joueurs tenue par événements (pas de GetPlayers() à chaque tick)
local connected = {} -- src -> true

AddEventHandler('playerJoining', function()
    connected[tonumber(source)] = true
end)

local function initConnected()
    for _, id in ipairs(GetPlayers()) do connected[tonumber(id)] = true end
end

-- Index joueurs par chunk, mis à jour seulement quand un joueur change de chunk/bucket
local function indexRemove(p)
    local b = p.idxBucket and playerIndex[p.idxBucket]
    local cell = b and b[p.idxKey]
    if not cell then return end
    for i = #cell, 1, -1 do
        if cell[i] == p then table.remove(cell, i) break end
    end
    if #cell == 0 then b[p.idxKey] = nil end
    p.idxBucket, p.idxKey = nil, nil
end

local function indexAdd(p)
    local b = playerIndex[p.bucket]
    if not b then b = {} playerIndex[p.bucket] = b end
    local cell = b[p.ckey]
    if not cell then cell = {} b[p.ckey] = cell end
    cell[#cell + 1] = p
    p.idxBucket, p.idxKey = p.bucket, p.ckey
end

local function dropPlayer(src)
    local p = players[src]
    if p then
        indexRemove(p)
        players[src] = nil
        playersLayoutChanged = true
    end
end

AddEventHandler('playerDropped', function()
    local src = tonumber(source)
    if src then
        connected[src] = nil
        dropPlayer(src)
    end
end)

local function refreshPlayers(tickNo)
    local anyMoved = false
    local srcs = {}
    for src in pairs(connected) do srcs[#srcs + 1] = src end
    for si = 1, #srcs do
        local src = srcs[si]
        local known = players[src]
        -- joueur immobile depuis 2 lectures : relu un tick sur 2 (décalé par joueur)
        local skip = known and (known.still or 0) >= 2 and (src + tickNo) % 2 == 1 and known.ckey
        local ped = not skip and connected[src] and GetPlayerPed(src)
        if not skip and ped and ped ~= 0 then
            local c = GetEntityCoords(ped)
            local p = players[src]
            if not p then
                -- compteur de ré-évaluation forcée décalé par joueur (étalement)
                p = { src = src, evalX = HUGE, evalY = HUGE, evalSig = -1, evalBucket = -1,
                    evalTick = tickNo - (src % cfg.forceEvalEvery), bucket = GetPlayerRoutingBucket(src) }
                players[src] = p
                playersLayoutChanged = true
            elseif (src + tickNo) % 4 == 0 then
                -- le bucket change rarement : relu un tick sur 4
                local bucket = GetPlayerRoutingBucket(src)
                if bucket ~= p.bucket then p.bucket = bucket end
            end
            if p.x then
                local mx, my = c.x - p.x, c.y - p.y
                if mx * mx + my * my > 1.0 then
                    anyMoved = true
                    p.still = 0
                else
                    p.still = (p.still or 0) + 1
                end
            end
            p.x, p.y = c.x, c.y
            local key = (floor(c.x / chunkSize) + 32768) * 65536 + (floor(c.y / chunkSize) + 32768)
            if key ~= p.ckey then
                p.ckey = key
                p.cx, p.cy = U.keyToChunk(key)
            end
            if p.idxKey ~= p.ckey or p.idxBucket ~= p.bucket then
                indexRemove(p)
                indexAdd(p)
                playersLayoutChanged = true
            end
        elseif not skip and players[src] then
            dropPlayer(src) -- plus de ped (chargement, changement de personnage…)
        end
        maybeYield()
    end
    if anyMoved or playersLayoutChanged then moveEpoch = moveEpoch + 1 end
end

-------------------------------------------------------------------------------
-- Évaluation du spawn autour d'un joueur
-------------------------------------------------------------------------------
local function evalPlayer(p, now)
    local b = Store.chunks[p.bucket]
    if not b then return end
    local liveNear = 0
    -- sélection bornée des K plus proches (tableaux parallèles triés par insertion) :
    -- bien moins coûteux qu'un tri complet de tous les candidats
    local K = (cfg.maxSpawnsPerPlayerPerSecond or 12) * 2
    local bestD, bestR, nBest, nCand = {}, {}, 0, 0

    -- 1) chunks atteignables (rectangle à portée du rayon de spawn) et borne haute
    --    des véhicules déjà en jeu / réservés, sans parcourir les véhicules
    local px, py = p.x, p.y
    local reach, reachX, reachY, nReach, upper = {}, {}, {}, 0, 0
    for dx = -spawnRing, spawnRing do
        for dy = -spawnRing, spawnRing do
            local c = b[p.ckey + dx * 65536 + dy]
            if c and c.count > 0 then
                local x0, y0 = (p.cx + dx) * chunkSize, (p.cy + dy) * chunkSize
                local ex = px < x0 and x0 - px or (px > x0 + chunkSize and px - x0 - chunkSize or 0)
                local ey = py < y0 and y0 - py or (py > y0 + chunkSize and py - y0 - chunkSize or 0)
                if ex * ex + ey * ey <= spawnR2 then
                    nReach = nReach + 1
                    reach[nReach], reachX[nReach], reachY[nReach] = c, x0, y0
                    upper = upper + c.nonData
                end
            end
        end
    end

    -- 2) Évaluation incrémentale : si même la borne haute ne peut pas atteindre le
    --    plafond par joueur, inutile de compter exactement les véhicules en jeu :
    --    on ne parcourt QUE les véhicules « en données ». Sinon (zone très dense),
    --    parcours complet pour un comptage exact.
    local exact = upper + K > cfg.maxPerPlayer
    if not exact then liveNear = upper end

    local cellSz, perSide = Store.cellSize, Store.cellsPerSide
    for ci = 1, nReach do
        local c = reach[ci]
        -- ensembles à parcourir : tout le chunk (comptage exact) ou seulement les
        -- cellules de véhicules « en données » qui touchent le cercle de spawn
        local sets, nSets = nil, 0
        if exact then
            sets, nSets = { c.ids }, 1
        elseif c.dataCount > 0 then
            sets = {}
            local x0, y0 = reachX[ci], reachY[ci]
            for k, set in pairs(c.cells) do
                local lx, ly = k // perSide, k % perSide
                local cx0, cy0 = x0 + lx * cellSz, y0 + ly * cellSz
                local ex = px < cx0 and cx0 - px or (px > cx0 + cellSz and px - cx0 - cellSz or 0)
                local ey = py < cy0 and cy0 - py or (py > cy0 + cellSz and py - cy0 - cellSz or 0)
                if ex * ex + ey * ey <= spawnR2 then
                    nSets = nSets + 1
                    sets[nSets] = set
                end
            end
        end
        for si = 1, nSets do
            for id in pairs(sets[si]) do
                local rec = records[id]
                if rec then
                    local ddx, ddy = px - rec.x, py - rec.y
                    local d2 = ddx * ddx + ddy * ddy
                    if d2 <= spawnR2 then
                        local st = rec.spawnState
                        if st == 'data' then
                            if not rec.retryAt or rec.retryAt <= now then
                                nCand = nCand + 1
                                if nBest < K or d2 < bestD[nBest] then
                                    local i = nBest < K and nBest + 1 or nBest
                                    nBest = i
                                    while i > 1 and bestD[i - 1] > d2 do
                                        bestD[i], bestR[i] = bestD[i - 1], bestR[i - 1]
                                        i = i - 1
                                    end
                                    bestD[i], bestR[i] = d2, rec
                                end
                            elseif not p.retryAt or rec.retryAt < p.retryAt then
                                -- ré-évaluer ce joueur quand le délai de réessai sera écoulé
                                p.retryAt = rec.retryAt
                            end
                        elseif exact then
                            -- en jeu, en cours, ou en attente de vérification ('hold') :
                            -- la place reste réservée
                            liveNear = liveNear + 1
                        end
                    end
                end
            end
        end
    end

    -- on ne met en file que ~2 s de spawns pour ce joueur : la file reste petite
    -- (les suivants seront ajoutés aux évaluations suivantes, plus proches d'abord)
    local capRoom = cfg.maxPerPlayer - liveNear
    local room = math.min(capRoom, K)
    -- file déjà bien remplie (au-delà de ~2 s de capacité de spawn) : on n'en rajoute pas,
    -- ce joueur sera ré-évalué au tick suivant (évite des milliers d'entrées périmées)
    local queueCap = math.max(32, math.floor(2000 / cfg.queueInterval) * cfg.spawnBudget)
    -- plus de place (plafond global atteint) : inutile de ré-évaluer à chaque tick ;
    -- un despawn modifie les versions de chunk et déclenchera la ré-évaluation
    local globalRoom = Store.liveCount + inflight < cfg.maxSpawned
    if hsize >= queueCap then
        p.more = globalRoom
        return
    end
    -- lot tronqué (il reste des candidats sous le plafond) : ré-évaluer au tick suivant
    p.more = globalRoom and nCand > room and capRoom > room
    if room <= 0 or nBest == 0 then return end
    for i = 1, math.min(room, nBest) do
        enqueue(bestR[i], bestD[i], p.src)
    end
end

-------------------------------------------------------------------------------
-- Anti-doublon avant spawn
-------------------------------------------------------------------------------
-- Index des plaques des véhicules NON persistés en jeu, tenu à jour par événements
-- (entityCreated / entityRemoved) au lieu de parcourir GetAllVehicles à chaque spawn.
-- Une reconstruction complète, étalée sur plusieurs images, sert de filet de sécurité.
local foreignPlates = {}   -- plaque -> entité
local foreignByEntity = {} -- entité -> plaque

local function untrackForeign(entity)
    local plate = foreignByEntity[entity]
    if plate then
        foreignByEntity[entity] = nil
        if foreignPlates[plate] == entity then foreignPlates[plate] = nil end
    end
end

-- Trafic PNJ : les véhicules du trafic ambiant ne sont jamais des véhicules de garage,
-- inutile de suivre leur plaque. Types de population GTA (ePopulationType) :
-- 0 inconnu, 1 aléatoire permanent, 2 aléatoire garé, 3 patrouille, 4 scénario,
-- 5 ambiant, 6 permanent, 7 mission (créé par un script : garages, spawns…).
-- À VÉRIFIER : valeurs renvoyées côté serveur par GetEntityPopulationType (OneSync).
-- Si le natif est absent ou renvoie 0, le véhicule est suivi (comportement sûr).
local ignoredPopulation = {}
for _, t in ipairs(config.AntiDupe and config.AntiDupe.ignorePopulationTypes or {}) do
    ignoredPopulation[t] = true
end
local hasPopulationNative = type(GetEntityPopulationType) == 'function'
Streamer.stats.ambientIgnored = 0

local function isAmbient(entity)
    if not hasPopulationNative then return false end
    local ok, pop = pcall(GetEntityPopulationType, entity)
    return ok and ignoredPopulation[pop] == true
end

local function trackForeign(entity)
    if Store.byEntity[entity] or not DoesEntityExist(entity) then
        untrackForeign(entity)
        return
    end
    local plate = U.normalizePlate(GetVehicleNumberPlateText(entity))
    untrackForeign(entity)
    if plate and plate ~= '' then
        foreignPlates[plate] = entity
        foreignByEntity[entity] = plate
    end
end

-- Plaque lue 1 s puis 5 s après la création (le temps que la ressource qui l'a créé la définisse)
AddEventHandler('entityCreated', function(entity)
    if GetEntityType(entity) ~= 2 then return end
    if isAmbient(entity) then
        Streamer.stats.ambientIgnored = Streamer.stats.ambientIgnored + 1
        return
    end
    SetTimeout(1000, function() trackForeign(entity) end)
    SetTimeout(5000, function() trackForeign(entity) end)
end)

AddEventHandler('entityRemoved', function(entity)
    if foreignByEntity[entity] then untrackForeign(entity) end
end)

--- Reconstruction complète, étalée (100 véhicules par image).
local function rebuildForeignPlates()
    local vehicles = GetAllVehicles()
    local fresh, freshByEntity = {}, {}
    for i = 1, #vehicles do
        local veh = vehicles[i]
        if not Store.byEntity[veh] and DoesEntityExist(veh) and not isAmbient(veh) then
            local plate = U.normalizePlate(GetVehicleNumberPlateText(veh))
            if plate and plate ~= '' then
                fresh[plate] = veh
                freshByEntity[veh] = plate
            end
        end
        if i % 100 == 0 then Wait(0) end
    end
    foreignPlates, foreignByEntity = fresh, freshByEntity
end
Streamer.rebuildForeignPlates = rebuildForeignPlates

--- (tests / diagnostic) entité non persistée suivie pour cette plaque, ou nil
function Streamer.trackedForeign(plate)
    return foreignPlates[plate]
end

--- Entité non persistée portant cette plaque, ou nil (vérifiée avec les natifs).
local function foreignWithPlate(plate)
    local other = foreignPlates[plate]
    if not other then return nil end
    if Store.byEntity[other] or not DoesEntityExist(other)
        or U.normalizePlate(GetVehicleNumberPlateText(other)) ~= plate then
        untrackForeign(other)
        return nil
    end
    return other
end

--- Renvoie true si le spawn peut avoir lieu.
local function preSpawnChecks(rec)
    -- 1. État garage (véhicule joueur) : ne jamais faire exister un véhicule rangé/en fourrière
    if rec.vehicleId and Bridge.garage.enabled then
        local nowS = os.time()
        if rec.forceStateCheck or not rec.stateAt or nowS - rec.stateAt > config.Garage.stateCacheTtl then
            local state, citizenid = Bridge.garage.getState(rec.vehicleId)
            if rec.removed then return false end
            rec.stateAt, rec.forceStateCheck = nowS, nil
            if state ~= 'out' then
                Bridge.logs.log(0, 'garage-sync', ('véhicule %s (%s) : état %s, persistance retirée'):format(rec.id, rec.plate, tostring(state)))
                Persist.unregister(rec.id, 'garage:' .. tostring(state))
                return false
            end
            rec.citizenid = citizenid or rec.citizenid
        end
    end

    -- 2. Un véhicule non persisté avec la même plaque est déjà en jeu ?
    local other = foreignWithPlate(rec.plate)
    if other then
        untrackForeign(other)
        if rec.vehicleId then
            -- sorti du garage entre-temps : l'entité vivante gagne, on lui transfère la persistance
            Bridge.logs.log(0, 'anti-dupe', ('véhicule %s (%s) déjà en jeu : persistance transférée'):format(rec.id, rec.plate))
            Persist.unregister(rec.id, 'superseded')
            Persist.register(other, { preferNew = true })
        else
            Bridge.logs.log(0, 'anti-dupe', ('véhicule staff %s : plaque %s déjà utilisée en jeu, spawn reporté'):format(rec.id, rec.plate))
            rec.retryAt = GetGameTimer() + 60000
            Store.setState(rec, 'data')
        end
        return false
    end
    return true
end

-------------------------------------------------------------------------------
-- Consommation de la file
-------------------------------------------------------------------------------

local function worker(rec)
    local ok, err = pcall(function()
        if not preSpawnChecks(rec) then
            if not rec.removed and rec.spawnState == 'spawning' then
                Store.setState(rec, 'data')
            end
            return
        end
        Spawner.spawn(rec)
    end)
    inflight = inflight - 1
    if not ok then
        U.warn('spawn du véhicule %s : %s', rec.id, tostring(err))
        if not rec.removed and (rec.spawnState == 'spawning' or rec.spawnState == 'queued') then
            Store.setState(rec, 'data')
            rec.retryAt = GetGameTimer() + cfg.retryDelay
        end
    end
end

-- Spawns par joueur dans la seconde courante : le client propriétaire applique les props
-- de chaque véhicule qui apparaît près de lui, on lisse donc sa charge.
local perPlayer, perPlayerWindow = {}, 0

local function processQueue()
    local now = GetGameTimer()
    if now - perPlayerWindow >= 1000 then
        perPlayer, perPlayerWindow = {}, now
    end
    local maxPerSecond = cfg.maxSpawnsPerPlayerPerSecond or 1000
    local budget = cfg.spawnBudget
    local deferred, pops = nil, 0
    local maxPops = cfg.spawnBudget * 4
    while budget > 0 and hsize > 0 and pops < maxPops
        and inflight < cfg.maxInflight
        and Store.liveCount + inflight < cfg.maxSpawned do
        local entry = hpop()
        pops = pops + 1
        local rec = records[entry[2]]
        if rec and rec.spawnState == 'queued' and rec.queueSeq == entry[3] then
            local src = entry[4] or 0
            if (perPlayer[src] or 0) >= maxPerSecond then
                deferred = deferred or {}
                deferred[#deferred + 1] = entry -- remis en file après ce passage
                if #deferred >= 8 then break end -- évite de vider/remplir la file pour rien
            elseif nearestPlayerD2(rec.x, rec.y, rec.bucket, spawnRing) <= recheckR2 then
                perPlayer[src] = (perPlayer[src] or 0) + 1
                budget = budget - 1
                inflight = inflight + 1
                Store.setState(rec, 'spawning')
                CreateThread(function() worker(rec) end)
            else
                Store.setState(rec, 'data') -- le joueur est reparti
            end
        end
    end
    if deferred then
        for i = 1, #deferred do
            local e = deferred[i]
            hpush(e[1], e[2], e[3], e[4])
        end
    end
end

function Streamer.inflight()
    return inflight
end

-------------------------------------------------------------------------------
-- Passe sur les véhicules en jeu : position + despawn
-------------------------------------------------------------------------------
--- Un véhicule en jeu s'est déplacé depuis le tick précédent.
local teleportDistance = config.Security.teleportDistance

function Streamer.onLiveMoved(rec, entity, moved)
    Saver.markDirty(rec, Store.D.META)
    rec.activeSinceSnap = true
    if moved > teleportDistance then
        -- déplacement impossible en un tick : téléportation (staff, script… ou triche)
        local ped = GetPedInVehicleSeat(entity, -1)
        local owner = NetworkGetEntityOwner(entity)
        Bridge.logs.log(owner and owner > 0 and owner or 0, 'incoherence',
            ('véhicule %s (%s) téléporté de %.0f m (conducteur : %s)'):format(
                rec.id, rec.plate, moved, ped ~= 0 and 'oui' or 'non'))
    end
    -- déplacé sans conducteur (poussé, remorqué, percuté) : snapshot quand il s'immobilise
    if GetPedInVehicleSeat(entity, -1) == 0 then rec.unattendedMove = true end
end

--- Filet de sécurité : un véhicule non persisté porte la plaque d'un véhicule
--- persistant en jeu (doublon). La copie récente (celle du joueur) gagne.
local sweepRejected = {} -- entités déjà refusées (ex. plaque clonée sur un autre modèle)

local function dupeSweep(tickNo)
    if tickNo % 400 == 0 then sweepRejected = {} end
    -- ids copiés : on cède la main pendant le parcours (tranches du tick)
    local ids = {}
    for id in pairs(Store.live) do ids[#ids + 1] = id end
    for i = 1, #ids do
        maybeYield()
        local id = ids[i]
        local rec = records[id]
        local other = rec and rec.spawnState == 'live' and foreignPlates[rec.plate]
        if other and not sweepRejected[other] then
            other = foreignWithPlate(rec.plate)
            if other then
                sweepRejected[other] = true
                CreateThread(function()
                    local ok = Persist.register(other, { preferNew = true })
                    if ok then
                        sweepRejected[other] = nil
                        untrackForeign(other)
                    end
                end)
            end
        end
    end
end

-- Chunks « proches d'un joueur » (par bucket) : un véhicule hors de ces chunks est
-- forcément au-delà de despawnRadius (anneau = ceil(despawnRadius / taille de chunk)).
local nearChunks = {}

--- Recalcule les chunks proches si la disposition des joueurs a changé.
--- Renvoie la liste des { bucket, clé } qui NE sont PLUS proches (véhicules à examiner).
local function buildNearChunks()
    if not playersLayoutChanged then return nil end
    playersLayoutChanged = false
    local old = nearChunks
    nearChunks = {}
    for _, p in pairs(players) do
        if p.ckey then
            local b = nearChunks[p.bucket]
            if not b then b = {} nearChunks[p.bucket] = b end
            local key = p.ckey
            for i = 1, nDespawnOffsets do b[key + despawnOffsets[i]] = true end
        end
    end
    local left = {}
    for bucket, keys in pairs(old) do
        local nb = nearChunks[bucket]
        for key in pairs(keys) do
            if not (nb and nb[key]) then left[#left + 1] = { bucket, key } end
        end
    end
    return left
end

local coldEvery = Store.coldEvery

--- Lit la position réelle d'un véhicule en jeu (natifs) et réagit au déplacement.
local function poll(rec, entity)
    local c = GetEntityCoords(entity)
    local oldBucket = rec.bucket

    -- Véhicule froid immobile : une seule lecture (position). Le cap et le bucket ne sont
    -- relus qu'en cas de mouvement, ou une lecture froide sur 4 (bucket changé sur place).
    if not rec.hot then
        local dx, dy, dz = c.x - rec.x, c.y - rec.y, c.z - rec.z
        rec.coldPolls = (rec.coldPolls or 0) + 1
        if dx * dx + dy * dy + dz * dz <= 0.0025 and rec.coldPolls % 4 ~= 0 then
            if rec.unattendedMove then
                rec.unattendedMove = nil
                CreateThread(function() Saver.requestSnapshot(rec) end)
            end
            return 0
        end
    end

    local moved = Store.setPosition(rec, c.x, c.y, c.z, GetEntityHeading(entity), GetEntityRoutingBucket(entity))

    -- Entré dans un shell / une zone exclue : la persistance s'arrête, l'entité reste
    local excluded = (moved > 0.05 or rec.bucket ~= oldBucket) and Exclusions.check(c.x, c.y, c.z, rec.bucket)
    if excluded then
        Bridge.logs.log(0, 'exclusion', ('véhicule %s (%s) entré dans « %s » : persistance retirée'):format(rec.id, rec.plate, excluded))
        Persist.unregister(rec.id, 'excluded:' .. excluded)
        return
    end

    if moved > 0.05 or rec.bucket ~= oldBucket then
        rec.hot, rec.idlePolls = true, 0
        Store.hot[rec.id] = true
        Streamer.onLiveMoved(rec, entity, moved)
    else
        -- redevient « froid » après 3 lectures immobiles
        rec.idlePolls = (rec.idlePolls or 0) + 1
        if rec.idlePolls >= 3 then
            rec.hot = nil
            Store.hot[rec.id] = nil
        end
        if rec.unattendedMove then
            -- immobile depuis une lecture : on récupère l'état complet (dégâts du remorquage…)
            rec.unattendedMove = nil
            CreateThread(function() Saver.requestSnapshot(rec) end)
        end
    end
    return moved
end

--- Traite un véhicule en jeu. fullCheck = examiner aussi un véhicule froid hors de sa tranche
--- (après un changement de position/bucket des joueurs).
local function maintainOne(rec, entity, tickNo, now, scheduled)
    local b = nearChunks[rec.bucket]
    local near = b and b[rec.ckey]
    local polled, moved = false, 0
    if rec.hot or scheduled or not near then
        -- (une entité supprimée est retirée par entityRemoved : pas de DoesEntityExist ici
        -- pour les véhicules froids, seulement pour les chauds qui bougent)
        if rec.hot and not DoesEntityExist(entity) then return end
        moved = poll(rec, entity) or 0
        polled = true
        if rec.removed then return end
        b = nearChunks[rec.bucket]
        near = b and b[rec.ckey]
    end
    if rec.spawnState ~= 'live' then return end
    if not rec.despawnBackoff or rec.despawnBackoff <= now then
        -- hors des chunks proches : despawn certain ; sinon distance exacte, recalculée
        -- seulement si le véhicule ou un joueur a bougé depuis le dernier calcul
        local check = false
        if near and polled and (moved > 0.05 or rec.distEpoch ~= moveEpoch) then
            rec.distEpoch = moveEpoch
            check = nearestPlayerD2(rec.x, rec.y, rec.bucket, despawnRing) > despawnR2
        end
        if not near or check then
            Store.setState(rec, 'despawning')
            CreateThread(function() Spawner.despawn(rec) end)
        end
    end
end

--- Véhicules en jeu : les « chauds » (en mouvement) sont relus à chaque tick, les
--- « froids » (garés) par tranche, un tick sur coldPollEvery. Les natifs ne sont
--- appelés que pour ces lectures. Si un joueur a changé de chunk/bucket, tous les
--- véhicules sont re-classés (simple consultation de table, sans natif).
local function liveMaintenance(tickNo)
    local left = buildNearChunks()
    local now = GetGameTimer()
    local slice = tickNo % coldEvery

    -- liste des véhicules à traiter (copiée : on peut céder la main pendant le parcours) :
    -- les chauds, la tranche de froids, et ceux des chunks qui ne sont plus proches d'un joueur
    local ids, sched, n, added = {}, {}, 0, {}
    for id in pairs(Store.hot) do n = n + 1 ids[n], sched[n], added[id] = id, true, true end
    local set = Store.liveSlices[slice]
    if set then
        for id in pairs(set) do
            if not added[id] then n = n + 1 ids[n], sched[n], added[id] = id, true, true end
        end
    end
    if left then
        for i = 1, #left do
            local b = Store.chunks[left[i][1]]
            local chunk = b and b[left[i][2]]
            if chunk then
                for id in pairs(chunk.ids) do
                    if Store.live[id] and not added[id] then
                        n = n + 1
                        ids[n], sched[n], added[id] = id, false, true
                    end
                end
            end
        end
    end

    for i = 1, n do
        local id = ids[i]
        local rec, entity = records[id], Store.live[id]
        if rec and entity and rec.spawnState == 'live' then
            maintainOne(rec, entity, tickNo, now, sched[i])
        elseif not entity then
            Store.hot[id] = nil
        end
        maybeYield()
    end
end

-------------------------------------------------------------------------------
-- Boucles
-------------------------------------------------------------------------------
local lastChunkVersion = -1


local function tick()
    local t0 = U.nowMs()
    local now = GetGameTimer()
    local tickNo = Streamer.stats.ticks + 1
    Streamer.stats.ticks = tickNo

    local ph = Streamer.stats.phase
    sliceBegin()
    local tp = U.nowMs()
    refreshPlayers(tickNo)
    ph.players = ph.players + (U.nowMs() - tp - slicer.waited)
    local w1 = slicer.waited
    tp = U.nowMs()

    local evaluated = 0
    -- versions de chunks inchangées depuis le tick précédent : signatures inutiles
    local versionsChanged = Store.chunkVersion ~= lastChunkVersion
    lastChunkVersion = Store.chunkVersion
    local list = {}
    for _, p in pairs(players) do list[#list + 1] = p end
    for li = 1, #list do
        local p = list[li]
        if p.x and players[p.src] == p then
            local dx, dy = p.x - p.evalX, p.y - p.evalY
            local moved2 = dx * dx + dy * dy
            local sig = p.evalSig
            if versionsChanged or p.ckey ~= p.evalKey then sig = neighbourSignature(p) end
            -- ré-évaluation forcée étalée : calée sur l'id du joueur (jamais synchronisée)
            local force = (tickNo + p.src) % cfg.forceEvalEvery == 0
                or (p.retryAt and p.retryAt <= now) or p.more
            if force or moved2 > moveT2 or p.bucket ~= p.evalBucket or sig ~= p.evalSig then
                p.retryAt = nil
                evalPlayer(p, now)
                maybeYield(true)
                p.evalX, p.evalY, p.evalBucket, p.evalTick, p.evalKey = p.x, p.y, p.bucket, tickNo, p.ckey
                -- nos propres mises en file ne modifient pas les versions de chunk :
                -- pas de ré-évaluation en boucle
                p.evalSig = sig
                evaluated = evaluated + 1
            end
            maybeYield()
        end
    end
    Streamer.stats.evaluated = evaluated
    ph.eval = ph.eval + (U.nowMs() - tp - (slicer.waited - w1))
    local w2 = slicer.waited

    tp = U.nowMs()
    liveMaintenance(tickNo)
    ph.live = ph.live + (U.nowMs() - tp - (slicer.waited - w2))
    tp = U.nowMs()
    if tickNo % 10 == 0 and Store.liveCount > 0 then dupeSweep(tickNo) end
    ph.sweep = ph.sweep + (U.nowMs() - tp)
    if tickNo % 60 == 0 then CreateThread(rebuildForeignPlates) end

    local dt = U.nowMs() - t0 - slicer.waited
    Streamer.stats.lastTickMs = dt
    if dt > Streamer.stats.maxTickMs then Streamer.stats.maxTickMs = dt end
end

function Streamer.start()
    initConnected()
    CreateThread(rebuildForeignPlates)
    CreateThread(function()
        while true do
            local started = GetGameTimer()
            local ok, err = pcall(tick)
            if not ok then U.warn('streamer : %s', tostring(err)) end
            -- le tick est étalé : on attend le reste de l'intervalle
            Wait(math.max(cfg.tickInterval - (GetGameTimer() - started), 200))
        end
    end)
    CreateThread(function()
        while true do
            Wait(cfg.queueInterval)
            if hsize > 0 then
                local ok, err = pcall(processQueue)
                if not ok then U.warn('file de spawn : %s', tostring(err)) end
            end
        end
    end)
end

return Streamer
