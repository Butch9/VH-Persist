--[[
    Saver : stockage (RAM ↔ base), en write-behind.

    Un changement ne fait que poser des bits « dirty » sur le record
    (META = métadonnées, PROPS = props JSON, DEFORM = déformation). Un flush
    périodique, découpé dans le temps, regroupe les records sales dans des
    transactions. Les snapshots clients sont reçus par server/snapshots.lua.
]]
local config = require 'config.server'
local U = require 'shared.utils'
local Store = require 'server.store'
local DB = require 'server.db'
local Bridge = require 'bridge.server'

local F, D = Store.F, Store.D

local Saver = {
    dirtySet = {},  -- id -> true
    dirtyCount = 0,
    pendingDeletes = {}, -- id -> true : suppressions SQL en échec, rejouées au flush suivant
    -- id -> bits retirés du record par un flush en cours mais pas encore confirmés en base.
    -- Un arrêt (ou une erreur) pendant le flush ne les perd pas : flushAsync / restoreInflight.
    inflight = {},
    stopping = false,    -- arrêt de la ressource : plus aucun accès base bloquant
    stats = { flushes = 0, lastFlushMs = 0, lastFlushRecords = 0, lastFlushQueries = 0, failures = 0,
        quarantined = 0, deletesPending = 0 },
}

-- Nombre max de records par transaction (évite les transactions géantes)
local BATCH_RECORDS = 200
-- Un record qui échoue seul QUARANTINE_AFTER fois de suite est mis de côté QUARANTINE_MS
-- (il ne bloque plus les autres, il est retenté ensuite) et une alerte est journalisée.
local QUARANTINE_AFTER = 3
local QUARANTINE_MS = 600000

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

--- Suppression SQL en échec (Persist.unregister) : rejouée au prochain flush, sinon
--- le véhicule réapparaîtrait au redémarrage.
function Saver.deferDelete(id)
    if not Saver.pendingDeletes[id] then
        Saver.pendingDeletes[id] = true
        Saver.stats.deletesPending = Saver.stats.deletesPending + 1
    end
end

