--[[
    qbx_persistence — point d'entrée serveur : démarrage et cycle de vie.
]]
local config = require 'config.server'
local U = require 'shared.utils'

-- Configuration validée AVANT de charger le reste : une valeur invalide ou une clé mal
-- orthographiée arrête tout, avec la liste complète des erreurs (server/configcheck.lua).
local configErrors = require('server.configcheck').run(config)
if #configErrors > 0 then
    for i = 1, #configErrors do U.warn('config : %s', configErrors[i]) end
    U.warn('configuration invalide (%d erreur(s)) : qbx_persistence est INACTIF. Corrigez puis redémarrez la ressource.', #configErrors)
    local status = { ready = false, error = ('configuration invalide : %s'):format(configErrors[1]), configErrors = configErrors }
    exports('GetStatus', function() return status end)
    exports('SelfCheck', function() return false, #configErrors, configErrors end)
    return { configErrors = configErrors }
end

local Store = require 'server.store'
local DB = require 'server.db'
local Bridge = require 'bridge.server'
local Saver = require 'server.saver'
local Snapshots = require 'server.snapshots'
local Spawner = require 'server.spawner'
local Streamer = require 'server.streamer'
require 'server.persist'
require 'server.net'
require 'server.commands'
require 'server.loadtest'
require 'server.player'
require 'server.admin'
local Policies = require 'server.policies'
local Exclusions = require 'server.exclusions'

local RESOURCE = GetCurrentResourceName()
if RESOURCE ~= 'qbx_persistence' then
    U.warn('La ressource s\'appelle "%s" au lieu de "qbx_persistence" : renommez le dossier.', RESOURCE)
end

-- ACE staff : accordée au groupe configuré. lib.addAce exécute `add_ace` depuis ox_lib :
-- server.cfg doit contenir `add_ace resource.ox_lib command.add_ace allow` (README).
local STAFF_ACE = Bridge.framework.STAFF_ACE or 'qbx_persistence.staff'
if not IsPrincipalAceAllowed(config.Permissions.group, STAFF_ACE) then
    lib.addAce(config.Permissions.group, STAFF_ACE, true)
end

-- Conflits et réglages serveur connus (avertissements seulement)
if GetConvar('qbx:enableVehiclePersistence', 'false') == 'true' then
    U.warn('qbx:enableVehiclePersistence est activé : la persistance de qbx_core et celle-ci vont se '
        .. 'concurrencer (doublons). Mettez `setr qbx:enableVehiclePersistence false` dans server.cfg.')
end

-- État exposé (export GetStatus, /pprofile) : la ressource ne fait rien tant que ready = false
local Status = { ready = false, error = nil, startedAt = 0 }

local function recordFromRow(row)
    return {
        id = row.id,
        vehicleId = row.vehicle_id,
        citizenid = row.citizenid,
        plate = row.plate,
        model = row.model,
        hash = U.toSigned32(row.model_hash),
        vtype = row.vtype,
        x = row.x, y = row.y, z = row.z, h = row.heading,
        bucket = row.bucket or 0,
        flags = row.flags or 0,
        propsHash = U.toSigned32(row.props_hash or 0),
        lastInteraction = row.last_interaction or 0,
    }
end

--- Garde-fou : une table de garages vide ou incomplète (requête en échec, mauvaise
--- configuration de colonnes) ferait passer TOUS les véhicules joueurs pour « rangés »
--- et supprimerait leur persistance. Au-delà de ce seuil, rien n'est supprimé.
local function purgeLooksWrong(stalePlayers, players)
    local g = config.Garage
    return stalePlayers > (g.maxStalePurge or 10) and stalePlayers > players * (g.maxStaleRatio or 0.5)
end

local function boot()
    local t0 = U.nowMs()
    DB.migrate() -- lève une erreur si une migration échoue

    local rows = DB.loadAll()
    local states = Bridge.garage.enabled and Bridge.garage.getStatesForPersisted() or nil
    local staleGarage, staleExcluded, keepList = {}, {}, {}
    local players = 0

    for i = 1, #rows do
        local row = rows[i]
        local rec = recordFromRow(row)
        local keep = true
        if rec.vehicleId and states then
            players = players + 1
            local s = states[rec.vehicleId]
            if not s or s.state ~= 'out' then
                -- rangé, en fourrière ou supprimé pendant que le serveur était éteint
                keep = false
                staleGarage[#staleGarage + 1] = { query = DB.Q.delete, values = { rec.id } }
                U.debug('boot : véhicule %s ignoré (état garage %s)', rec.id, s and s.state or 'absent')
            else
                rec.citizenid = s.citizenid
            end
        end
        local excluded = keep and Exclusions.check(rec.x, rec.y, rec.z, rec.bucket)
        if excluded then
            -- zone exclue ajoutée depuis (shell, intérieur) : on retire la persistance
            keep = false
            staleExcluded[#staleExcluded + 1] = { query = DB.Q.delete, values = { rec.id } }
            U.debug('boot : véhicule %s retiré (zone exclue %s)', rec.id, excluded)
        end
        if keep then keepList[#keepList + 1] = { rec, row } end
    end

    local stale = staleExcluded
    if purgeLooksWrong(#staleGarage, players) then
        -- Ces véhicules ne sont ni supprimés ni chargés : ils restent en base et seront
        -- réévalués au prochain démarrage. Les autres sont chargés normalement.
        Bridge.logs.log(0, 'boot:alert', ('%d véhicules joueurs sur %d ne sont plus « sortis » selon les garages : '
            .. 'purge annulée par sécurité (vérifier Config.Garage / la table %s)'):format(#staleGarage, players, config.Garage.table))
    else
        for i = 1, #staleGarage do stale[#stale + 1] = staleGarage[i] end
    end

    for i = 1, #keepList do
        local rec, row = keepList[i][1], keepList[i][2]
        Store.add(rec)
        -- taille de chunk modifiée depuis la dernière sauvegarde ?
        if rec.cx ~= row.chunk_x or rec.cy ~= row.chunk_y then
            Saver.markDirty(rec, Store.D.META)
        end
        -- date d'interaction inconnue : on part d'aujourd'hui (évite une fourrière immédiate)
        if rec.lastInteraction <= 0 then
            rec.lastInteraction = os.time()
            Saver.markDirty(rec, Store.D.META)
        end
    end

    if #stale > 0 then
        if DB.transaction(stale) then
            U.info('%d persistance(s) obsolète(s) supprimée(s)', #stale)
        else
            U.warn('suppression des %d persistance(s) obsolète(s) en échec : nouvel essai au prochain démarrage', #stale)
        end
    end

    Spawner.adoptExisting()
    Streamer.start()
    Saver.start()
    Policies.start()

    U.info('%d véhicule(s) persistant(s) chargé(s) en %.1f ms', Store.count, U.nowMs() - t0)
end

--- Démarrage protégé : une erreur (base, configuration garage…) est signalée clairement
--- au lieu de laisser une ressource « started » qui ne sauvegarde ni ne fait apparaître rien.
local function safeBoot()
    local ok, err = pcall(boot)
    Status.startedAt = os.time()
    if ok then
        Status.ready = true
        Store.ready = true -- ouvre les points d'entrée (events, callbacks, exports, commandes)
        return
    end
    Status.error = tostring(err)
    U.warn('démarrage interrompu : %s', Status.error)
    U.warn('qbx_persistence est INACTIF (aucune sauvegarde, aucun spawn). Corrigez puis redémarrez la ressource.')
    Bridge.logs.log(0, 'boot:failed', Status.error)
end

--- État de la ressource pour un monitoring externe (export GetStatus).
function Status.snapshot()
    return {
        ready = Status.ready,
        error = Status.error,
        startedAt = Status.startedAt,
        vehicles = Store.count,
        live = Store.liveCount,
        dirty = Saver.dirtyCount,
        flushFailures = Saver.stats.failures,
        quarantined = Saver.stats.quarantined,
        pendingDeletes = Saver.stats.deletesPending,
        snapshotQueue = Snapshots.queueSize(),
        snapshotWaitMs = Snapshots.oldestWaitMs(),
    }
end
exports('GetStatus', Status.snapshot)

MySQL.ready(function()
    CreateThread(safeBoot)
end)

-------------------------------------------------------------------------------
-- Sauvegardes d'arrêt
-------------------------------------------------------------------------------
--- Relit l'état serveur (position, verrou…) de toutes les entités en jeu. Non bloquant.
local function captureServerState()
    for id, entity in pairs(Store.live) do
        local rec = Store.records[id]
        if rec and rec.applied and DoesEntityExist(entity) then
            local moved, flagsChanged = Saver.readServerState(rec, entity)
            if moved > 0.05 or flagsChanged then Saver.markDirty(rec, Store.D.META) end
        end
    end
end

--- Sauvegarde de tous les véhicules en jeu avant un restart : lecture serveur étalée
--- (5 véhicules toutes les 250 ms) et snapshot client seulement pour les véhicules
--- utilisés depuis leur dernier snapshot. Bloquant (≤ timeout).
local function snapshotAllLive(timeout)
    local ids = {}
    for id in pairs(Store.live) do ids[#ids + 1] = id end
    local pending = 0
    for i = 1, #ids do
        local rec = Store.records[ids[i]]
        if rec and rec.spawnState == 'live' then
            if Snapshots.wantsSnapshot(rec) then
                pending = pending + 1
                CreateThread(function()
                    pcall(Snapshots.captureLive, rec, true)
                    pending = pending - 1
                end)
            else
                pcall(Snapshots.captureLive, rec, false)
            end
        end
        if i % 5 == 0 then Wait(250) end -- 20 véhicules/s : ≈ 15 s pour 300
    end
    local deadline = GetGameTimer() + timeout
    while (pending > 0 or Snapshots.queueSize() > 0) and GetGameTimer() < deadline do Wait(100) end
end

-- Restart planifié txAdmin : sauvegarde complète dès l'annonce à T-60 s ou moins.
-- txAdmin peut l'annoncer plusieurs fois (60 s, 30 s…) : une seule sauvegarde à la fois.
local restartSaving = false

AddEventHandler('txAdmin:events:scheduledRestart', function(data)
    local secs = type(data) == 'table' and tonumber(data.secondsRemaining) or nil
    if not secs or secs > 60 or restartSaving then return end
    restartSaving = true
    U.info('restart planifié dans %d s : sauvegarde complète', secs)
    CreateThread(function()
        snapshotAllLive(15000) -- lecture et demandes étalées (≈ 15 s pour 300 véhicules en jeu)
        Saver.flush(true)      -- découpé : il reste du temps avant le restart
        restartSaving = false
    end)
end)

-- Arrêt du serveur via txAdmin : le délai est court, état serveur + flush
AddEventHandler('txAdmin:events:serverShuttingDown', function()
    U.info('arrêt du serveur : sauvegarde')
    captureServerState()
    -- flush bloquant ; si un flush périodique est déjà en cours (ou en cas d'échec),
    -- envoi immédiat de tout ce qui reste, y compris les écritures de ce flush en cours
    CreateThread(function()
        if not Saver.flush() then Saver.flushAsync() end
    end)
end)

AddEventHandler('onResourceStop', function(name)
    if name ~= RESOURCE then return end
    if not Status.ready then return end -- démarrage interrompu : rien à sauvegarder
    Saver.stopping = true -- plus aucun accès base bloquant (le callback ne reviendrait pas)
    pcall(Snapshots.drainQueue) -- snapshots modifiés encore en attente
    captureServerState()
    -- À VÉRIFIER : les requêtes envoyées à oxmysql depuis une ressource qui s'arrête
    -- sont exécutées (le callback, lui, ne revient pas). D'où les flushs txAdmin en amont.
    local n = Saver.flushAsync()
    if n > 0 then U.info('arrêt : %d transaction(s) de sauvegarde envoyée(s)', n) end
end)

-- Pour les tests (tools/) : état et garde-fou de purge
return { status = Status, purgeLooksWrong = purgeLooksWrong }
