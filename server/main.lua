--[[
    qbx_persistence — point d'entrée serveur : démarrage et cycle de vie.
]]
local config = require 'config'
local U = require 'shared.utils'
local Store = require 'server.store'
local DB = require 'server.db'
local Bridge = require 'bridge.server'
local Saver = require 'server.saver'
local Spawner = require 'server.spawner'
local Streamer = require 'server.streamer'
require 'server.persist'
require 'server.net'
require 'server.commands'
require 'server.loadtest'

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
    DB.install()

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
        if keep then
            Store.add(rec)
            -- taille de chunk modifiée depuis la dernière sauvegarde ?
            if rec.cx ~= row.chunk_x or rec.cy ~= row.chunk_y then
                rec.dirty = rec.dirty | Store.D.META
            end
        end
    end

    if #stale > 0 then
        DB.transaction(stale)
        U.info('%d persistance(s) obsolète(s) supprimée(s)', #stale)
    end

    Spawner.adoptExisting()
    Streamer.start()

    U.info('%d véhicule(s) persistant(s) chargé(s) en %.1f ms', Store.count, U.nowMs() - t0)
end

MySQL.ready(function()
    CreateThread(boot)
end)

-------------------------------------------------------------------------------
-- Arrêt : sauvegarde de l'état serveur des véhicules en jeu
-------------------------------------------------------------------------------
AddEventHandler('onResourceStop', function(name)
    if name ~= RESOURCE then return end
    local queries = {}
    for id, entity in pairs(Store.live) do
        local rec = Store.records[id]
        if rec and rec.applied and DoesEntityExist(entity) then
            local moved, flagsChanged = Saver.readServerState(rec, entity)
            if moved > 0.05 or flagsChanged then rec.dirty = rec.dirty | Store.D.META end
        end
    end
    for _, rec in pairs(Store.records) do
        if rec.dirty ~= 0 then Saver.buildQueries(rec, rec.dirty, queries) end
    end
    DB.transactionAsync(queries)
end)
