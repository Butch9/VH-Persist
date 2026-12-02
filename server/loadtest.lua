--[[
    Test de charge : /ploadtest <n> génère n véhicules persistants « en données »
    sur une grille centrée sur le joueur (le streaming les fait apparaître).
    /ploadtest clear supprime tous les véhicules de test (flag TEST).
]]
local config = require 'config.server'
local U = require 'shared.utils'
local L = require 'shared.locale'
local Store = require 'server.store'
local DB = require 'server.db'
local Bridge = require 'bridge.server'
local Persist = require 'server.persist'
local Exclusions = require 'server.exclusions'

local F = Store.F
local EMPTY_PROPS = U.canonicalJson({ p = {}, x = {} })
local EMPTY_HASH = U.toSigned32(GetHashKey(EMPTY_PROPS))

local notify = Bridge.framework.notify

local function clear(src)
    local ids = {}
    for id, rec in pairs(Store.records) do
        if U.hasFlag(rec.flags, F.TEST) then ids[#ids + 1] = id end
    end
    local queries = {}
    for i = 1, #ids do
        Persist.unregister(ids[i], 'loadtest', { deleteEntity = true, skipDb = true })
        queries[#queries + 1] = { query = DB.Q.delete, values = { ids[i] } }
    end
    DB.transaction(queries)
    notify(src, L('loadtest_cleared', #ids), 'success')
    Bridge.logs.log(src, 'staff:loadtest', ('%d véhicules de test supprimés'):format(#ids))
end

local function generate(src, n)
    local ped = GetPlayerPed(src)
    local origin = GetEntityCoords(ped)
    local bucket = GetPlayerRoutingBucket(src)
    if Exclusions.check(origin.x, origin.y, origin.z, bucket) then
        return notify(src, L('persist_fail', L('err_excluded_zone')), 'error')
    end
    local cfg = config.LoadTest
    local side = math.ceil(math.sqrt(n))
    local half = (side - 1) * cfg.spacing / 2
    local models = cfg.models
    local now = os.time()
    local created = 0
    local t0 = U.nowMs()

    for i = 0, n - 1 do
        local model = models[i % #models + 1]
        local plate
        repeat
            plate = ('LT%06d'):format(math.random(0, 999999))
        until not Store.byPlate[plate]

        local rec = {
            plate = plate, model = model, hash = U.toSigned32(GetHashKey(model)), vtype = 'automobile',
            x = origin.x - half + (i % side) * cfg.spacing,
            y = origin.y - half + (i // side) * cfg.spacing,
            z = origin.z, h = 0.0, bucket = bucket,
            flags = F.TEST | F.STAFF, propsHash = EMPTY_HASH, lastInteraction = now,
        }
        rec.cx, rec.cy = U.chunkOf(rec.x, rec.y)
        local id = DB.insert(rec)
        if id then
            rec.id = id
            DB.transaction({ { query = DB.Q.upsertProps, values = { id, EMPTY_PROPS } } })
            Store.add(rec)
            created = created + 1
        end
        if i % 50 == 49 then Wait(0) end
    end

    notify(src, L('loadtest_created', created, U.nowMs() - t0), 'success')
    Bridge.logs.log(src, 'staff:loadtest', ('%d véhicules de test générés en %s'):format(created, ('%.1f,%.1f'):format(origin.x, origin.y)))
end

lib.addCommand(config.Commands.loadtest, {
    help = L('cmd_loadtest_help'),
    params = { { name = 'arg', type = 'string', help = L('cmd_loadtest_arg') } },
    restricted = config.Permissions.group,
}, function(source, args)
    if not Store.ready then return notify(source, L('err_not_ready'), 'error') end
    if args.arg == 'clear' then return clear(source) end
    local n = math.tointeger(tonumber(args.arg))
    if source == 0 or not n or n < 1 or n > config.LoadTest.max then
        return notify(source, L('loadtest_usage', config.LoadTest.max), 'error')
    end
    CreateThread(function() generate(source, n) end)
end)

return true
