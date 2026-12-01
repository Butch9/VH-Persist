--[[
    Saver : réception des snapshots, calcul du delta, écriture en base.

    Write-behind : un changement ne fait que poser des bits « dirty » sur le
    record (META = métadonnées, PROPS = props JSON, DEFORM = déformation).
    Un flush périodique regroupe tous les records sales dans des transactions.
    Delta : les props sont sérialisées en JSON canonique et comparées par hash ;
    un snapshot identique ne marque rien.
]]
local config = require 'config'
local U = require 'shared.utils'
local Store = require 'server.store'
local DB = require 'server.db'
local Bridge = require 'bridge.server'
local Security = require 'server.security'

local F, D = Store.F, Store.D

local Saver = {
    onSnapshot = nil, -- function(rec, entity, extra) : branchée par server/policies.lua
    dirtySet = {},  -- id -> true
    dirtyCount = 0,
    stats = { flushes = 0, lastFlushMs = 0, lastFlushRecords = 0, lastFlushQueries = 0, failures = 0, snapshots = 0, unchanged = 0 },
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
local function collectBatches()
    local batches, current = {}, nil
    for id in pairs(Saver.dirtySet) do
        local rec = Store.records[id]
        if rec and not rec.removed and rec.dirty ~= 0 then
            if not current or #current.recs >= BATCH_RECORDS then
                current = { queries = {}, recs = {} }
                batches[#batches + 1] = current
            end
            local bits = rec.dirty
            rec.dirty = 0
            Saver.buildQueries(rec, bits, current.queries)
            current.recs[#current.recs + 1] = { rec, bits }
        end
    end
    Saver.dirtySet = {}
    Saver.dirtyCount = 0
    return batches
end

local flushing = false

local doFlush

--- Flush par lots (bloquant). En cas d'échec, les bits sont restaurés.
function Saver.flush()
    if flushing then return false end
    if Saver.dirtyCount == 0 then return true end
    flushing = true
    local ok, res = pcall(doFlush)
    flushing = false
    if not ok then
        U.warn('flush : %s', tostring(res))
        return false
    end
    return res
end

doFlush = function()
    local t0 = U.nowMs()
    local batches = collectBatches()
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
            Saver.flush()
        end
    end)
end

-------------------------------------------------------------------------------
-- Lecture de l'état connu du serveur (repli quand aucun client ne répond)
-------------------------------------------------------------------------------
local function isLockedStatus(status)
    return status ~= 0 and status ~= 1
end

--- Met à jour position/bucket/verrou depuis les natifs serveur.
--- Renvoie la distance parcourue et si des flags ont changé.
function Saver.readServerState(rec, entity)
    local coords = GetEntityCoords(entity)
    local heading = GetEntityHeading(entity)
    local bucket = GetEntityRoutingBucket(entity)
    local moved = Store.setPosition(rec, coords.x, coords.y, coords.z, heading, bucket)

    local flags = U.setFlag(rec.flags, F.LOCKED, isLockedStatus(GetVehicleDoorLockStatus(entity)))
    local flagsChanged = flags ~= rec.flags
    rec.flags = flags
    return moved, flagsChanged
end

-------------------------------------------------------------------------------
-- Ingestion d'un snapshot client (déjà résolu : src autorisé, rec live)
-------------------------------------------------------------------------------
local function ensureHeavy(rec)
    local heavy = Store.getHeavy(rec.id)
    if heavy then return heavy end
    heavy = DB.loadHeavy(rec.id)
    rec.deformHash = heavy.deform and GetHashKey(heavy.deform) or 0
    Store.putHeavy(rec.id, heavy)
    return heavy
end
Saver.ensureHeavy = ensureHeavy

local interactionReasons = { exit = true, engine = true }

--- payload = { props = table, extra = table|nil, deform = string|false|nil }
function Saver.ingest(src, rec, entity, reason, payload)
    local props, why = Security.sanitizeProps(payload.props)
    if not props then
        Security.strike(src, 'props-invalid', ('véhicule %s : %s'):format(rec.id, tostring(why)))
        return false, 'bad_payload'
    end

    -- Cohérence plaque / modèle avec ce que le serveur sait (le serveur lit aussi la plaque réelle)
    local plate = U.normalizePlate(props.plate)
    local serverPlate = U.normalizePlate(GetVehicleNumberPlateText(entity))
    if plate ~= rec.plate or (serverPlate and serverPlate ~= '' and serverPlate ~= rec.plate) then
        Security.strike(src, 'incoherence', ('véhicule %s : plaque rapportée %s / en jeu %s ≠ %s'):format(
            rec.id, tostring(plate), tostring(serverPlate), rec.plate))
        return false, 'plate_mismatch'
    end
    if U.toSigned32(props.model) ~= rec.hash or U.toSigned32(GetEntityModel(entity)) ~= rec.hash then
        Security.strike(src, 'incoherence', ('véhicule %s : modèle rapporté %s ≠ %s'):format(rec.id, tostring(props.model), rec.hash))
        return false, 'model_mismatch'
    end
    props.model = rec.hash
    props.plate = rec.plate

    -- Carburant : la valeur serveur (statebag) fait foi si l'adaptateur en fournit une
    local fuel = Bridge.fuel.get(entity)
    if fuel then props.fuelLevel = U.round(fuel, 1) end

    local extra = type(payload.extra) == 'table' and payload.extra or {}
    local mileage = type(extra.mileage) == 'number' and extra.mileage >= 0 and extra.mileage < 1e8
        and U.round(extra.mileage, 1) or nil
    local stored = { p = props, x = { mileage = mileage } }
    local json = U.canonicalJson(stored)
    if #json > config.Security.maxPropsSize then
        Security.strike(src, 'props-too-large', ('véhicule %s : %d octets'):format(rec.id, #json))
        return false, 'too_large'
    end
    local hash = GetHashKey(json)

    local bits = 0
    local heavy = ensureHeavy(rec)
    if rec.removed then return false, 'removed' end

    Saver.stats.snapshots = Saver.stats.snapshots + 1
    if hash ~= rec.propsHash then
        rec.propsHash = hash
        heavy.props = json
        Store.putHeavy(rec.id, heavy)
        bits = bits | D.PROPS | D.META
    end

    -- Déformation : nil = non mesurée (inchangée), false = intacte, string = déformée.
    -- Après un respawn, seule une mesure suivant de nouveaux dégâts est prise en compte.
    if reason == 'damage' then rec.deformPristine = nil end
    if payload.deform ~= nil and not rec.deformPristine then
        local deform, dwhy = Security.sanitizeDeform(payload.deform)
        if deform == nil then
            Security.strike(src, 'deform-invalid', ('véhicule %s : %s'):format(rec.id, tostring(dwhy)))
        else
            local dhash = deform and GetHashKey(deform) or 0
            if dhash ~= (rec.deformHash or 0) then
                rec.deformHash = dhash
                heavy.deform = deform or nil
                heavy.dversion = 1
                Store.putHeavy(rec.id, heavy)
                rec.flags = U.setFlag(rec.flags, F.DEFORMED, deform ~= false)
                bits = bits | D.DEFORM | D.META
            end
        end
    end

    local moved, flagsChanged = Saver.readServerState(rec, entity)
    local flags = U.setFlag(rec.flags, F.ENGINE, extra.engineOn == true)
    if flags ~= rec.flags then
        rec.flags = flags
        flagsChanged = true
    end
    if moved > 0.05 or flagsChanged then bits = bits | D.META end

    if interactionReasons[reason] then
        rec.lastInteraction = os.time()
        bits = bits | D.META
    end

    if bits ~= 0 then Saver.markDirty(rec, bits) else Saver.stats.unchanged = Saver.stats.unchanged + 1 end
    if Saver.onSnapshot then Saver.onSnapshot(rec, entity, extra) end
    U.debug('snapshot %s (%s) de %s : bits=%d', rec.id, reason, src, bits)
    return true
end

-------------------------------------------------------------------------------
-- Demande de snapshot au propriétaire réseau (bloquant, avec timeout)
-------------------------------------------------------------------------------
local pending = {}
local reqSeq = 0

function Saver.requestSnapshot(rec, timeout)
    local entity = rec.entity
    if not entity or not DoesEntityExist(entity) then return false end
    local owner = NetworkGetEntityOwner(entity)
    if not owner or owner <= 0 then return false end

    reqSeq = reqSeq % 0x7FFFFFFF + 1
    local reqId = reqSeq
    local p = promise.new()
    pending[reqId] = { id = rec.id, src = owner, p = p }

    TriggerClientEvent('qbx_persistence:client:requestSnapshot', owner, rec.netId or NetworkGetNetworkIdFromEntity(entity), reqId)
    SetTimeout(timeout or config.Save.snapshotTimeout, function()
        local req = pending[reqId]
        if req then
            pending[reqId] = nil
            req.p:resolve(false)
        end
    end)
    return Citizen.Await(p)
end

--- Une demande de snapshot est-elle en attente pour ce joueur ?
function Saver.hasPending(src, reqId)
    local req = pending[reqId]
    return req ~= nil and req.src == src
end

--- Appelé par le handler réseau après ingestion d'un snapshot portant un reqId.
function Saver.resolveRequest(src, reqId, recId, ok)
    local req = pending[reqId]
    if not req or req.src ~= src or req.id ~= recId then return end
    pending[reqId] = nil
    req.p:resolve(ok)
end

--- Sauvegarde un véhicule en jeu : snapshot client si possible, sinon état serveur.
function Saver.captureLive(rec, askClient)
    local entity = rec.entity
    if not entity or not DoesEntityExist(entity) or not rec.applied then return false end
    if askClient and Saver.requestSnapshot(rec) then return true end
    if rec.removed or not DoesEntityExist(entity) then return false end
    local moved, flagsChanged = Saver.readServerState(rec, entity)
    if moved > 0.05 or flagsChanged then Saver.markDirty(rec, D.META) end
    return false
end

return Saver
