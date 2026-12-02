--[[
    Persist : rendre un véhicule persistant / retirer la persistance,
    et gestion des suppressions d'entités faites par d'autres ressources.
]]
local config = require 'config.server'
local U = require 'shared.utils'
local Store = require 'server.store'
local DB = require 'server.db'
local Bridge = require 'bridge.server'
local Saver = require 'server.saver'
local Snapshots = require 'server.snapshots'
local Spawner = require 'server.spawner'
local Exclusions = require 'server.exclusions'
local Security = require 'server.security'

local F = Store.F

local Persist = {}

local registering = {} -- plaque -> true pendant l'insertion (anti double enregistrement)

--- Corps de Persist.register (appelé sous pcall, plaque déjà réservée).
local function doRegister(entity, plate, opts)
    local owned = opts.owned
    if owned == nil then owned = Bridge.garage.lookupByPlate(plate) end
    if not DoesEntityExist(entity) then return false, 'invalid_entity' end

    local hash = U.toSigned32(GetEntityModel(entity))
    -- Plaque d'un véhicule joueur sur un autre modèle (plaque clonée ?) : refus
    if owned and owned.model and U.toSigned32(GetHashKey(owned.model)) ~= hash then
        Bridge.logs.log(opts.src, 'incoherence', ('plaque %s sur un modèle différent de %s : refusé'):format(plate, owned.model))
        return false, 'model_mismatch'
    end

    -- Conflits : même plaque ou même véhicule joueur déjà persistant
    local other = Store.getByPlate(plate) or (owned and Store.getByVehicleId(owned.vehicleId))
    if other then
        if other.entity and DoesEntityExist(other.entity) and other.entity ~= entity then
            -- Une copie créée par un client (clone de plaque) ne remplace JAMAIS l'entité en jeu
            if not opts.preferNew or Security.createdByClient(entity) then return false, 'plate_conflict' end
            -- Doublon en jeu (ex. sortie du garage pendant que la copie persistée existait) :
            -- la nouvelle entité, utilisée par le joueur, gagne ; l'ancienne copie est supprimée.
            Bridge.logs.log(opts.src, 'anti-dupe', ('doublon de %s : ancienne entité du véhicule %s supprimée'):format(plate, other.id))
            Persist.unregister(other.id, 'duplicate', { deleteEntity = true })
            other = nil
        end
    end
    if other then
        -- L'autre n'existe qu'en données : l'entité vivante gagne (ex. sortie du garage entre-temps)
        Bridge.logs.log(opts.src, 'supersede', ('véhicule %s (%s) remplacé par une nouvelle entité'):format(other.id, other.plate))
        Persist.unregister(other.id, 'superseded')
    end

    local info = Bridge.framework.getVehicleInfo(hash)
    -- À VÉRIFIER : GetVehicleType côté serveur sur une entité existante (renvoie une chaîne)
    local vtype = GetVehicleType(entity)
    if type(vtype) ~= 'string' or vtype == '' then vtype = info and info.type or 'automobile' end

    local coords = GetEntityCoords(entity)
    local flags = opts.flags or 0
    if not owned then flags = flags | F.STAFF end
    flags = U.setFlag(flags, F.LOCKED, U.isLockedStatus(GetVehicleDoorLockStatus(entity)))

    local rec = {
        vehicleId = owned and owned.vehicleId or nil,
        citizenid = owned and owned.citizenid or nil,
        plate = plate,
        model = (owned and owned.model) or (info and info.model) or tostring(hash),
        hash = hash,
        vtype = vtype,
        x = coords.x, y = coords.y, z = coords.z, h = GetEntityHeading(entity),
        bucket = GetEntityRoutingBucket(entity),
        flags = flags,
        propsHash = 0,
        lastInteraction = os.time(),
    }
    rec.cx, rec.cy = U.chunkOf(rec.x, rec.y)

    local id = DB.insert(rec)
    if not id then return false, 'db_error' end
    rec.id = id

    Store.add(rec)
    Store.putHeavy(id, {})
    if not DoesEntityExist(entity) then
        -- supprimée pendant l'insertion : reste en données, réapparaîtra au besoin
        return true, id
    end
    Store.setLive(rec, entity)
    rec.netId = NetworkGetNetworkIdFromEntity(entity)
    Store.setState(rec, 'live')
    rec.applied = true
    rec.activeSinceSnap = true
    Spawner.protect(entity)
    Entity(entity).state:set('persistentId', id, true)
    if U.hasFlag(flags, F.FROZEN) then FreezeEntityPosition(entity, true) end
    if U.hasFlag(flags, F.INVINCIBLE) then Entity(entity).state:set('qbxp:inv', true, true) end

    if owned and owned.state ~= 'out' then
        Bridge.garage.setState(owned.vehicleId, 'out')
    end

    -- Récupère les props complètes auprès du propriétaire réseau
    CreateThread(function() Snapshots.requestSnapshot(rec) end)
    return true, id
