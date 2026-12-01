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
    stats = { flushes = 0, lastFlushMs = 0, lastFlushRecords = 0, lastFlushQueries = 0, failures = 0, snapshots = 0, unchanged = 0, fastPath = 0 },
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
--- slices = true : on cède la main toutes les 25 fiches (flush périodique, sans pic)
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

local doFlush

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

doFlush = function(slices)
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
local floor = math.floor

--- Partie « props » complète : assainissement, contrôles, sérialisation canonique, delta.
--- Renvoie les bits sales, ou nil + raison si le snapshot est rejeté.
local function ingestProps(src, rec, entity, rawProps, fuel, mileage)
    local props, why = Security.sanitizeProps(rawProps)
    if not props then
        Security.strike(src, 'props-invalid', ('véhicule %s : %s'):format(rec.id, tostring(why)))
        return nil, 'bad_payload'
    end
    local plate = U.normalizePlate(props.plate)
    if plate ~= rec.plate then
        Security.strike(src, 'incoherence', ('véhicule %s : plaque rapportée %s ≠ %s'):format(rec.id, tostring(plate), rec.plate))
        return nil, 'plate_mismatch'
    end
    if U.toSigned32(props.model) ~= rec.hash then
        Security.strike(src, 'incoherence', ('véhicule %s : modèle rapporté %s ≠ %s'):format(rec.id, tostring(props.model), rec.hash))
        return nil, 'model_mismatch'
    end
    props.model = rec.hash
    props.plate = rec.plate
    -- Carburant : la valeur serveur (statebag) fait foi si l'adaptateur en fournit une
    if fuel then props.fuelLevel = U.round(fuel, 1) end

    local json = U.canonicalJson({ p = props, x = { mileage = mileage } })
    if #json > config.Security.maxPropsSize then
        Security.strike(src, 'props-too-large', ('véhicule %s : %d octets'):format(rec.id, #json))
        return nil, 'too_large'
    end
    local hash = GetHashKey(json)
    if hash == rec.propsHash then return 0 end

    local heavy = ensureHeavy(rec)
    if rec.removed then return nil, 'removed' end
    rec.propsHash = hash
    heavy.props = json
    Store.putHeavy(rec.id, heavy)
    return D.PROPS | D.META
end

--- Empreinte du snapshot (props brutes + carburant serveur + kilométrage).
local function snapshotFingerprint(payload, entity)
    local extra = type(payload.extra) == 'table' and payload.extra or {}
    local mileage = type(extra.mileage) == 'number' and extra.mileage >= 0 and extra.mileage < 1e8
        and U.round(extra.mileage, 1) or nil
    local fuel = Bridge.fuel.get(entity)
    local fp = U.fingerprint(payload.props)
    if fp then
        fp = (fp + (fuel and floor(fuel * 10) or 0) * 31 + (mileage and floor(mileage) or 0) * 131) & 0xFFFFFFFF
    end
    return fp, extra, mileage, fuel
end

--- payload = { props = table, extra = table|nil, deform = string|false|nil }
--- pre = résultat de snapshotFingerprint déjà calculé (évite un double calcul), optionnel
function Saver.ingest(src, rec, entity, reason, payload, pre)
    local rawProps = payload.props
    if type(rawProps) ~= 'table' then
        Security.strike(src, 'props-invalid', ('véhicule %s : props absentes'):format(rec.id))
        return false, 'bad_payload'
    end

    -- Contrôles serveur (natifs) : la plaque et le modèle réels de l'entité
    local serverPlate = U.normalizePlate(GetVehicleNumberPlateText(entity))
    if (serverPlate and serverPlate ~= '' and serverPlate ~= rec.plate) or U.toSigned32(GetEntityModel(entity)) ~= rec.hash then
        Security.strike(src, 'incoherence', ('véhicule %s : plaque/modèle en jeu %s ≠ %s'):format(rec.id, tostring(serverPlate), rec.plate))
        return false, 'plate_mismatch'
    end

    -- Chemin rapide : empreinte identique au dernier snapshot accepté → rien à
    -- assainir ni à sérialiser (cas de loin le plus fréquent).
    local fp, extra, mileage, fuel
    if pre then
        fp, extra, mileage, fuel = pre[1], pre[2], pre[3], pre[4]
    else
        fp, extra, mileage, fuel = snapshotFingerprint(payload, entity)
    end

    local bits = 0
    if fp and fp == rec.propsFp then
        Saver.stats.fastPath = Saver.stats.fastPath + 1
    else
        local b, why = ingestProps(src, rec, entity, rawProps, fuel, mileage)
        if not b then return false, why end
        bits = bits | b
        rec.propsFp = fp
    end
    Saver.stats.snapshots = Saver.stats.snapshots + 1

    -- Déformation : nil = non mesurée (inchangée), false = intacte, string = déformée.
    -- Après un respawn, seule une mesure suivant de nouveaux dégâts est prise en compte.
    if reason == 'damage' then rec.deformPristine = nil end
    local rawDeform = payload.deform
    if rawDeform ~= nil and not rec.deformPristine and rawDeform ~= rec.lastRawDeform then
        local deform, dwhy = Security.sanitizeDeform(rawDeform)
        if deform == nil then
            Security.strike(src, 'deform-invalid', ('véhicule %s : %s'):format(rec.id, tostring(dwhy)))
        else
            rec.lastRawDeform = rawDeform
            local heavy = ensureHeavy(rec)
            if rec.removed then return false, 'removed' end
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

    rec.activeSinceSnap = nil
    if bits ~= 0 then Saver.markDirty(rec, bits) else Saver.stats.unchanged = Saver.stats.unchanged + 1 end
    if Saver.onSnapshot then Saver.onSnapshot(rec, entity, extra) end
    U.debug('snapshot %s (%s) de %s : bits=%d', rec.id, reason, src, bits)
    return true
end

-------------------------------------------------------------------------------
-- Réception cadencée : un snapshot inchangé (empreinte identique) est traité tout
-- de suite (quasi gratuit) ; un snapshot modifié (assainissement + sérialisation,
-- le plus coûteux) passe par une file traitée à Save.fullIngestPerSecond, pour
-- qu'une rafale (20 joueurs qui descendent en même temps) ne crée pas de pic.
-------------------------------------------------------------------------------
local ingestQueue, queuedByRec, queueHead = {}, {}, 1
local MAX_QUEUE = 500
local processIngestQueue

function Saver.queueSize()
    return #ingestQueue - queueHead + 1
end

--- Un snapshot de ce véhicule attend-il son traitement ?
function Saver.isQueued(rec)
    return queuedByRec[rec.id] ~= nil
end

--- Traite toute la file immédiatement (arrêt de la ressource).
function Saver.drainQueue()
    local rate = config.Save.fullIngestPerSecond
    config.Save.fullIngestPerSecond = 1e9 -- plus de cadence : tout de suite
    local guard = 0
    while queueHead <= #ingestQueue and guard < 100000 do
        processIngestQueue()
        guard = guard + 1
    end
    config.Save.fullIngestPerSecond = rate
end

--- Point d'entrée réseau (déjà validé). Renvoie true si le snapshot est accepté.
--- Tout passe par la file : une rafale reçue dans la même image (20 joueurs qui
--- descendent ensemble, réponses au restart…) n'est pas traitée d'un bloc.
function Saver.submit(src, rec, entity, reason, payload)
    if type(payload.props) ~= 'table' then
        Security.strike(src, 'props-invalid', ('véhicule %s : props absentes'):format(rec.id))
        return false
    end
    local item = queuedByRec[rec.id]
    if item then
        -- un snapshot plus récent du même véhicule remplace celui en attente
        item.src, item.entity, item.payload, item.pre = src, entity, payload, nil
        if reason == 'damage' or not item.reason then item.reason = reason end
        if reason == 'exit' or reason == 'engine' then item.reason = reason end
        return true
    end
    if Saver.queueSize() >= MAX_QUEUE then return false end
    item = { src = src, rec = rec, entity = entity, reason = reason, payload = payload }
    queuedByRec[rec.id] = item
    ingestQueue[#ingestQueue + 1] = item
    return true
end

-- Cadences : snapshots inchangés (empreinte identique, quasi gratuits) traités jusqu'à
-- FAST_PER_PASS par passage ; snapshots modifiés à Save.fullIngestPerSecond.
local PASS_MS = 100
local FAST_PER_PASS = 3
local fullTokens = 0

processIngestQueue = function()
    local fullRate = math.max(config.Save.fullIngestPerSecond or 2, 0.1)
    fullTokens = math.min(fullTokens + fullRate * PASS_MS / 1000, 1)
    local fast = 0
    while queueHead <= #ingestQueue and fast < FAST_PER_PASS do
        local item = ingestQueue[queueHead]
        local rec = item.rec
        if rec.removed or rec.entity ~= item.entity or not DoesEntityExist(item.entity) then
            -- véhicule disparu entre-temps : snapshot abandonné
            ingestQueue[queueHead] = nil
            queueHead = queueHead + 1
            if queuedByRec[rec.id] == item then queuedByRec[rec.id] = nil end
        else
            if not item.pre then item.pre = { snapshotFingerprint(item.payload, item.entity) } end
            local isFast = item.pre[1] and item.pre[1] == rec.propsFp
            if not isFast then
                if fullTokens < 1 then break end -- modifié : attend son tour (ordre conservé)
                fullTokens = fullTokens - 1
            end
            ingestQueue[queueHead] = nil
            queueHead = queueHead + 1
            if queuedByRec[rec.id] == item then queuedByRec[rec.id] = nil end
            local ok, err = pcall(Saver.ingest, item.src, rec, item.entity, item.reason, item.payload, item.pre)
            if not ok then U.warn('snapshot %s : %s', rec.id, tostring(err)) end
            if isFast then fast = fast + 1 else break end -- au plus un modifié par passage
        end
    end
    if queueHead > #ingestQueue and queueHead > 1 then ingestQueue, queueHead = {}, 1 end
end

CreateThread(function()
    while true do
        Wait(PASS_MS)
        if queueHead <= #ingestQueue then processIngestQueue() end
    end
end)

-------------------------------------------------------------------------------
-- Demande de snapshot au propriétaire réseau (bloquant, avec timeout)
-------------------------------------------------------------------------------
local pending = {}
local reqSeq = 0

-- Étalement par joueur : au plus Save.requestsPerSecond demandes par seconde
local ownerNext = {}
local requestGap = math.floor(1000 / math.max(config.Save.requestsPerSecond or 6, 1))

AddEventHandler('playerDropped', function()
    ownerNext[tonumber(source)] = nil
end)

function Saver.requestSnapshot(rec, timeout)
    local entity = rec.entity
    if not entity or not DoesEntityExist(entity) then return false end
    local owner = NetworkGetEntityOwner(entity)
    if not owner or owner <= 0 then return false end

    local now = GetGameTimer()
    local slot = math.max(now, ownerNext[owner] or 0)
    ownerNext[owner] = slot + requestGap
    if slot > now then
        Wait(slot - now)
        entity = rec.entity
        if rec.removed or not entity or not DoesEntityExist(entity) then return false end
        if NetworkGetEntityOwner(entity) ~= owner then return false end
    end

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

--- Faut-il demander un snapshot au client pour ce véhicule (despawn, restart) ?
function Saver.wantsSnapshot(rec)
    local mode = config.Save.despawnSnapshot
    if mode == 'never' then return false end
    if mode == 'always' then return true end
    return rec.activeSinceSnap == true -- 'active'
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
