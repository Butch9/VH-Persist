--[[
    qbx_persistence — point d'entrée serveur : démarrage et cycle de vie.
]]
local config = require 'config'
local U = require 'shared.utils'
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

-- ACE staff : accordée au groupe configuré
lib.addAce(config.Permissions.group, Bridge.framework.STAFF_ACE or 'qbx_persistence.staff', true)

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
        propsHash = row.props_hash or 0,
        lastInteraction = row.last_interaction or 0,
    }
end

local function boot()
    local t0 = U.nowMs()
    local migrated, err = pcall(DB.migrate)
    if not migrated then
        U.warn('base de données : %s — démarrage interrompu', tostring(err))
        return
    end

    local rows = DB.loadAll()
    local states = Bridge.garage.enabled and Bridge.garage.getStatesForPersisted() or nil
    local stale = {}

    for i = 1, #rows do
        local row = rows[i]
        local rec = recordFromRow(row)
        local keep = true
        if rec.vehicleId and states then
            local s = states[rec.vehicleId]
            if not s or s.state ~= 'out' then
                -- rangé, en fourrière ou supprimé pendant que le serveur était éteint
                keep = false
                stale[#stale + 1] = { query = DB.Q.delete, values = { rec.id } }
                U.debug('boot : véhicule %s ignoré (état garage %s)', rec.id, s and s.state or 'absent')
            else
                rec.citizenid = s.citizenid
            end
        end
        local excluded = keep and Exclusions.check(rec.x, rec.y, rec.z, rec.bucket)
        if excluded then
            -- zone exclue ajoutée depuis (shell, intérieur) : on retire la persistance
            keep = false
            stale[#stale + 1] = { query = DB.Q.delete, values = { rec.id } }
            U.debug('boot : véhicule %s retiré (zone exclue %s)', rec.id, excluded)
        end
        if keep then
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
    end

    if #stale > 0 then
        DB.transaction(stale)
        U.info('%d persistance(s) obsolète(s) supprimée(s)', #stale)
    end

    Spawner.adoptExisting()
    Streamer.start()
    Saver.start()
    Policies.start()

    U.info('%d véhicule(s) persistant(s) chargé(s) en %.1f ms', Store.count, U.nowMs() - t0)
end

MySQL.ready(function()
    CreateThread(boot)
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
    CreateThread(function() Saver.flush() end)
end)

AddEventHandler('onResourceStop', function(name)
    if name ~= RESOURCE then return end
    pcall(Snapshots.drainQueue) -- snapshots modifiés encore en attente
    captureServerState()
    -- À VÉRIFIER : les requêtes envoyées à oxmysql depuis une ressource qui s'arrête
    -- sont exécutées (le callback, lui, ne revient pas). D'où les flushs txAdmin en amont.
    local n = Saver.flushAsync()
    if n > 0 then U.info('arrêt : %d lot(s) de sauvegarde envoyé(s)', n) end
end)