local function deleteQueries()
    local out, ids = {}, {}
    for id in pairs(Saver.pendingDeletes) do
        out[#out + 1] = { query = DB.Q.delete, values = { id } }
        ids[#ids + 1] = id
    end
    return out, ids
end

local function retryDeletes()
    if not next(Saver.pendingDeletes) then return true end
    local queries, ids = deleteQueries()
    if not DB.transaction(queries) then return false end
    for i = 1, #ids do Saver.pendingDeletes[ids[i]] = nil end
    Saver.stats.deletesPending = 0
    U.info('%d suppression(s) en attente rejouée(s)', #ids)
    return true
end

local function onRecordSaved(rec)
    Saver.inflight[rec.id] = nil
    if rec.saveFailures then
        rec.saveFailures, rec.quarantinedUntil = nil, nil
    end
end

local function onRecordFailed(rec, bits)
    Saver.inflight[rec.id] = nil
    Saver.markDirty(rec, bits)
    rec.saveFailures = (rec.saveFailures or 0) + 1
    if rec.saveFailures >= QUARANTINE_AFTER and not rec.quarantinedUntil then
        rec.quarantinedUntil = GetGameTimer() + QUARANTINE_MS
        Saver.stats.quarantined = Saver.stats.quarantined + 1
        Bridge.logs.log(0, 'save:failed', ('véhicule %s (%s) : %d échecs d\'écriture, mis de côté %d min'):format(
            rec.id, tostring(rec.plate), rec.saveFailures, QUARANTINE_MS // 60000))
    end
end

--- Remet « sales » les bits d'un flush interrompu (erreur Lua) : rien n'est perdu.
local function restoreInflight()
    for id, bits in pairs(Saver.inflight) do
        local rec = Store.records[id]
        if rec then Saver.markDirty(rec, bits) end
    end
    Saver.inflight = {}
end

-- Défense en profondeur : une position non finie ou hors plage ferait échouer la requête
-- (et, avant l'isolation des lots, tout le lot). Normalement impossible (Store.setPosition).
local function metaValid(rec)
    local z = U.finite(rec.z)
    return U.finite(rec.x) and U.finite(rec.y) and U.finite(rec.h) and z and z >= U.MIN_Z and z <= U.MAX_Z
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
    if ok then
        onRecordSaved(rec)
    else
        onRecordFailed(rec, bits)
        U.warn('échec d\'écriture du véhicule %s', rec.id)
    end
    return ok
end

--- Regroupe les records sales en lots et vide le set. Les requêtes sont construites
--- au moment de l'écriture (un record supprimé entre-temps est ignoré).
--- Renvoie { { {rec, bits}, ... }, ... }
--- slices = true : on cède la main régulièrement (flush périodique, sans pic)
local function collectBatches(slices)
    local batches, current = {}, nil
    -- copie des ids : le set peut être modifié pendant qu'on cède la main
    local ids, n = {}, 0
    for id in pairs(Saver.dirtySet) do n = n + 1 ids[n] = id end
    Saver.dirtySet = {}
    Saver.dirtyCount = 0
    local now = GetGameTimer()
    for i = 1, n do
        if slices and i % 20 == 0 then Wait(100) end -- 200 fiches/s : pas de pic visible
        local id = ids[i]
        local rec = Store.records[id]
        if rec and not rec.removed and rec.dirty ~= 0 then
            if rec.quarantinedUntil and rec.quarantinedUntil > now and not Saver.stopping then
                Saver.markDirty(rec, 0) -- mis de côté : reste sale, retenté plus tard
            else
                if not current or #current >= BATCH_RECORDS then
                    current = {}
                    batches[#batches + 1] = current
                end
                local bits = rec.dirty
                rec.dirty = 0
                -- re-marqué pendant qu'on cédait la main : retiré du nouveau set (traité ici)
                clearDirtyEntry(id)
                if bits & D.META ~= 0 and not metaValid(rec) then
                    bits = bits & ~D.META -- props / déformation restent sauvegardées
                    if not rec.invalidMetaLogged then
                        rec.invalidMetaLogged = true
                        Bridge.logs.log(0, 'save:invalid', ('véhicule %s : position invalide, métadonnées non écrites'):format(id))
                    end
                end
                if bits ~= 0 then
                    Saver.inflight[id] = (Saver.inflight[id] or 0) | bits
                    current[#current + 1] = { rec, bits }
                end
            end
        end
    end
    return batches
end

--- Requêtes d'une liste de { rec, bits } (records supprimés ignorés).
local function batchQueries(items)
    local queries = {}
    for i = 1, #items do
        local rec = items[i][1]
        if not rec.removed then Saver.buildQueries(rec, items[i][2], queries) end
    end
    return queries
end

local flushing = false

local function doFlush(slices)
    local t0 = U.nowMs()
    local allOk = retryDeletes()
    local batches = collectBatches(slices)
    local records, queries = 0, 0

    for i = 1, #batches do
        local items = batches[i]
        local q = batchQueries(items)
        if DB.transaction(q) then
            records = records + #items
            queries = queries + #q
            for j = 1, #items do onRecordSaved(items[j][1]) end
        else
            -- Un seul record fautif ne doit pas bloquer les autres : écriture un par un
            allOk = false
            Saver.stats.failures = Saver.stats.failures + 1
            local failedHere = 0
            for j = 1, #items do
                local rec, bits = items[j][1], items[j][2]
                if rec.removed then
                    Saver.inflight[rec.id] = nil
                else
                    local one = {}
                    Saver.buildQueries(rec, bits, one)
                    if DB.transaction(one) then
                        records = records + 1
                        queries = queries + #one
                        onRecordSaved(rec)
                    else
                        failedHere = failedHere + 1
                        onRecordFailed(rec, bits)
                    end
                end
                if slices and j % 20 == 0 then Wait(0) end
            end
            U.warn('flush : échec d\'un lot de %d véhicules, %d en échec après écriture un par un (nouvel essai au prochain flush)',
                #items, failedHere)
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
    if Saver.dirtyCount == 0 and not next(Saver.pendingDeletes) then return true end
    flushing = true
    local ok, res = pcall(doFlush, slices)
    flushing = false
    if not ok then
        restoreInflight()
        U.warn('flush : %s', tostring(res))
        return false
    end
    return res
end

--- Flush non bloquant (arrêt de la ressource : on ne peut plus attendre).
--- Chaque record part dans sa propre transaction : un record fautif ne fait pas perdre les autres.
function Saver.flushAsync()
    local sent = 0
    -- bits d'un flush périodique en cours (il mourra avec la ressource) + tout record sale
    -- qui ne serait pas dans le set : rien n'est oublié
    restoreInflight()
    for _, rec in pairs(Store.records) do
        if rec.dirty ~= 0 and not rec.removed then Saver.markDirty(rec, 0) end
    end
    local deletes = deleteQueries()
    if #deletes > 0 then
        DB.transactionAsync(deletes)
        sent = sent + 1
    end
    local batches = collectBatches()
    for i = 1, #batches do
        local items = batches[i]
        for j = 1, #items do
            local one = {}
            Saver.buildQueries(items[j][1], items[j][2], one)
            if #one > 0 then
                DB.transactionAsync(one)
                sent = sent + 1
            end
            Saver.inflight[items[j][1].id] = nil -- envoyé (résultat non attendu)
        end
    end
    return sent
end

function Saver.start()
    U.every('flush', config.Save.flushInterval * 1000, function()
        Saver.flush(true) -- découpé : pas de pic
    end)
end

-------------------------------------------------------------------------------
-- Lecture de l'état connu du serveur / chargement des données lourdes
-------------------------------------------------------------------------------
--- Met à jour position/bucket/verrou/moteur depuis les natifs serveur (verrou : état de
--- l'adaptateur clés). Renvoie la distance parcourue et si des flags ont changé.
function Saver.readServerState(rec, entity)
    local coords = GetEntityCoords(entity)
    local heading = GetEntityHeading(entity)
    local bucket = GetEntityRoutingBucket(entity)
    local moved = Store.setPosition(rec, coords.x, coords.y, coords.z, heading, bucket)

    local flags = U.setFlag(rec.flags, F.LOCKED, Bridge.keys.isLocked(entity))
    -- Moteur laissé allumé sans conducteur : aucun snapshot client ne le signale (la
    -- surveillance « moteur coupé » ne tourne qu'en conduisant). Lu ici, il est enregistré
    -- aussi au despawn par éloignement.
    -- côté serveur, le natif renvoie 1 / false (pas true) : tester la valeur, pas « == true »
    local running = GetIsVehicleEngineRunning(entity)
    flags = U.setFlag(flags, F.ENGINE, running == true or running == 1)
    local flagsChanged = flags ~= rec.flags
    rec.flags = flags
    return moved, flagsChanged
end

--- Données lourdes du véhicule (cache LRU, sinon base). Bloquant en cas d'absence du cache.
--- Renvoie nil pendant l'arrêt de la ressource si les données ne sont pas en cache
--- (un accès base bloquerait le flush d'arrêt : le callback ne reviendrait jamais).
function Saver.ensureHeavy(rec)
    local heavy = Store.getHeavy(rec.id)
    if heavy then return heavy end
    if Saver.stopping then return nil end
    heavy = DB.loadHeavy(rec.id)
    rec.deformHash = heavy.deform and U.toSigned32(GetHashKey(heavy.deform)) or 0
    Store.putHeavy(rec.id, heavy)
    return heavy
end

return Saver
