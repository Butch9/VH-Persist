--[[
    Store : état en mémoire, source de vérité pendant le runtime (la base n'est
    que le stockage froid, alimenté par server/saver.lua).

    Record — métadonnées légères, toujours en RAM :
      id, vehicleId, citizenid, plate, model, hash, vtype,
      x, y, z, h, cx, cy, ckey, cell, bucket, flags, propsHash, lastInteraction
    Record — champs de runtime (jamais en base) :
      entity, netId, spawnState, applied, dirty, hot, activeSinceSnap, ...

    spawnState (à modifier UNIQUEMENT via Store.setState) :
      'data'       véhicule uniquement en données
      'queued'     dans la file de spawn
      'spawning'   création de l'entité en cours
      'applying'   entité créée, props en cours d'application
      'live'       entité en jeu, props appliquées
      'despawning' sauvegarde + suppression en cours
      'hold'       en attente d'une vérification (suppression externe…)

    Index :
      chunks[bucket][ckey] = { ids, count, version, data, dataCount, nonData, cells }
        - data / dataCount : véhicules « en données » (candidats au spawn)
        - nonData          : véhicules en jeu, en file ou en attente (places réservées)
        - cells            : véhicules « en données » par cellule fine (Chunks.cellSize)
        - version          : incrémentée à chaque changement (signature des joueurs)
      live / liveSlices / hot : véhicules en jeu, répartis en tranches de lecture
    HeavyCache : props JSON + déformation, LRU. Les entrées des véhicules sales
    ou en jeu sont épinglées (jamais évincées).
]]
local config = require 'config.server'
local U = require 'shared.utils'

