--[[
    Spawner : création / suppression des entités persistées (exclusivement serveur).

    Spawn :
      1. CreateVehicleServerSetter + orphan mode KeepEntity + bucket + plaque
      2. gel temporaire (évite la chute si la collision n'est pas chargée)
      3. attente d'un propriétaire réseau, envoi CIBLÉ des props à ce seul client
      4. le client applique puis acquitte (jeton) → dégel, état 'live'
    Despawn : sauvegarde (snapshot si utile) puis suppression de l'entité.
    Adoption : au redémarrage de la ressource, les entités déjà en jeu sont reprises.
]]
local config = require 'config.server'
local U = require 'shared.utils'
local Store = require 'server.store'
local Bridge = require 'bridge.server'
local Saver = require 'server.saver'
local Snapshots = require 'server.snapshots'

local F = Store.F
local cfg = config.Streaming

local Spawner = { stats = { spawned = 0, failed = 0, despawned = 0 } }

-- Valeurs de SetEntityOrphanMode : 0 = DeleteWhenNotRelevant, 1 = DeleteOnOwnerDisconnect, 2 = KeepEntity
local ORPHAN_KEEP = 2
local ORPHAN_DEFAULT = 0

local function getOwner(entity)
    local owner = NetworkGetEntityOwner(entity)
    -- À VÉRIFIER : valeur renvoyée quand l'entité n'a pas de propriétaire (-1 ou 0) ; les deux sont gérées.
    if owner and owner > 0 then return owner end
    return nil
end

local function waitOwner(entity, timeout)
    local deadline = GetGameTimer() + timeout
    while GetGameTimer() < deadline do
        if not DoesEntityExist(entity) then return nil end
        local owner = getOwner(entity)
        if owner then return owner end
        Wait(100)
    end
    return nil
end

--- Niveau de carburant stocké (le JSON canonique a un format fixe : lecture directe).
local function storedFuel(heavy)
    return heavy.props and tonumber(heavy.props:match('"fuelLevel":(%-?[%d%.]+)')) or nil
end

--- Applique la protection d'orphan mode (l'entité n'est pas supprimée par le moteur).
function Spawner.protect(entity)
    SetEntityOrphanMode(entity, ORPHAN_KEEP)
end

function Spawner.unprotect(entity)
    SetEntityOrphanMode(entity, ORPHAN_DEFAULT)
end

--- Supprime l'entité sans sauvegarde (échec d'application, purge…).
function Spawner.removeEntity(rec)
    local entity = rec.entity
    Store.clearLive(rec)
    if entity and DoesEntityExist(entity) then DeleteEntity(entity) end
    if not rec.removed then
        Store.setState(rec, 'data')
        Store.touch(rec)
    end
end

--- Boucle d'application : envoie les props au propriétaire et attend l'acquittement.
local function applyLoop(rec, entity, heavy)
    local netId = NetworkGetNetworkIdFromEntity(entity)
    rec.netId = netId

    for attempt = 1, cfg.applyRetries do
        local owner = waitOwner(entity, cfg.ownerWaitTimeout)
        if rec.entity ~= entity or rec.removed then return end
        if owner then
            local token = math.random(1, 0x7FFFFFFF)
            local p = promise.new()
            rec.applyToken, rec.applyOwner, rec.applyPromise = token, owner, p
            TriggerClientEvent('bluff-persist:client:apply', owner, netId, token, heavy.props, heavy.deform, rec.flags)
            U.debug('apply %s -> joueur %s (essai %d)', rec.id, owner, attempt)

            -- attente de l'acquittement sans scruter (résolue par onApplied ou le délai)
            SetTimeout(cfg.applyTimeout, function() p:resolve(false) end)
            Citizen.Await(p)
            if rec.applyPromise == p then rec.applyPromise = nil end
            if rec.entity ~= entity or rec.removed then return end
            if rec.applied then return end
        end
    end

    -- Échec : on retire l'entité (évite un véhicule « nu » visible) et on retentera plus tard
    Spawner.stats.failed = Spawner.stats.failed + 1
    U.debug('apply %s : échec, nouvel essai dans %d ms', rec.id, cfg.retryDelay)
    rec.retryAt = GetGameTimer() + cfg.retryDelay
    Spawner.removeEntity(rec)
