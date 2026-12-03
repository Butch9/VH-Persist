--[[
    Outils staff : panneau (liste par chunk, TP, suppression, fourrière, gel),
    spawn avec options, overlay de debug, profiling.
    Les commandes sont protégées par ACE (ox_lib) ; chaque callback re-vérifie
    la permission côté serveur (un client peut appeler un callback directement).
]]
local config = require 'config.server'
local U = require 'shared.utils'
local L = require 'shared.locale'
local Store = require 'server.store'
local Bridge = require 'bridge.server'
local Security = require 'server.security'
local Saver = require 'server.saver'
local Snapshots = require 'server.snapshots'
local Spawner = require 'server.spawner'
local Streamer = require 'server.streamer'
local AntiDupe = require 'server.antidupe'
local Persist = require 'server.persist'
local Policies = require 'server.policies'
local Player = require 'server.player'

local F, D = Store.F, Store.D
local cfg = config.Admin

local Admin = {}

local function isStaff(src)
    return Bridge.framework.isStaff(src)
end

--- Enregistre un callback staff : permission + rate limit + log des refus.
local function staffCallback(name, fn)
    lib.callback.register(name, function(src, ...)
        -- débit limité AVANT tout le reste : un non-staff ne peut pas inonder les logs
        if not Security.allow(src, 'admin') then return false end
        if not Store.ready then return false end
        if not isStaff(src) then
            Security.strike(src, 'admin-denied', name)
            return false
        end
        return fn(src, ...)
    end)
end

-------------------------------------------------------------------------------
-- Commandes (ouvrent les menus côté client)
-------------------------------------------------------------------------------
local function clientCommand(name, help, event)
    lib.addCommand(name, { help = help, restricted = config.Permissions.group }, function(source)
        if source == 0 then return print('commande en jeu uniquement') end
        TriggerClientEvent(event, source)
    end)
end

clientCommand(config.Commands.admin, L('cmd_admin_help'), 'bluff-persist:client:openAdmin')
clientCommand(config.Commands.spawn, L('cmd_spawn_help'), 'bluff-persist:client:openSpawn')

