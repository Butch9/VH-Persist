--[[
    Snapshots : réception de l'état des véhicules envoyé par les clients.

      submit         point d'entrée réseau → file de réception cadencée
      ingest         assainissement, contrôles, delta (empreinte puis JSON canonique)
      requestSnapshot  demande l'état au propriétaire réseau (étalée par joueur)
      captureLive    sauvegarde d'un véhicule en jeu (snapshot si utile, sinon
                     état lu côté serveur)

    Un snapshot identique au précédent est reconnu par son empreinte
    (U.fingerprint) sans assainissement ni sérialisation.
]]
local config = require 'config.server'
local U = require 'shared.utils'
local Store = require 'server.store'
local Bridge = require 'bridge.server'
local Security = require 'server.security'
local Saver = require 'server.saver'

local F, D = Store.F, Store.D

local Snapshots = {
    onSnapshot = nil, -- function(rec, entity, extra) : branchée par server/policies.lua
    stats = { snapshots = 0, unchanged = 0, fastPath = 0, dropped = 0, maxWaitMs = 0 },
}

-------------------------------------------------------------------------------
-- Ingestion d'un snapshot (émetteur déjà validé par server/net.lua)
-------------------------------------------------------------------------------
local interactionReasons = { exit = true, engine = true }

--- Fusion de deux déformations au format « gx,gy,gz|i:dx:dy:dz;… » : pour chaque point, la plus
--- forte des deux. Grilles différentes (config modifiée) : la nouvelle mesure l'emporte.
function Snapshots.mergeDeform(old, new)
    local og, obody = old:match('^(%d+,%d+,%d+)|(.*)$')
    local ng, nbody = new:match('^(%d+,%d+,%d+)|(.*)$')
    if not og or not ng or og ~= ng then return new end
    local byIndex, order = {}, {}
    local function add(body)
        for i, dx, dy, dz in body:gmatch('(%d+):([%-%d%.e]+):([%-%d%.e]+):([%-%d%.e]+)') do
            local x, y, z = tonumber(dx), tonumber(dy), tonumber(dz)
            local idx = tonumber(i)
            if idx and x and y and z then
                local mag = x * x + y * y + z * z
                local cur = byIndex[idx]
                if not cur then order[#order + 1] = idx end
                if not cur or mag > cur.mag then
                    byIndex[idx] = { mag = mag, txt = ('%s:%s:%s:%s'):format(i, dx, dy, dz) }
                end
            end
        end
    end
    add(obody)
    add(nbody)
    table.sort(order)
    local parts = {}
    for k = 1, #order do parts[k] = byIndex[order[k]].txt end
    local merged = ng .. '|' .. table.concat(parts, ';')
    if #merged > config.Deformation.maxChars then return new end
    return merged
end
local floor = math.floor
local ensureHeavy = Saver.ensureHeavy

--- Partie « props » complète : assainissement, contrôles, sérialisation canonique, delta.
--- Renvoie les bits sales, ou nil + raison si le snapshot est rejeté.
local function ingestProps(src, rec, rawProps, fuel, mileage)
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
    local hash = U.toSigned32(GetHashKey(json)) -- colonne INT signée, comme model_hash
    if hash == rec.propsHash then return 0 end

    local heavy = ensureHeavy(rec)
    if not heavy then return nil, 'stopping' end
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
function Snapshots.ingest(src, rec, entity, reason, payload, pre)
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
        Snapshots.stats.fastPath = Snapshots.stats.fastPath + 1
    else
        local b, why = ingestProps(src, rec, rawProps, fuel, mileage)
        if not b then return false, why end
        bits = bits | b
        rec.propsFp = fp
    end
    Snapshots.stats.snapshots = Snapshots.stats.snapshots + 1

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
            if not heavy then return false, 'stopping' end
            if rec.removed then return false, 'removed' end
            -- Une mesure ne fait jamais baisser la déformation enregistrée : la réapplication après un
            -- respawn est approximative (plus faible), et l'enregistrer effacerait peu à peu les dégâts.
            -- Seule une carrosserie réparée (mesure « intacte » = false) les efface.
            if deform and heavy.deform then deform = Snapshots.mergeDeform(heavy.deform, deform) end
            local dhash = deform and U.toSigned32(GetHashKey(deform)) or 0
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
    if bits ~= 0 then Saver.markDirty(rec, bits) else Snapshots.stats.unchanged = Snapshots.stats.unchanged + 1 end
    if Snapshots.onSnapshot then Snapshots.onSnapshot(rec, entity, extra) end
    U.debug('snapshot %s (%s) de %s : bits=%d', rec.id, reason, src, bits)
    return true
end

-------------------------------------------------------------------------------
-- File de réception : tout snapshot passe par une file, traitée par petites
-- quantités. Un snapshot inchangé (empreinte identique) est quasi gratuit et
-- traité vite ; un snapshot modifié (assainissement + sérialisation, le plus
-- coûteux) est traité à Save.fullIngestPerSecond. Une rafale (20 joueurs qui
-- descendent ensemble, réponses avant un restart…) ne crée donc pas de pic.
-------------------------------------------------------------------------------
local queue, queuedByRec, head = {}, {}, 1
local queuedBySrc = {}   -- src -> nombre de snapshots en file (équité entre joueurs)
local MAX_QUEUE = 500
local PASS_MS = 100      -- un passage toutes les 100 ms
local FAST_PER_PASS = 3  -- snapshots inchangés traités par passage
local fullTokens = 0
local draining = false   -- arrêt de la ressource : plus de cadence

-- Un snapshot plus récent du même véhicule remplace celui en attente ; on garde
-- la raison la plus significative (elle détermine last_interaction, deformPristine).
local reasonPriority = { request = 1, damage = 2, engine = 3, exit = 4 }

function Snapshots.queueSize()
    return #queue - head + 1
end

--- Un snapshot de ce véhicule attend-il son traitement ?
function Snapshots.isQueued(rec)
    return queuedByRec[rec.id] ~= nil
end

--- Point d'entrée réseau (émetteur déjà validé). Renvoie true si le snapshot est accepté.
local function countSrc(src, delta)
    local n = (queuedBySrc[src] or 0) + delta
    queuedBySrc[src] = n > 0 and n or nil
end

function Snapshots.submit(src, rec, entity, reason, payload)
    if type(payload.props) ~= 'table' then
        Security.strike(src, 'props-invalid', ('véhicule %s : props absentes'):format(rec.id))
        return false
    end
    local item = queuedByRec[rec.id]
    if item then
        if item.src ~= src then
            countSrc(item.src, -1)
            countSrc(src, 1)
        end
        item.src, item.entity, item.payload, item.pre = src, entity, payload, nil
        if reasonPriority[reason] > reasonPriority[item.reason] then item.reason = reason end
        item.damaged = item.damaged or reason == 'damage'
        return true
    end
    if Snapshots.queueSize() >= MAX_QUEUE then
        Snapshots.stats.dropped = Snapshots.stats.dropped + 1
        return false
    end
    -- un même joueur ne peut pas occuper toute la file (débit partagé par tout le serveur)
    -- (réponses aux demandes du serveur exemptées : leur nombre est borné par le serveur)
    if reason ~= 'request' and (queuedBySrc[src] or 0) >= config.Save.maxQueuedPerPlayer then
        Snapshots.stats.dropped = Snapshots.stats.dropped + 1
        return false
    end
    item = { src = src, rec = rec, entity = entity, reason = reason, payload = payload,
        damaged = reason == 'damage', t = GetGameTimer() }
    queuedByRec[rec.id] = item
    queue[#queue + 1] = item
    countSrc(src, 1)
    return true
end

local function popItem(item)
    queue[head] = nil
    head = head + 1
    if queuedByRec[item.rec.id] == item then queuedByRec[item.rec.id] = nil end
    countSrc(item.src, -1)
    local wait = GetGameTimer() - item.t
    if wait > Snapshots.stats.maxWaitMs then Snapshots.stats.maxWaitMs = wait end
end

--- Attente du plus ancien snapshot en file (ms), 0 si vide.
function Snapshots.oldestWaitMs()
    local item = queue[head]
    return item and (GetGameTimer() - item.t) or 0
end

local function processQueue()
    -- Débit nominal faible (pas de pic resmon) ; en cas d'arriéré, débit relevé pour que les
    -- sauvegardes ne prennent pas de retard (au plus un snapshot modifié par passage).
    local rate = Snapshots.queueSize() > config.Save.backlogThreshold
        and config.Save.fullIngestBacklog or config.Save.fullIngestPerSecond
    fullTokens = math.min(fullTokens + rate * PASS_MS / 1000, 1)
    local fast = 0
    while head <= #queue and (draining or fast < FAST_PER_PASS) do
        local item = queue[head]
        local rec = item.rec
        if rec.removed or rec.entity ~= item.entity or not DoesEntityExist(item.entity) then
            popItem(item) -- véhicule disparu entre-temps : snapshot abandonné
        else
            if not item.pre then item.pre = { snapshotFingerprint(item.payload, item.entity) } end
            local isFast = item.pre[1] and item.pre[1] == rec.propsFp
            if not isFast and not draining then
                if fullTokens < 1 then break end -- modifié : attend son tour (ordre conservé)
                fullTokens = fullTokens - 1
            end
            popItem(item)
            -- des dégâts ont été rapportés : la déformation doit être re-mesurée (voir ingest)
            if item.damaged then rec.deformPristine = nil end
            local ok, err = pcall(Snapshots.ingest, item.src, rec, item.entity, item.reason, item.payload, item.pre)
            if not ok then U.warn('snapshot %s : %s', rec.id, tostring(err)) end
            if isFast then
                fast = fast + 1
            elseif not draining then
                break -- au plus un snapshot modifié par passage
            end
        end
    end
    if head > #queue and head > 1 then queue, head = {}, 1 end
end

--- Traite toute la file immédiatement (arrêt de la ressource).
function Snapshots.drainQueue()
    draining = true
    pcall(processQueue)
    draining = false
end

U.every('file de snapshots', PASS_MS, function()
    if head <= #queue then processQueue() end
end)

-------------------------------------------------------------------------------
-- Demande de snapshot au propriétaire réseau (bloquant, avec timeout)
-------------------------------------------------------------------------------
local pending = {}
local reqSeq = 0

-- Étalement par joueur : au plus Save.requestsPerSecond demandes par seconde
local ownerNext = {}
local requestGap = floor(1000 / math.max(config.Save.requestsPerSecond, 1))

AddEventHandler('playerDropped', function()
    ownerNext[tonumber(source)] = nil
end)

function Snapshots.requestSnapshot(rec, timeout)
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

    TriggerClientEvent('bluff-persist:client:requestSnapshot', owner, rec.netId or NetworkGetNetworkIdFromEntity(entity), reqId)
    SetTimeout(timeout or config.Save.snapshotTimeout, function()
        local req = pending[reqId]
        if req then
            pending[reqId] = nil
            req.p:resolve(false)
        end
    end)
    return Citizen.Await(p)
end

--- Id du véhicule visé par la demande reqId en attente pour ce joueur, ou nil.
function Snapshots.pendingFor(src, reqId)
    local req = pending[reqId]
    return req and req.src == src and req.id or nil
end

--- Appelé par le handler réseau après ingestion d'un snapshot portant un reqId.
function Snapshots.resolveRequest(src, reqId, recId, ok)
    local req = pending[reqId]
    if not req or req.src ~= src or req.id ~= recId then return end
    pending[reqId] = nil
    req.p:resolve(ok)
end

--- Faut-il demander un snapshot au client pour ce véhicule (despawn, restart) ?
function Snapshots.wantsSnapshot(rec)
    local mode = config.Save.despawnSnapshot
    if mode == 'never' then return false end
    if mode == 'always' then return true end
    return rec.activeSinceSnap == true -- 'active'
end

--- Sauvegarde un véhicule en jeu : snapshot client si possible, sinon état serveur.
function Snapshots.captureLive(rec, askClient)
    local entity = rec.entity
    if not entity or not DoesEntityExist(entity) or not rec.applied then return false end
    if askClient and Snapshots.requestSnapshot(rec) then return true end
    if rec.removed or not DoesEntityExist(entity) then return false end
    local moved, flagsChanged = Saver.readServerState(rec, entity)
    if moved > 0.05 or flagsChanged then Saver.markDirty(rec, D.META) end
    return false
end

return Snapshots