end

--- Rend persistant une entité véhicule existante.
--- opts = { owned = table|false|nil, flags = int?, src = int? (pour les logs),
---         preferNew = bool (en cas de doublon en jeu, garder cette entité et supprimer l'ancienne,
---                     sauf si elle a été créée par un client : clone refusé) }
--- Renvoie ok, idOrError
function Persist.register(entity, opts)
    opts = opts or {}
    if not entity or entity == 0 or not DoesEntityExist(entity) or GetEntityType(entity) ~= 2 then
        return false, 'invalid_entity'
    end

    local existing = Store.getByEntity(entity)
    if existing then return false, 'already_persistent' end

    local excluded = Exclusions.checkEntity(entity)
    if excluded then
        U.debug('persistance refusée : zone exclue (%s)', excluded)
        return false, 'excluded_zone'
    end

    local plate = U.normalizePlate(GetVehicleNumberPlateText(entity))
    if not plate or plate == '' then return false, 'invalid_plate' end
    if registering[plate] then return false, 'busy' end
    registering[plate] = true

    local ok, success, result = pcall(doRegister, entity, plate, opts)

    registering[plate] = nil
    if not ok then
        U.warn('Persist.register : %s', tostring(success))
        return false, 'error'
    end
    return success, result
end

--- Retire la persistance. opts = { deleteEntity = bool, skipDb = bool (suppression SQL faite par l'appelant, en lot) }
function Persist.unregister(id, reason, opts)
    local rec = Store.get(id)
    if not rec then return false end
    local entity = rec.entity
    Store.remove(id)
    if not (opts and opts.skipDb) and not DB.transaction({ { query = DB.Q.delete, values = { id } } }) then
        -- sinon la ligne resterait en base et le véhicule réapparaîtrait au redémarrage
        U.warn('suppression SQL du véhicule %s en échec : rejouée au prochain flush', id)
        Saver.deferDelete(id)
    end

    if entity and DoesEntityExist(entity) then
        if opts and opts.deleteEntity then
            DeleteEntity(entity)
        else
            local state = Entity(entity).state
            state:set('persistentId', nil, true)
            state:set('qbxp:ready', nil, true)
            state:set('qbxp:inv', nil, true)
            Spawner.unprotect(entity)
            -- redevient un véhicule normal : pas de gel résiduel (spawn en cours ou flag staff)
            FreezeEntityPosition(entity, false)
        end
    end
    U.debug('persistance retirée : %s (%s)', id, tostring(reason))
    return true
end

-------------------------------------------------------------------------------
-- Suppression d'une entité persistée par une autre ressource
-- (rangement garage, fourrière, /dv, nettoyage…)
-------------------------------------------------------------------------------
function Persist.onExternalRemoval(rec)
    Store.clearLive(rec)
    Store.setState(rec, 'hold') -- ne pas respawn avant la vérification
    -- délai : laisse le temps à qbx_garages / la fourrière d'écrire en base
    SetTimeout(config.Policies.externalCheckDelay * 1000, function()
        if rec.removed then return end
        if rec.vehicleId and Bridge.garage.enabled then
            local state, citizenid = Bridge.garage.getState(rec.vehicleId)
            if state ~= 'out' then
                -- rangé, en fourrière ou supprimé : la persistance s'arrête là
                Persist.unregister(rec.id, 'garage:' .. tostring(state))
                return
            end
            -- propriétaire changé (vente, transfert) : index et base mis à jour
            if citizenid and Store.setCitizen(rec, citizenid) then Saver.markDirty(rec, Store.D.META) end
        end
        -- Toujours « sorti » : supprimé par un script tiers
        if config.Policies.externalDelete == 'drop' then
            Persist.unregister(rec.id, 'external-delete')
            return
        end
        Store.setState(rec, 'data')
        Store.touch(rec)
        U.debug('véhicule %s supprimé hors ressource : réapparition prévue', rec.id)
    end)
end

AddEventHandler('entityRemoved', function(entity)
    local rec = Store.getByEntity(entity)
    if not rec then return end
    Persist.onExternalRemoval(rec)
end)

return Persist
