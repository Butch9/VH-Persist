--[[
    Côté joueur : menu « Mes véhicules » et exports publics.
]]
local U = require 'shared.utils'
local Store = require 'server.store'
local Bridge = require 'bridge.server'
local Security = require 'server.security'
local Saver = require 'server.saver'
local Snapshots = require 'server.snapshots'
local Persist = require 'server.persist'

local F = Store.F

local Player = {}

--- Résumé public d'un record (aucune donnée lourde).
function Player.summary(rec)
    local live = rec.spawnState == 'live' or rec.spawnState == 'applying'
    return {
        id = rec.id,
        plate = rec.plate,
        model = rec.model,
        citizenid = rec.citizenid,
        vehicleId = rec.vehicleId,
        x = U.round(rec.x, 2), y = U.round(rec.y, 2), z = U.round(rec.z, 2), heading = U.round(rec.h, 1),
        bucket = rec.bucket,
        state = live and 'live' or 'data',
        spawnState = rec.spawnState,
        destroyed = U.hasFlag(rec.flags, F.DESTROYED),
        locked = U.hasFlag(rec.flags, F.LOCKED),
        frozen = U.hasFlag(rec.flags, F.FROZEN),
        staff = U.hasFlag(rec.flags, F.STAFF),
        deformed = U.hasFlag(rec.flags, F.DEFORMED),
        lastInteraction = rec.lastInteraction,
        netId = live and rec.netId or nil,
    }
end

--- Véhicules persistants d'un propriétaire (index : pas de parcours de tous les véhicules).
function Player.listFor(citizenid)
    local out = {}
    local ids = Store.idsOf(citizenid)
    if not ids then return out end
    for id in pairs(ids) do
        local rec = Store.records[id]
        if rec then out[#out + 1] = Player.summary(rec) end
    end
    table.sort(out, function(a, b) return a.id < b.id end)
    return out
end

lib.callback.register('qbx_persistence:server:getMyVehicles', function(src)
    if not Security.allow(src, 'player') or not Store.ready then return false end
    return Player.listFor(Bridge.framework.getCitizenId(src))
end)

-------------------------------------------------------------------------------
-- Exports serveur
-------------------------------------------------------------------------------
--- IsPersistent(vehicle) -> bool, persistentId|nil
exports('IsPersistent', function(vehicle)
    local rec = vehicle and Store.getByEntity(vehicle)
    return rec ~= nil, rec and rec.id or nil
end)

--- SetPersistent(vehicle, enabled, opts?) -> ok, idOrError
--- opts = { locked = bool, frozen = bool, invincible = bool } (à la création uniquement)
--- Bloquant (accès BDD) : appeler depuis un thread.
exports('SetPersistent', function(vehicle, enabled, opts)
    local invoker = GetInvokingResource() or '?'
    if enabled then
        local flags = 0
        if type(opts) == 'table' then
            if opts.frozen then flags = flags | F.FROZEN end
            if opts.invincible then flags = flags | F.INVINCIBLE end
        end
        -- export serveur : appelant de confiance (peut remplacer une persistance seulement « en données »)
        local ok, res = Persist.register(vehicle, { flags = flags, trusted = true })
        if ok then Bridge.logs.log(0, 'export:persist', ('véhicule %s rendu persistant par %s'):format(res, invoker)) end
        return ok, res
    end
    if not Store.ready then return false, 'not_ready' end
    local rec = vehicle and Store.getByEntity(vehicle)
    if not rec then return false, 'not_persistent' end
    local id = rec.id
    Persist.unregister(id, 'export:' .. invoker)
    Bridge.logs.log(0, 'export:unpersist', ('persistance du véhicule %s retirée par %s'):format(id, invoker))
    return true, id
end)

--- GetPersistentVehicles(citizenid) -> { summary, ... }
exports('GetPersistentVehicles', function(citizenid)
    return Player.listFor(citizenid)
end)

--- ForceSave(persistentId) -> bool. Bloquant : snapshot du propriétaire si en jeu, puis écriture immédiate.
exports('ForceSave', function(id)
    if not Store.ready then return false end
    local rec = Store.get(id)
    if not rec then return false end
    if rec.entity and rec.spawnState == 'live' then Snapshots.captureLive(rec, true) end
    if rec.removed then return false end
    if rec.dirty == 0 then return true end
    return Saver.flushRecord(rec)
end)

--- GetRecord(persistentId) -> summary|nil
exports('GetRecord', function(id)
    local rec = Store.get(id)
    return rec and Player.summary(rec) or nil
end)

return Player