-------------------------------------------------------------------------------
-- Panneau : liste des véhicules du chunk (ou des 9 chunks autour)
-------------------------------------------------------------------------------
staffCallback('bluff-persist:server:admin:list', function(src, ring)
    ring = (ring == 1) and 1 or 0
    local ped = GetPlayerPed(src)
    local c = GetEntityCoords(ped)
    local bucket = GetPlayerRoutingBucket(src)
    local cx, cy = U.chunkOf(c.x, c.y)
    local b = Store.chunks[bucket]
    local out = {}
    if b then
        for dx = -ring, ring do
            for dy = -ring, ring do
                local chunk = b[U.chunkKey(cx + dx, cy + dy)]
                if chunk then
                    for id in pairs(chunk.ids) do
                        local rec = Store.records[id]
                        if rec then
                            local s = Player.summary(rec)
                            s.dist = math.sqrt(U.dist2(c.x, c.y, rec.x, rec.y))
                            out[#out + 1] = s
                        end
                    end
                end
            end
        end
    end
    table.sort(out, function(a, z) return a.dist < z.dist end)
    local total = #out
    for i = total, cfg.listMax + 1, -1 do out[i] = nil end
    return { chunkX = cx, chunkY = cy, bucket = bucket, total = total, vehicles = out }
end)

-------------------------------------------------------------------------------
-- Panneau : actions sur un véhicule
-------------------------------------------------------------------------------
local actions = {}

function actions.tp(src, rec)
    local ped = GetPlayerPed(src)
    SetEntityCoords(ped, rec.x + 2.0, rec.y + 2.0, rec.z + 1.0, false, false, false, false)
    if rec.bucket ~= GetPlayerRoutingBucket(src) then
        return true, 'admin_tp_bucket'
    end
    return true
end

function actions.delete(src, rec)
    return Persist.unregister(rec.id, 'staff:delete', { deleteEntity = true })
end

function actions.unpersist(src, rec)
    return Persist.unregister(rec.id, 'staff:unpersist')
end

function actions.impound(src, rec)
    return Policies.apply(rec, 'impound', 'staff', src)
end

local function setFrozen(rec, frozen)
    rec.flags = U.setFlag(rec.flags, F.FROZEN, frozen)
    Saver.markDirty(rec, D.META)
    if rec.entity and DoesEntityExist(rec.entity) then
        Entity(rec.entity).state:set('qbxp:frozen', frozen or nil, true)
        if rec.applied then FreezeEntityPosition(rec.entity, frozen) end
    end
    return true
end

function actions.freeze(src, rec) return setFrozen(rec, true) end
function actions.unfreeze(src, rec) return setFrozen(rec, false) end

function actions.lock(src, rec)
    local locked = not U.hasFlag(rec.flags, F.LOCKED)
    rec.flags = U.setFlag(rec.flags, F.LOCKED, locked)
    Saver.markDirty(rec, D.META)
    if rec.entity and DoesEntityExist(rec.entity) then
        SetVehicleDoorsLocked(rec.entity, U.lockStatus(locked))
        Bridge.keys.setLocked(rec.entity, locked)
    end
    return true
end

staffCallback('bluff-persist:server:admin:action', function(src, id, action)
    local fn = type(action) == 'string' and actions[action]
    local rec = math.type(id) == 'integer' and Store.get(id)
    if not fn or not rec then return false end
    local plate = rec.plate
    local ok, msg = fn(src, rec)
    Bridge.logs.log(src, 'staff:' .. action, ('véhicule %s (%s) : %s'):format(id, plate, ok and 'ok' or 'échec'))
    return ok, msg
end)

-------------------------------------------------------------------------------
-- Spawn staff avec options
-------------------------------------------------------------------------------
local validTypes = {
    automobile = true, bike = true, boat = true, heli = true, plane = true,
    submarine = true, trailer = true, train = true,
}

local function randomPlate()
    local chars = 'ABCDEFGHJKLMNPQRSTUVWXYZ0123456789'
    for _ = 1, 20 do
        local t = { 'S', 'T' }
        for i = 3, 8 do
            local n = math.random(1, #chars)
            t[i] = chars:sub(n, n)
        end
        local plate = table.concat(t)
        if not Store.byPlate[plate] and not Bridge.garage.plateExists(plate) then return plate end
    end
    return nil
end

staffCallback('bluff-persist:server:admin:spawn', function(src, opts)
    if type(opts) ~= 'table' then return false, 'bad_request' end
    local model = type(opts.model) == 'string' and opts.model:lower() or ''
    if not model:match('^[%w_]+$') or #model > 32 then return false, 'bad_model' end
    local vtype = validTypes[opts.vtype] and opts.vtype or nil
    local hash = U.toSigned32(GetHashKey(model))
    if not vtype then
        local info = Bridge.framework.getVehicleInfo(hash)
        vtype = info and validTypes[info.type] and info.type or 'automobile'
    end

    local plate = randomPlate()
    if not plate then return false, 'no_plate' end

    local ped = GetPlayerPed(src)
    local c = GetEntityCoords(ped)
    local h = GetEntityHeading(ped)
    local rad = math.rad(h)
    local x, y = c.x - math.sin(rad) * 5.0, c.y + math.cos(rad) * 5.0

    -- À VÉRIFIER : comportement de CreateVehicleServerSetter avec un modèle inexistant
    -- (le client vérifie IsModelInCdimage avant l'envoi).
    local entity = CreateVehicleServerSetter(hash, vtype, x, y, c.z, h)
    if not entity or entity == 0 then return false, 'spawn_failed' end
    local deadline = GetGameTimer() + 2000
    while not DoesEntityExist(entity) do
        if GetGameTimer() > deadline then return false, 'spawn_failed' end
        Wait(0)
    end

    SetEntityRoutingBucket(entity, GetPlayerRoutingBucket(src))
    SetVehicleNumberPlateText(entity, plate)
    if opts.locked then SetVehicleDoorsLocked(entity, U.LOCK_LOCKED) end
    Bridge.keys.setLocked(entity, opts.locked == true)
    if opts.frozen then FreezeEntityPosition(entity, true) end
    if opts.invincible then Entity(entity).state:set('qbxp:inv', true, true) end

    local id
    if opts.persistent then
        local flags = (opts.frozen and F.FROZEN or 0) | (opts.invincible and F.INVINCIBLE or 0)
        local ok, res = Persist.register(entity, { owned = false, flags = flags, src = src, trusted = true })
        if not ok then
            DeleteEntity(entity)
            return false, res
        end
        id = res
    end

    Bridge.logs.log(src, 'staff:spawn', ('%s (%s, %s) plaque %s%s%s%s%s'):format(
        model, vtype, opts.persistent and ('persistant id ' .. id) or 'non persistant', plate,
        opts.locked and ' verrouillé' or '', opts.frozen and ' gelé' or '', opts.invincible and ' invincible' or '', ''))
    return true, NetworkGetNetworkIdFromEntity(entity), id
end)

-------------------------------------------------------------------------------
-- Overlay de debug : données envoyées périodiquement aux staffs abonnés
-------------------------------------------------------------------------------
local debugSubs = {} -- src -> true

lib.addCommand(config.Commands.debug, { help = L('cmd_debug_help'), restricted = config.Permissions.group }, function(source)
    if source == 0 then return end
    local on = not debugSubs[source]
    debugSubs[source] = on or nil
    TriggerClientEvent('bluff-persist:client:debugToggle', source, on)
    Bridge.logs.log(source, 'staff:debug', on and 'overlay activé' or 'overlay désactivé')
end)

AddEventHandler('playerDropped', function()
    debugSubs[tonumber(source)] = nil
end)

local function debugPayload(src)
    local ped = GetPlayerPed(src)
    local c = GetEntityCoords(ped)
    local bucket = GetPlayerRoutingBucket(src)
    local r2 = cfg.debugRadius * cfg.debugRadius
    local ring = U.ringFor(cfg.debugRadius)
    local cx, cy = U.chunkOf(c.x, c.y)
    local b = Store.chunks[bucket]
    local list = {}
    local chunkCount = 0
    if b then
        for dx = -ring, ring do
            for dy = -ring, ring do
                local chunk = b[U.chunkKey(cx + dx, cy + dy)]
                if chunk then
                    if dx == 0 and dy == 0 then chunkCount = chunk.count end
                    for id in pairs(chunk.ids) do
                        local rec = Store.records[id]
                        if rec and U.dist2(c.x, c.y, rec.x, rec.y) <= r2 and #list < 300 then
                            -- format compact (tableau) : id, x, y, z, état, plaque, flags, dirty
                            list[#list + 1] = {
                                rec.id, U.round(rec.x, 1), U.round(rec.y, 1), U.round(rec.z, 1),
                                rec.spawnState, rec.plate, rec.flags, rec.dirty,
                            }
                        end
                    end
                end
            end
        end
    end
    return {
        chunkX = cx, chunkY = cy, chunkCount = chunkCount, bucket = bucket,
        records = Store.count, live = Store.liveCount, queue = Streamer.queueSize(),
        dirty = Saver.dirtyCount, vehicles = list,
    }
end

-- Envoi « latent » (débit limité) : jusqu'à ~20 Ko toutes les 2 s, sans saturer le réseau
local DEBUG_BPS = 50000

U.every('overlay de debug', cfg.debugInterval, function()
    for src in pairs(debugSubs) do
        if GetPlayerPed(src) ~= 0 then
            TriggerLatentClientEvent('bluff-persist:client:debugData', src, DEBUG_BPS, debugPayload(src))
        else
            debugSubs[src] = nil
        end
    end
end)

-------------------------------------------------------------------------------
-- Profiling
-------------------------------------------------------------------------------
local function count(set)
    local n = 0
    for _ in pairs(set) do n = n + 1 end
    return n
end

--- Lignes de statistiques affichées par /pprofile.
function Admin.profile()
    local st, sv, sn, sp, sc = Streamer.stats, Saver.stats, Snapshots.stats, Spawner.stats, Security.stats
    local hs = Store.heavyStats
    local ticks = math.max(st.ticks, 1)
    return {
        ('records: %d | en jeu: %d | file de spawn: %d (pic %d) | spawns en cours: %d'):format(
            Store.count, Store.liveCount, Streamer.queueSize(), st.queuePeak, Streamer.inflight()),
        ('streamer: dernier tick %.3f ms | max %.3f ms | joueurs évalués %d | ticks %d'):format(
            st.lastTickMs, st.maxTickMs, st.evaluated, st.ticks),
        ('streamer (moyenne par tick): joueurs %.3f ms | spawn %.3f ms | véhicules en jeu %.3f ms | anti-dupe %.3f ms | véhicules en mouvement %d'):format(
            st.phase.players / ticks, st.phase.eval / ticks, st.phase.live / ticks, st.phase.sweep / ticks, count(Store.hot)),
        ('snapshots: %d reçus | %d sans changement | %d par le chemin rapide | %d en file (plus ancien %d ms, pire %d ms) | %d refusés (file pleine)'):format(
            sn.snapshots, sn.unchanged, sn.fastPath, Snapshots.queueSize(), Snapshots.oldestWaitMs(), sn.maxWaitMs, sn.dropped),
        ('sauvegarde: sales %d | dernier flush %.1f ms (%d véhicules, %d requêtes) | flushs %d | échecs %d'):format(
            Saver.dirtyCount, sv.lastFlushMs, sv.lastFlushRecords, sv.lastFlushQueries, sv.flushes, sv.failures),
        ('cache LRU: %d/%d | hits %d | misses %d'):format(hs.size, config.Cache.heavyMax, hs.hits, hs.misses),
        ('spawner: %d spawnés | %d échecs | %d despawns'):format(sp.spawned, sp.failed, sp.despawned),
        ('anti-doublon: %d véhicules PNJ ignorés, %d copie(s) de plaque traitée(s)'):format(AntiDupe.stats.ambientIgnored, AntiDupe.stats.copies),
        ('sécurité: %d rate-limit | %d rejets | %d alertes | politiques appliquées %d'):format(
            sc.rateLimited, sc.rejected, sc.alerts, Policies.stats.applied),
    }
end

-------------------------------------------------------------------------------
-- /pcheck : autodiagnostic (invariants en mémoire), export SelfCheck()
-------------------------------------------------------------------------------
local Diagnostics = require 'server.diagnostics'

lib.addCommand(config.Commands.check, { help = L('cmd_check_help'), restricted = config.Permissions.group }, function(source)
    local problems, total = Diagnostics.run(20)
    local lines = { total == 0 and 'autodiagnostic : aucune anomalie'
        or ('autodiagnostic : %d anomalie(s)'):format(total) }
    for i = 1, #problems do lines[#lines + 1] = '  - ' .. problems[i] end
    for i = 1, #lines do print('^5[bluff-persist]^7 ' .. lines[i]) end
    if total > 0 then Bridge.logs.log(source, 'diagnostic', ('%d anomalie(s) : %s'):format(total, problems[1])) end
    if source ~= 0 then TriggerClientEvent('bluff-persist:client:profile', source, lines) end
end)

--- SelfCheck() -> ok, total, { anomalies (20 max) }
exports('SelfCheck', function()
    local problems, total = Diagnostics.run(20)
    return total == 0, total, problems
end)

lib.addCommand(config.Commands.profile, { help = L('cmd_profile_help'), restricted = config.Permissions.group }, function(source)
    local lines = Admin.profile()
    for i = 1, #lines do print('^5[bluff-persist]^7 ' .. lines[i]) end
    if source ~= 0 then
        TriggerClientEvent('bluff-persist:client:profile', source, lines)
    end
end)

return Admin
