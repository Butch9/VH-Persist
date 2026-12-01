--[[
    Saver : réception des snapshots, calcul du delta, écriture en base.
    Phase 2 : écriture immédiate de chaque changement.
]]
local config = require 'config'
local U = require 'shared.utils'
local Store = require 'server.store'
local DB = require 'server.db'
local Bridge = require 'bridge.server'
local Security = require 'server.security'

local F, D = Store.F, Store.D

local Saver = {}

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

function Saver.flushRecord(rec)
    local bits = rec.dirty
    if bits == 0 or rec.removed then return true end
    rec.dirty = 0
    local queries = {}
    Saver.buildQueries(rec, bits, queries)
    local ok = DB.transaction(queries)
    if not ok then
        rec.dirty = rec.dirty | bits
        U.warn('échec d\'écriture du véhicule %s', rec.id)
    end
    return ok
end

function Saver.markDirty(rec, bits)
    if rec.removed then return end
    rec.dirty = rec.dirty | bits
    Saver.flushRecord(rec)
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
    Store.putHeavy(rec.id, heavy)
    return heavy
end
Saver.ensureHeavy = ensureHeavy

local interactionReasons = { exit = true, engine = true }

--- payload = { props = table, extra = table|nil }
function Saver.ingest(src, rec, entity, reason, payload)
    local props = payload.props
    if type(props) ~= 'table' then return false, 'bad_payload' end

    -- Cohérence plaque / modèle avec ce que le serveur sait
    local plate = U.normalizePlate(props.plate)
    if plate ~= rec.plate then
        Security.log(src, 'incoherence', ('véhicule %s : plaque rapportée %s ≠ %s'):format(rec.id, tostring(plate), rec.plate))
        return false, 'plate_mismatch'
    end
    if U.toSigned32(props.model) ~= rec.hash then
        Security.log(src, 'incoherence', ('véhicule %s : modèle rapporté %s ≠ %s'):format(rec.id, tostring(props.model), rec.hash))
        return false, 'model_mismatch'
    end
    props.model = rec.hash
    props.plate = rec.plate

    -- Carburant : la valeur serveur (statebag) fait foi si l'adaptateur en fournit une
    local fuel = Bridge.fuel.get(entity)
    if fuel then props.fuelLevel = U.round(fuel, 1) end

    local extra = payload.extra or {}
    local stored = { p = props, x = { mileage = type(extra.mileage) == 'number' and extra.mileage or nil } }
    local json = U.canonicalJson(stored)
    local hash = GetHashKey(json)

    local bits = 0
    local heavy = ensureHeavy(rec)
    if rec.removed then return false, 'removed' end

    if hash ~= rec.propsHash then
        rec.propsHash = hash
        heavy.props = json
        Store.putHeavy(rec.id, heavy)
        bits = bits | D.PROPS | D.META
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

    if bits ~= 0 then Saver.markDirty(rec, bits) end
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
