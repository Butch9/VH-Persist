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
    stats = { lastTickMs = 0, maxTickMs = 0, evaluated = 0, ticks = 0, queuePeak = 0 },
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
local despawnRing = U.ringFor(cfg.despawnRadius)

-------------------------------------------------------------------------------
-- File de spawn : tas binaire min sur d2 (entrées paresseuses invalidées par seq)
-------------------------------------------------------------------------------
local heap, hsize, seqCounter = {}, 0, 0

local function hpush(d2, id, seq)
    hsize = hsize + 1
    local i = hsize
    heap[i] = { d2, id, seq }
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

local function enqueue(rec, d2)
    seqCounter = seqCounter + 1
    rec.spawnState = 'queued'
    rec.queueSeq = seqCounter
    hpush(d2, rec.id, seqCounter)
    if hsize > Streamer.stats.queuePeak then Streamer.stats.queuePeak = hsize end
end

function Streamer.queueSize()
    return hsize
end

-------------------------------------------------------------------------------
-- Joueurs
-------------------------------------------------------------------------------
local players = {}      -- src -> état
local playerIndex = {}  -- bucket -> chunkKey -> { p, ... } (reconstruit à chaque tick)

AddEventHandler('playerDropped', function()
    players[tonumber(source)] = nil
end)

local function neighbourSignature(p)
    local b = Store.chunks[p.bucket]
    if not b then return 0 end
    local sig = 0
    for dx = -spawnRing, spawnRing do
        for dy = -spawnRing, spawnRing do
            local c = b[U.chunkKey(p.cx + dx, p.cy + dy)]
            if c then sig = sig + c.version end
        end
    end
    return sig
end

--- Distance² au joueur le plus proche (même bucket) via l'index par chunk.
local function nearestPlayerD2(x, y, bucket, ring)
    local b = playerIndex[bucket]
    if not b then return math.huge end
    local cx, cy = U.chunkOf(x, y)
    local best = math.huge
    for dx = -ring, ring do
        for dy = -ring, ring do
            local list = b[U.chunkKey(cx + dx, cy + dy)]
            if list then
                for i = 1, #list do
                    local d = U.dist2(list[i].x, list[i].y, x, y)
                    if d < best then best = d end
                end
            end
        end
    end
    return best
end
Streamer.nearestPlayerD2 = nearestPlayerD2

