--[[
    Saver : stockage (RAM ↔ base), en write-behind.

    Un changement ne fait que poser des bits « dirty » sur le record
    (META = métadonnées, PROPS = props JSON, DEFORM = déformation). Un flush
    périodique, découpé dans le temps, regroupe les records sales dans des
    transactions. Les snapshots clients sont reçus par server/snapshots.lua.
]]
local config = require 'config'
local U = require 'shared.utils'
local Store = require 'server.store'
local DB = require 'server.db'

local F, D = Store.F, Store.D

local Saver = {
    dirtySet = {},  -- id -> true
    dirtyCount = 0,
    stats = { flushes = 0, lastFlushMs = 0, lastFlushRecords = 0, lastFlushQueries = 0, failures = 0 },
}

-- Nombre max de records par transaction (évite les transactions géantes)
local BATCH_RECORDS = 200

-------------------------------------------------------------------------------
-- Écriture
-------------------------------------------------------------------------------
--- Ajoute à `out` les requêtes correspondant aux bits sales de `rec`.
function Saver.buildQueries(rec, bits, out)
    if bits & D.META ~= 0 then
        out[#out + 1] = { query = DB.Q.updateMeta, values = DB.metaParams(rec) }
    end
    if bits & (D.PROPS | D.DEFORM) ~= 0 then
        local heavy = Store.getHeavy(rec.id)
        if heavy then
            if bits & D.PROPS ~= 0 and heavy.props then
                out[#out + 1] = { query = DB.Q.upsertProps, values = { rec.id, heavy.props } }
            end
            if bits & D.DEFORM ~= 0 then
                if heavy.deform then
                    out[#out + 1] = { query = DB.Q.upsertDeform, values = { rec.id, heavy.dversion or 1, heavy.deform } }
                else
                    out[#out + 1] = { query = DB.Q.deleteDeform, values = { rec.id } }
                end
            end
        end
    end
end

function Saver.markDirty(rec, bits)
    if rec.removed then return end
    rec.dirty = rec.dirty | bits
    if not Saver.dirtySet[rec.id] then
        Saver.dirtySet[rec.id] = true
        Saver.dirtyCount = Saver.dirtyCount + 1
    end
end

local function clearDirtyEntry(id)
    if Saver.dirtySet[id] then
        Saver.dirtySet[id] = nil
        Saver.dirtyCount = Saver.dirtyCount - 1
    end
end

--- Écrit immédiatement un record (ForceSave). Bloquant.
function Saver.flushRecord(rec)
    local bits = rec.dirty
    if bits == 0 or rec.removed then return true end
    rec.dirty = 0
    clearDirtyEntry(rec.id)
    local queries = {}
    Saver.buildQueries(rec, bits, queries)
    local ok = DB.transaction(queries)
    if not ok then
        Saver.markDirty(rec, bits)
        U.warn('échec d\'écriture du véhicule %s', rec.id)
    end
    return ok
end

--- Construit les lots de requêtes à partir des records sales et vide le set.
--- Renvoie { { queries = {...}, recs = { {rec, bits}, ... } }, ... }
--- slices = true : on cède la main régulièrement (flush périodique, sans pic)
local function collectBatches(slices)
    local batches, current = {}, nil
    -- copie des ids : le set peut être modifié pendant qu'on cède la main
    local ids, n = {}, 0
    for id in pairs(Saver.dirtySet) do n = n + 1 ids[n] = id end
    Saver.dirtySet = {}
    Saver.dirtyCount = 0
    for i = 1, n do
        if slices and i % 20 == 0 then Wait(100) end -- 200 fiches/s : pas de pic visible
        local id = ids[i]
        local rec = Store.records[id]
        if rec and not rec.removed and rec.dirty ~= 0 then
            if not current or #current.recs >= BATCH_RECORDS then
                current = { queries = {}, recs = {} }
                batches[#batches + 1] = current
            end
            local bits = rec.dirty
            rec.dirty = 0
            -- re-marqué pendant qu'on cédait la main : retiré du nouveau set (traité ici)
            if Saver.dirtySet[id] then
                Saver.dirtySet[id] = nil
                Saver.dirtyCount = Saver.dirtyCount - 1
            end
            Saver.buildQueries(rec, bits, current.queries)
            current.recs[#current.recs + 1] = { rec, bits }
        end
    end
    return batches
end

local flushing = false

local function doFlush(slices)
    local t0 = U.nowMs()
    local batches = collectBatches(slices)
    local records, queries, allOk = 0, 0, true

    for i = 1, #batches do
        local batch = batches[i]
        local ok = DB.transaction(batch.queries)
        if ok then
            records = records + #batch.recs
            queries = queries + #batch.queries
        else
            allOk = false
            Saver.stats.failures = Saver.stats.failures + 1
            for j = 1, #batch.recs do
                local rec, bits = batch.recs[j][1], batch.recs[j][2]
                Saver.markDirty(rec, bits)
            end
            U.warn('flush : échec d\'une transaction de %d requêtes (nouvel essai au prochain flush)', #batch.queries)
        end
    end

    local st = Saver.stats
    st.flushes = st.flushes + 1
    st.lastFlushMs = U.nowMs() - t0
    st.lastFlushRecords, st.lastFlushQueries = records, queries
    if records > 0 then U.debug('flush : %d véhicule(s), %d requête(s) en %.1f ms', records, queries, st.lastFlushMs) end
    return allOk
end

--- Flush par lots (bloquant). En cas d'échec, les bits sont restaurés.
function Saver.flush(slices)
    if flushing then return false end
    if Saver.dirtyCount == 0 then return true end
    flushing = true
    local ok, res = pcall(doFlush, slices)
    flushing = false
    if not ok then
        U.warn('flush : %s', tostring(res))
        return false
    end
    return res
end

--- Flush non bloquant (arrêt de la ressource : on ne peut plus attendre).
function Saver.flushAsync()
    local batches = collectBatches()
    for i = 1, #batches do DB.transactionAsync(batches[i].queries) end
    return #batches
end

function Saver.start()
    CreateThread(function()
        while true do
            Wait(config.Save.flushInterval * 1000)
            Saver.flush(true) -- découpé : pas de pic
        end
    end)
end

-------------------------------------------------------------------------------
-- Lecture de l'état connu du serveur / chargement des données lourdes
-------------------------------------------------------------------------------
--- Met à jour position/bucket/verrou depuis les natifs serveur.
--- Renvoie la distance parcourue et si des flags ont changé.
function Saver.readServerState(rec, entity)
    local coords = GetEntityCoords(entity)
    local heading = GetEntityHeading(entity)
    local bucket = GetEntityRoutingBucket(entity)
    local moved = Store.setPosition(rec, coords.x, coords.y, coords.z, heading, bucket)

    local flags = U.setFlag(rec.flags, F.LOCKED, U.isLockedStatus(GetVehicleDoorLockStatus(entity)))
    local flagsChanged = flags ~= rec.flags
    rec.flags = flags
    return moved, flagsChanged
end

--- Données lourdes du véhicule (cache LRU, sinon base). Bloquant en cas d'absence du cache.
function Saver.ensureHeavy(rec)
    local heavy = Store.getHeavy(rec.id)
    if heavy then return heavy end
    heavy = DB.loadHeavy(rec.id)
    rec.deformHash = heavy.deform and GetHashKey(heavy.deform) or 0
    Store.putHeavy(rec.id, heavy)
    return heavy
end

return Saver