local Store = {
    -- false jusqu'à la fin du démarrage (server/main.lua) : tous les points d'entrée
    -- (events réseau, callbacks, exports, commandes) refusent le travail avant.
    ready = false,
    records = {},     -- id -> rec
    count = 0,
    byPlate = {},     -- plate -> id
    byVehicleId = {}, -- player_vehicles.id -> id
    byCitizen = {},   -- citizenid -> { [id] = true } (menu « Mes véhicules », exports)
    byEntity = {},    -- entity -> id (véhicules en jeu)
    live = {},        -- id -> entity
    liveCount = 0,
    -- véhicules en jeu répartis en tranches (lecture étalée des véhicules garés)
    coldEvery = math.max(config.Streaming.coldPollEvery, 1),
    liveSlices = {},  -- tranche -> { [id] = true }
    liveSlot = {},    -- id -> tranche
    hot = {},         -- id -> true (véhicules en mouvement, relus à chaque tick)
    chunks = {},      -- bucket -> chunkKey -> chunk (voir en-tête)
    chunkVersion = 0, -- somme de toutes les versions (détection rapide d'un changement)
    maxId = 0,        -- plus grand id chargé (parcours par id, sans pairs)
}

-- Bits de la colonne flags (définis dans shared/utils.lua, communs au client)
Store.F = U.FLAGS

-- Bits « dirty »
Store.D = {
    META   = 1,
    PROPS  = 2,
    DEFORM = 4,
}

-------------------------------------------------------------------------------
-- Index spatial
-------------------------------------------------------------------------------
local floor = math.floor
local chunkSize = config.Chunks.size
local cellsPerSide = math.max(1, math.ceil(chunkSize / config.Chunks.cellSize))
Store.cellSize, Store.cellsPerSide = chunkSize / cellsPerSide, cellsPerSide

local function getChunk(bucket, key, create)
    local b = Store.chunks[bucket]
    if not b then
        if not create then return nil end
        b = {}
        Store.chunks[bucket] = b
    end
    local c = b[key]
    if not c and create then
        c = { ids = {}, count = 0, version = 0, data = {}, dataCount = 0, nonData = 0, cells = {} }
        b[key] = c
    end
    return c
end
Store.getChunk = getChunk

local function bump(c)
    c.version = c.version + 1
    Store.chunkVersion = Store.chunkVersion + 1
end

--- Cellule fine du record dans son chunk.
local function cellOf(rec)
    local lx = floor((rec.x - rec.cx * chunkSize) / Store.cellSize)
    local ly = floor((rec.y - rec.cy * chunkSize) / Store.cellSize)
    lx = math.min(math.max(lx, 0), cellsPerSide - 1)
    ly = math.min(math.max(ly, 0), cellsPerSide - 1)
    return lx * cellsPerSide + ly
end

--- Ajoute le record aux véhicules « en données » du chunk (et à sa cellule).
local function addData(c, rec)
    c.data[rec.id] = true
    c.dataCount = c.dataCount + 1
    local k = cellOf(rec)
    rec.cell = k
    local set = c.cells[k]
    if not set then set = {} c.cells[k] = set end
    set[rec.id] = true
end

--- Retire le record des véhicules « en données » du chunk (et de sa cellule).
local function removeData(c, rec)
    c.data[rec.id] = nil
    c.dataCount = c.dataCount - 1
    local set = rec.cell and c.cells[rec.cell]
    if set then
        set[rec.id] = nil
        if next(set) == nil then c.cells[rec.cell] = nil end
    end
    rec.cell = nil
end

local function indexChunk(rec)
    local c = getChunk(rec.bucket, rec.ckey, true)
    if not c.ids[rec.id] then
        c.ids[rec.id] = true
        c.count = c.count + 1
        if rec.spawnState == 'data' then addData(c, rec) else c.nonData = c.nonData + 1 end
    end
    bump(c)
end

-- Les chunks vides sont conservés (quelques octets) pour que leur version
-- reste monotone : la signature des joueurs repose dessus.
local function unindexChunk(rec)
    local c = getChunk(rec.bucket, rec.ckey, false)
    if c and c.ids[rec.id] then
        c.ids[rec.id] = nil
        c.count = c.count - 1
        if c.data[rec.id] then removeData(c, rec) else c.nonData = c.nonData - 1 end
        bump(c)
    end
end

--- Change l'état de spawn d'un record en tenant à jour les compteurs du chunk.
--- Toute modification de rec.spawnState doit passer par ici.
function Store.setState(rec, state)
    local old = rec.spawnState
    rec.spawnState = state
    if (old == 'data') == (state == 'data') or rec.removed or not rec.ckey then return end
    local c = getChunk(rec.bucket, rec.ckey, false)
    if not c or not c.ids[rec.id] then return end
    if state == 'data' then
        if not c.data[rec.id] then
            addData(c, rec)
            c.nonData = c.nonData - 1
        end
    elseif c.data[rec.id] then
        removeData(c, rec)
        c.nonData = c.nonData + 1
    end
end

--- Signale aux joueurs voisins qu'un véhicule du chunk a changé (ex. redevenu « data »).
function Store.touch(rec)
    local c = getChunk(rec.bucket, rec.ckey, false)
    if c then bump(c) end
end

-------------------------------------------------------------------------------
-- Records
-------------------------------------------------------------------------------
function Store.add(rec)
    rec.cx, rec.cy = U.chunkOf(rec.x, rec.y)
    rec.ckey = U.chunkKey(rec.cx, rec.cy)
    rec.spawnState = rec.spawnState or 'data'
    rec.dirty = rec.dirty or 0
    rec.flags = rec.flags or 0
    rec.bucket = rec.bucket or 0

    if not Store.records[rec.id] then Store.count = Store.count + 1 end
    if rec.id > Store.maxId then Store.maxId = rec.id end
    Store.records[rec.id] = rec
    Store.byPlate[rec.plate] = rec.id
    if rec.vehicleId then Store.byVehicleId[rec.vehicleId] = rec.id end
    if rec.citizenid then
        local set = Store.byCitizen[rec.citizenid]
        if not set then set = {} Store.byCitizen[rec.citizenid] = set end
        set[rec.id] = true
    end
    indexChunk(rec)
end

local function unindexCitizen(rec)
    local set = rec.citizenid and Store.byCitizen[rec.citizenid]
    if set then
        set[rec.id] = nil
        if next(set) == nil then Store.byCitizen[rec.citizenid] = nil end
    end
end

--- Change le propriétaire indexé. Renvoie true si la valeur a changé (à sauvegarder).
function Store.setCitizen(rec, citizenid)
    if citizenid == rec.citizenid then return false end
    unindexCitizen(rec)
    rec.citizenid = citizenid
    if citizenid then
        local set = Store.byCitizen[citizenid]
        if not set then set = {} Store.byCitizen[citizenid] = set end
        set[rec.id] = true
    end
    return true
end

--- Ids des véhicules d'un propriétaire (table à ne pas modifier), ou nil.
function Store.idsOf(citizenid)
    return citizenid and Store.byCitizen[citizenid] or nil
end

function Store.get(id)
    return Store.records[id]
end

function Store.getByEntity(entity)
    local id = Store.byEntity[entity]
    return id and Store.records[id] or nil
end

function Store.getByPlate(plate)
    local id = Store.byPlate[plate]
    return id and Store.records[id] or nil
end

function Store.getByVehicleId(vehicleId)
    local id = Store.byVehicleId[vehicleId]
    return id and Store.records[id] or nil
end

--- Met à jour position/bucket ; ré-indexe si le chunk change. Renvoie la distance parcourue (2D).
function Store.setPosition(rec, x, y, z, h, bucket)
    -- défense en profondeur : une valeur non finie ferait échouer l'écriture en base
    if not (U.finite(x) and U.finite(y) and U.finite(z) and U.finite(h)) then return 0 end
    local moved = math.sqrt(U.dist2(rec.x, rec.y, x, y))
    bucket = bucket or rec.bucket
    local cx, cy = U.chunkOf(x, y)
    if cx ~= rec.cx or cy ~= rec.cy or bucket ~= rec.bucket then
        unindexChunk(rec)
        rec.cx, rec.cy, rec.ckey, rec.bucket = cx, cy, U.chunkKey(cx, cy), bucket
        rec.x, rec.y, rec.z, rec.h = x, y, z, h
        indexChunk(rec)
    else
        rec.x, rec.y, rec.z, rec.h = x, y, z, h
        -- véhicule « en données » déplacé dans son chunk : changer de cellule si besoin
        if rec.cell and rec.spawnState == 'data' and cellOf(rec) ~= rec.cell then
            local c = getChunk(rec.bucket, rec.ckey, false)
            if c then
                removeData(c, rec)
                addData(c, rec)
            end
        end
    end
    return moved
end

function Store.setLive(rec, entity)
    if rec.entity and rec.entity ~= entity then
        Store.byEntity[rec.entity] = nil
    end
    if not Store.live[rec.id] then
        Store.liveCount = Store.liveCount + 1
        local slot = rec.id % Store.coldEvery
        local set = Store.liveSlices[slot]
        if not set then set = {} Store.liveSlices[slot] = set end
        set[rec.id] = true
        Store.liveSlot[rec.id] = slot
    end
    rec.entity = entity
    Store.live[rec.id] = entity
    Store.byEntity[entity] = rec.id
end

function Store.clearLive(rec)
    if rec.entity then Store.byEntity[rec.entity] = nil end
    if Store.live[rec.id] then
        Store.live[rec.id] = nil
        Store.liveCount = Store.liveCount - 1
        local slot = Store.liveSlot[rec.id]
        if slot and Store.liveSlices[slot] then Store.liveSlices[slot][rec.id] = nil end
        Store.liveSlot[rec.id] = nil
    end
    Store.hot[rec.id] = nil
    rec.hot = nil
    rec.entity, rec.netId, rec.applied, rec.applyToken, rec.applyOwner = nil, nil, nil, nil, nil
end

function Store.remove(id)
    local rec = Store.records[id]
    if not rec then return nil end
    Store.clearLive(rec)
    unindexChunk(rec)
    Store.records[id] = nil
    Store.count = Store.count - 1
    if Store.byPlate[rec.plate] == id then Store.byPlate[rec.plate] = nil end
    if rec.vehicleId and Store.byVehicleId[rec.vehicleId] == id then Store.byVehicleId[rec.vehicleId] = nil end
    unindexCitizen(rec) -- rec.citizenid conservé (ex. notification du propriétaire après retrait)
    Store.dropHeavy(id)
    rec.removed = true
    return rec
end

-------------------------------------------------------------------------------
-- HeavyCache (LRU, liste doublement chaînée)
-------------------------------------------------------------------------------
local heavy = { map = {}, size = 0, head = nil, tail = nil, hits = 0, misses = 0 }
Store.heavyStats = heavy

local function unlink(node)
    if node.prev then node.prev.next = node.next else heavy.head = node.next end
    if node.next then node.next.prev = node.prev else heavy.tail = node.prev end
    node.prev, node.next = nil, nil
end

local function pushFront(node)
    node.next = heavy.head
    node.prev = nil
    if heavy.head then heavy.head.prev = node end
    heavy.head = node
    if not heavy.tail then heavy.tail = node end
end

local function isPinned(id)
    local rec = Store.records[id]
    if not rec then return false end
    return rec.dirty ~= 0 or rec.spawnState ~= 'data'
end

local function evict()
    local max = config.Cache.heavyMax
    local node = heavy.tail
    local scanned = 0
    while heavy.size > max and node and scanned < 64 do
        local prev = node.prev
        unlink(node)
        if isPinned(node.id) then
            pushFront(node) -- épinglé : remonte en tête, le prochain passage ne le revoit pas
        else
            heavy.map[node.id] = nil
            heavy.size = heavy.size - 1
        end
        node = prev
        scanned = scanned + 1
    end
end

--- Renvoie les données lourdes en cache (et les marque récemment utilisées).
function Store.getHeavy(id)
    local node = heavy.map[id]
    if not node then
        heavy.misses = heavy.misses + 1
        return nil
    end
    heavy.hits = heavy.hits + 1
    if heavy.head ~= node then
        unlink(node)
        pushFront(node)
    end
    return node.data
end

function Store.putHeavy(id, data)
    local node = heavy.map[id]
    if node then
        node.data = data
        if heavy.head ~= node then
            unlink(node)
            pushFront(node)
        end
        return
    end
    node = { id = id, data = data }
    heavy.map[id] = node
    heavy.size = heavy.size + 1
    pushFront(node)
    if heavy.size > config.Cache.heavyMax then evict() end
end

function Store.dropHeavy(id)
    local node = heavy.map[id]
    if not node then return end
    unlink(node)
    heavy.map[id] = nil
    heavy.size = heavy.size - 1
end

return Store