local function refreshPlayers()
    playerIndex = {}
    local list = GetPlayers()
    local seen = {}
    for i = 1, #list do
        local src = tonumber(list[i])
        local ped = GetPlayerPed(src)
        if src and ped and ped ~= 0 then
            local c = GetEntityCoords(ped)
            local p = players[src]
            if not p then
                p = { src = src, evalX = math.huge, evalY = math.huge, evalSig = -1, evalBucket = -1, evalTick = 0 }
                players[src] = p
            end
            p.x, p.y = c.x, c.y
            p.cx, p.cy = U.chunkOf(c.x, c.y)
            p.bucket = GetPlayerRoutingBucket(src)
            seen[src] = true

            local b = playerIndex[p.bucket]
            if not b then b = {} playerIndex[p.bucket] = b end
            local key = U.chunkKey(p.cx, p.cy)
            local cell = b[key]
            if not cell then cell = {} b[key] = cell end
            cell[#cell + 1] = p
        end
    end
    for src in pairs(players) do
        if not seen[src] then players[src] = nil end
    end
end

-------------------------------------------------------------------------------
-- Évaluation du spawn autour d'un joueur
-------------------------------------------------------------------------------
local sortByD2 = function(a, b) return a[1] < b[1] end

local function evalPlayer(p, now)
    local b = Store.chunks[p.bucket]
    if not b then return end
    local candidates, liveNear = {}, 0

    for dx = -spawnRing, spawnRing do
        for dy = -spawnRing, spawnRing do
            local c = b[U.chunkKey(p.cx + dx, p.cy + dy)]
            if c and c.count > 0 then
                for id in pairs(c.ids) do
                    local rec = records[id]
                    if rec then
                        local d2 = U.dist2(p.x, p.y, rec.x, rec.y)
                        if d2 <= spawnR2 then
                            local st = rec.spawnState
                            if st == 'data' then
                                if not rec.retryAt or rec.retryAt <= now then
                                    candidates[#candidates + 1] = { d2, rec }
                                elseif not p.retryAt or rec.retryAt < p.retryAt then
                                    -- ré-évaluer ce joueur quand le délai de réessai sera écoulé
                                    p.retryAt = rec.retryAt
                                end
                            else
                                -- en jeu, en cours, ou en attente de vérification ('hold') :
                                -- la place reste réservée
                                liveNear = liveNear + 1
                            end
                        end
                    end
                end
            end
        end
    end

    local room = cfg.maxPerPlayer - liveNear
    if room <= 0 or #candidates == 0 then return end
    table.sort(candidates, sortByD2)
    for i = 1, math.min(room, #candidates) do
        enqueue(candidates[i][2], candidates[i][1])
    end
end

-------------------------------------------------------------------------------
-- Anti-doublon avant spawn
-------------------------------------------------------------------------------
local plateMap, plateMapAt = {}, -math.huge

--- Plaques des véhicules NON persistés en jeu (cache 2 s : GetAllVehicles est coûteux).
local function getPlateMap()
    local now = GetGameTimer()
    if now - plateMapAt < 2000 then return plateMap end
    plateMapAt = now
    plateMap = {}
    local vehicles = GetAllVehicles()
    for i = 1, #vehicles do
        local veh = vehicles[i]
        if not Store.byEntity[veh] then
            local plate = U.normalizePlate(GetVehicleNumberPlateText(veh))
            if plate and plate ~= '' then plateMap[plate] = veh end
        end
    end
    return plateMap
end

-- Un véhicule créé par une autre ressource invalide le cache des plaques,
-- immédiatement puis 1 s plus tard (le temps que sa plaque soit définie).
AddEventHandler('entityCreated', function(entity)
    if GetEntityType(entity) ~= 2 then return end
    plateMapAt = -math.huge
    SetTimeout(1000, function()
        if not Store.byEntity[entity] then plateMapAt = -math.huge end
    end)
end)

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
    local other = getPlateMap()[rec.plate]
    if other and DoesEntityExist(other) and not Store.byEntity[other]
        and U.normalizePlate(GetVehicleNumberPlateText(other)) == rec.plate then
        if rec.vehicleId then
            -- sorti du garage entre-temps : l'entité vivante gagne, on lui transfère la persistance
            Bridge.logs.log(0, 'anti-dupe', ('véhicule %s (%s) déjà en jeu : persistance transférée'):format(rec.id, rec.plate))
            Persist.unregister(rec.id, 'superseded')
            Persist.register(other, { preferNew = true })
        else
            Bridge.logs.log(0, 'anti-dupe', ('véhicule staff %s : plaque %s déjà utilisée en jeu, spawn reporté'):format(rec.id, rec.plate))
            rec.retryAt = GetGameTimer() + 60000
            rec.spawnState = 'data'
        end
        return false
    end
    return true
end

-------------------------------------------------------------------------------
-- Consommation de la file
-------------------------------------------------------------------------------
local inflight = 0

local function worker(rec)
    local ok, err = pcall(function()
        if not preSpawnChecks(rec) then
            if not rec.removed and rec.spawnState == 'spawning' then
                rec.spawnState = 'data'
            end
            return
        end
        Spawner.spawn(rec)
    end)
    inflight = inflight - 1
    if not ok then
        U.warn('spawn du véhicule %s : %s', rec.id, tostring(err))
        if not rec.removed and (rec.spawnState == 'spawning' or rec.spawnState == 'queued') then
            rec.spawnState = 'data'
            rec.retryAt = GetGameTimer() + cfg.retryDelay
        end
    end
end

local function processQueue()
    local budget = cfg.spawnBudget
    while budget > 0 and hsize > 0
        and inflight < cfg.maxInflight
        and Store.liveCount + inflight < cfg.maxSpawned do
        local entry = hpop()
        local rec = records[entry[2]]
        if rec and rec.spawnState == 'queued' and rec.queueSeq == entry[3] then
            if nearestPlayerD2(rec.x, rec.y, rec.bucket, spawnRing) <= recheckR2 then
                budget = budget - 1
                inflight = inflight + 1
                rec.spawnState = 'spawning'
                CreateThread(function() worker(rec) end)
            else
                rec.spawnState = 'data' -- le joueur est reparti
            end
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
    local map = getPlateMap()
    for id in pairs(Store.live) do
        local rec = records[id]
        local other = rec and rec.spawnState == 'live' and map[rec.plate]
        if other and not sweepRejected[other] and DoesEntityExist(other) and not Store.byEntity[other]
            and U.normalizePlate(GetVehicleNumberPlateText(other)) == rec.plate then
            sweepRejected[other] = true
            CreateThread(function()
                local ok = Persist.register(other, { preferNew = true })
                if ok then sweepRejected[other] = nil end
            end)
        end
    end
end

local function liveMaintenance()
    for id, entity in pairs(Store.live) do
        local rec = records[id]
        if rec and rec.spawnState == 'live' and DoesEntityExist(entity) then
            local c = GetEntityCoords(entity)
            local oldBucket = rec.bucket
            local moved = Store.setPosition(rec, c.x, c.y, c.z, GetEntityHeading(entity), GetEntityRoutingBucket(entity))

            -- Entré dans un shell / une zone exclue : la persistance s'arrête, l'entité reste
            local excluded = (moved > 0.05 or rec.bucket ~= oldBucket) and Exclusions.check(c.x, c.y, c.z, rec.bucket)
            if excluded then
                Bridge.logs.log(0, 'exclusion', ('véhicule %s (%s) entré dans « %s » : persistance retirée'):format(rec.id, rec.plate, excluded))
                Persist.unregister(rec.id, 'excluded:' .. excluded)
            elseif moved > 0.05 then
                Streamer.onLiveMoved(rec, entity, moved)
            elseif rec.unattendedMove then
                -- immobile depuis un tick : on récupère l'état complet (dégâts du remorquage…)
                rec.unattendedMove = nil
                CreateThread(function() Saver.requestSnapshot(rec) end)
            end

            if not rec.removed and (not rec.despawnBackoff or rec.despawnBackoff <= GetGameTimer())
                and nearestPlayerD2(rec.x, rec.y, rec.bucket, despawnRing) > despawnR2 then
                rec.spawnState = 'despawning'
                CreateThread(function() Spawner.despawn(rec) end)
            end
        end
    end
end

-------------------------------------------------------------------------------
-- Boucles
-------------------------------------------------------------------------------
local function tick()
    local t0 = U.nowMs()
    local now = GetGameTimer()
    local tickNo = Streamer.stats.ticks + 1
    Streamer.stats.ticks = tickNo

    refreshPlayers()

    -- Le temps passé dans Wait(0) (étalement) n'est pas compté dans la mesure
    local waited = 0
    local evaluated = 0
    for _, p in pairs(players) do
        if p.x then
            local moved2 = U.dist2(p.x, p.y, p.evalX, p.evalY)
            local sig = neighbourSignature(p)
            -- ré-évaluation forcée étalée : chaque joueur a son propre compteur
            local force = tickNo - p.evalTick >= cfg.forceEvalEvery
                or (p.retryAt and p.retryAt <= now)
            if force or moved2 > moveT2 or p.bucket ~= p.evalBucket or sig ~= p.evalSig then
                p.retryAt = nil
                evalPlayer(p, now)
                p.evalX, p.evalY, p.evalBucket, p.evalTick = p.x, p.y, p.bucket, tickNo
                -- nos propres mises en file ne modifient pas les versions de chunk :
                -- pas de ré-évaluation en boucle
                p.evalSig = sig
                evaluated = evaluated + 1
                -- étale la charge sur plusieurs frames si beaucoup de joueurs bougent
                if evaluated % 8 == 0 then
                    local w0 = U.nowMs()
                    Wait(0)
                    waited = waited + (U.nowMs() - w0)
                end
            end
        end
    end
    Streamer.stats.evaluated = evaluated

    liveMaintenance()
    if tickNo % 10 == 0 and Store.liveCount > 0 then dupeSweep(tickNo) end

    local dt = U.nowMs() - t0 - waited
    Streamer.stats.lastTickMs = dt
    if dt > Streamer.stats.maxTickMs then Streamer.stats.maxTickMs = dt end
end

function Streamer.start()
    CreateThread(function()
        while true do
            Wait(cfg.tickInterval)
            local ok, err = pcall(tick)
            if not ok then U.warn('streamer : %s', tostring(err)) end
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
