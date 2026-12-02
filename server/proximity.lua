--[[
    Proximity : suivi des joueurs pour le streamer.

      - liste des joueurs tenue par événements (pas de GetPlayers() à chaque tick)
      - position, chunk et bucket de chaque joueur (relus à chaque tick, un tick
        sur deux pour un joueur immobile)
      - index joueurs par chunk → distance au joueur le plus proche
      - chunks « proches d'un joueur » (despawn) recalculés seulement quand un
        joueur change de chunk ou de bucket
]]
local config = require 'config.server'
local U = require 'shared.utils'

local cfg = config.Streaming
local floor, HUGE = math.floor, math.huge
local chunkSize = config.Chunks.size

local Proximity = {
    players = {},      -- src -> { src, x, y, ckey, cx, cy, bucket, still, eval* (streamer) }
    layoutChanged = true, -- un joueur a changé de chunk/bucket, est arrivé ou parti
    moveEpoch = 0,     -- incrémenté quand un joueur a bougé (> 1 m) : distances en cache périmées
}

local players = Proximity.players
local playerIndex = {} -- bucket -> chunkKey -> { p, ... }
local connected = {}   -- src -> true
local connectedList, listDirty = {}, true -- liste reconstruite seulement à une arrivée / un départ

-------------------------------------------------------------------------------
-- Anneaux de chunks voisins : clé(cx+dx, cy+dy) = clé(cx, cy) + dx*65536 + dy,
-- décalages précalculés (évite des milliers d'appels à U.chunkKey par tick).
-------------------------------------------------------------------------------
local function ringOffsets(ring)
    local out = {}
    for dx = -ring, ring do
        for dy = -ring, ring do out[#out + 1] = dx * 65536 + dy end
    end
    return out
end

Proximity.spawnRing = U.ringFor(cfg.spawnRadius)
Proximity.despawnRing = U.ringFor(cfg.despawnRadius)
Proximity.spawnOffsets = ringOffsets(Proximity.spawnRing)
Proximity.despawnOffsets = ringOffsets(Proximity.despawnRing)

-------------------------------------------------------------------------------
-- Connexions
-------------------------------------------------------------------------------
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
        Proximity.layoutChanged = true
    end
end

AddEventHandler('playerJoining', function()
    connected[tonumber(source)] = true
    listDirty = true
end)

AddEventHandler('playerDropped', function()
    local src = tonumber(source)
    if src then
        connected[src] = nil
        listDirty = true
        dropPlayer(src)
    end
end)

--- Joueurs déjà connectés au démarrage de la ressource.
function Proximity.start()
    for _, id in ipairs(GetPlayers()) do connected[tonumber(id)] = true end
    listDirty = true
end

-------------------------------------------------------------------------------
-- Rafraîchissement (une fois par tick du streamer)
-------------------------------------------------------------------------------
--- Relit position, chunk et bucket des joueurs. yield(true) : appelé tous les 8 joueurs.
function Proximity.refresh(tickNo, yield)
    local anyMoved = false
    if listDirty then
        connectedList, listDirty = {}, false
        for src in pairs(connected) do connectedList[#connectedList + 1] = src end
    end
    local srcs = connectedList -- copie de fait : une arrivée remplace la liste, ne la modifie pas
    for si = 1, #srcs do
        local src = srcs[si]
        local known = players[src]
        -- joueur immobile depuis 2 lectures : relu un tick sur 2 (décalé par joueur)
        local skip = known and (known.still or 0) >= 2 and (src + tickNo) % 2 == 1 and known.ckey
        if not skip then
            local ped = connected[src] and GetPlayerPed(src)
            if ped and ped ~= 0 then
                local c = GetEntityCoords(ped)
                local p = players[src]
                if not p then
                    p = { src = src, bucket = GetPlayerRoutingBucket(src) }
                    players[src] = p
                    Proximity.layoutChanged = true
                elseif (src + tickNo) % 4 == 0 then
                    p.bucket = GetPlayerRoutingBucket(src) -- change rarement : relu un tick sur 4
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
                    Proximity.layoutChanged = true
                end
            elseif players[src] then
                dropPlayer(src) -- plus de ped (chargement, changement de personnage…)
            end
        end
        if si & 7 == 0 then yield(true) end
    end
    if anyMoved or Proximity.layoutChanged then Proximity.moveEpoch = Proximity.moveEpoch + 1 end
end

-------------------------------------------------------------------------------
-- Requêtes
-------------------------------------------------------------------------------
--- Distance² au joueur le plus proche (même bucket), parmi les chunks de l'anneau
--- de spawn (forDespawn = false) ou de despawn (forDespawn = true).
function Proximity.nearestD2(x, y, bucket, forDespawn)
    local b = playerIndex[bucket]
    if not b then return HUGE end
    local offsets = forDespawn and Proximity.despawnOffsets or Proximity.spawnOffsets
    local key = (floor(x / chunkSize) + 32768) * 65536 + (floor(y / chunkSize) + 32768)
    local best = HUGE
    for i = 1, #offsets do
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

-- Chunks « proches d'un joueur » (par bucket) : un véhicule hors de ces chunks est
-- forcément au-delà de despawnRadius (anneau = ceil(despawnRadius / taille de chunk)).
local nearChunks = {}

--- Le chunk est-il proche d'au moins un joueur ?
function Proximity.isNear(bucket, ckey)
    local b = nearChunks[bucket]
    return b ~= nil and b[ckey] == true
end

--- Recalcule les chunks proches si la disposition des joueurs a changé.
--- Renvoie la liste des { bucket, clé } qui NE sont PLUS proches, ou nil si rien n'a changé.
function Proximity.updateNearChunks()
    if not Proximity.layoutChanged then return nil end
    Proximity.layoutChanged = false
    local old = nearChunks
    nearChunks = {}
    local offsets = Proximity.despawnOffsets
    for _, p in pairs(players) do
        if p.ckey then
            local b = nearChunks[p.bucket]
            if not b then b = {} nearChunks[p.bucket] = b end
            for i = 1, #offsets do b[p.ckey + offsets[i]] = true end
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

return Proximity