end

--- Acquittement client (déjà validé par le handler réseau).
--- correction = { x, y, z, h } si le client a dû repositionner le véhicule.
function Spawner.onApplied(rec, entity, correction)
    local p = rec.applyPromise
    rec.applyToken, rec.applyOwner, rec.applyPromise = nil, nil, nil
    rec.applied = true
    Store.setState(rec, 'live')
    -- La déformation en jeu est une ré-application approximative de celle stockée :
    -- tant qu'aucun NOUVEAU dégât n'est rapporté, on ne la ré-échantillonne pas
    -- (sinon l'approximation dériverait à chaque cycle de respawn).
    rec.deformPristine = true
    if not U.hasFlag(rec.flags, F.FROZEN) then FreezeEntityPosition(entity, false) end
    if correction then
        Store.setPosition(rec, correction.x, correction.y, correction.z, correction.h, rec.bucket)
        Saver.markDirty(rec, Store.D.META)
    end
    Entity(entity).state:set('qbxp:ready', true, true)
    Spawner.stats.spawned = Spawner.stats.spawned + 1
    if p then p:resolve(true) end
end

--- Crée l'entité d'un record. Doit être appelé depuis un thread (bloquant).
function Spawner.spawn(rec)
    if rec.removed then return false end
    if rec.entity and DoesEntityExist(rec.entity) then return true end

    Store.setState(rec, 'spawning')
    local heavy = Saver.ensureHeavy(rec)
    if not heavy or rec.removed or rec.spawnState ~= 'spawning' then return false end

    local entity = CreateVehicleServerSetter(rec.hash, rec.vtype, rec.x, rec.y, rec.z, rec.h)
    rec.spawnedAt = GetGameTimer() -- (anti-doublon : course avec une sortie de garage simultanée)
    if not entity or entity == 0 then
        U.warn('CreateVehicleServerSetter a échoué pour le véhicule %s (modèle %s, type %s)', rec.id, rec.model, rec.vtype)
        Store.setState(rec, 'data')
        rec.retryAt = GetGameTimer() + cfg.retryDelay * 4
        return false
    end

    local deadline = GetGameTimer() + 2000
    while not DoesEntityExist(entity) do
        if GetGameTimer() > deadline then
            Store.setState(rec, 'data')
            rec.retryAt = GetGameTimer() + cfg.retryDelay
            return false
        end
        Wait(0)
    end

    Spawner.protect(entity)
    if rec.bucket ~= 0 then SetEntityRoutingBucket(entity, rec.bucket) end
    SetVehicleNumberPlateText(entity, rec.plate)
    SetVehicleDoorsLocked(entity, U.lockStatus(U.hasFlag(rec.flags, F.LOCKED)))
    -- sinon qbx_vehiclekeys prend l'entité neuve pour un véhicule de PNJ et tire son verrou au sort
    Bridge.keys.setLocked(entity, U.hasFlag(rec.flags, F.LOCKED))
    FreezeEntityPosition(entity, true) -- dégelé à l'acquittement (sauf flag FROZEN)

    local state = Entity(entity).state
    state:set('persistentId', rec.id, true)
    if U.hasFlag(rec.flags, F.INVINCIBLE) then state:set('qbxp:inv', true, true) end
    -- gel voulu par le staff : connu des clients (sinon ils dégèlent le véhicule après l'application)
    if U.hasFlag(rec.flags, F.FROZEN) then state:set('qbxp:frozen', true, true) end
    -- Véhicule possédé : même statebag serveur NON répliquée que qbx_garages
    -- (server/spawn-vehicle.lua). qbx_vehiclekeys en déduit le propriétaire (statebag
    -- `owner`) : il retrouve ses clés après un respawn, même s'il se connecte plus tard.
    -- Sans risque pour l'anti-doublon : entité créée par le serveur, pour CE véhicule.
    if rec.vehicleId then state:set('vehicleid', rec.vehicleId, false) end

    Store.setLive(rec, entity)
    Store.setState(rec, 'applying')
    rec.applied = false

    Bridge.fuel.onSpawn(entity, storedFuel(heavy))
    Bridge.keys.onSpawn(entity, rec)

    CreateThread(function() applyLoop(rec, entity, heavy) end)
    return true
end

--- Sauvegarde puis supprime l'entité (éloignement). Bloquant.
function Spawner.despawn(rec)
    local entity = rec.entity
    if not entity then return end
    Store.setState(rec, 'despawning')
    if DoesEntityExist(entity) then
        Snapshots.captureLive(rec, Snapshots.wantsSnapshot(rec) or rec.propsHash == 0)
        -- snapshot modifié en file (traitement cadencé) : on garde l'entité jusqu'à son traitement
        local deadline = GetGameTimer() + 20000
        while Snapshots.isQueued(rec) and GetGameTimer() < deadline and not rec.removed do Wait(250) end
        if rec.removed then return end
        if rec.propsHash == 0 and rec.entity == entity and DoesEntityExist(entity) then
            -- props jamais reçues (ex. persistance toute récente) : on garde l'entité
            -- plutôt que de la faire réapparaître « nue » plus tard ; nouvel essai dans 30 s
            Store.setState(rec, 'live')
            rec.despawnBackoff = GetGameTimer() + 30000
            return
        end
        if rec.entity == entity then
            Store.clearLive(rec)
            DeleteEntity(entity)
        end
    else
        Store.clearLive(rec)
    end
    Store.setState(rec, 'data')
    Store.touch(rec)
    Spawner.stats.despawned = Spawner.stats.despawned + 1
end

--- Au démarrage : ré-adopte les entités déjà en jeu (restart de la ressource seule).
function Spawner.adoptExisting()
    local vehicles = GetAllVehicles()
    local adopted, purged = 0, 0
    for i = 1, #vehicles do
        local entity = vehicles[i]
        local id = Entity(entity).state.persistentId
        if id and Store.byEntity[entity] ~= id then -- déjà suivie : rien à faire
            local rec = Store.get(id)
            local applied = Entity(entity).state['qbxp:ready'] == true
            if rec and applied and not (rec.entity and DoesEntityExist(rec.entity)) then
                Store.setLive(rec, entity)
                rec.netId = NetworkGetNetworkIdFromEntity(entity)
                Store.setState(rec, 'live')
                rec.applied = true
                Spawner.protect(entity)
                -- entité créée par une version sans la statebag `vehicleid` : posée (clés du propriétaire)
                if rec.vehicleId and Entity(entity).state.vehicleid == nil then
                    Entity(entity).state:set('vehicleid', rec.vehicleId, false)
                end
                -- gelée pendant l'application au précédent démarrage : dégelée sauf flag staff
                FreezeEntityPosition(entity, U.hasFlag(rec.flags, Store.F.FROZEN))
                Entity(entity).state:set('qbxp:frozen', U.hasFlag(rec.flags, Store.F.FROZEN) or nil, true)
                adopted = adopted + 1
            elseif rec and not applied then
                -- props jamais appliquées (redémarrage pendant le spawn) : l'entité est « nue ».
                -- Supprimée : le streamer la recrée proprement avec ses props.
                DeleteEntity(entity)
                purged = purged + 1
            elseif rec then
                DeleteEntity(entity) -- doublon
                purged = purged + 1
            else
                -- persistance supprimée entre-temps : redevient un véhicule normal
                Entity(entity).state:set('persistentId', nil, true)
                Spawner.unprotect(entity)
            end
        end
    end
    if adopted > 0 or purged > 0 then
        U.info('%d véhicule(s) ré-adopté(s), %d entité(s) supprimée(s) (doublon ou spawn interrompu)', adopted, purged)
    end
end

return Spawner
