--[[
    Runtime FiveM simulé (serveur) pour tester la logique hors jeu.
    Ce n'est PAS une émulation fidèle de GTA/OneSync : seulement ce qu'il faut
    pour exercer le streaming, la file de spawn, la sauvegarde et la sécurité.
    luacheck: ignore 111 112 113 121 122
]]
package.path = './?.lua;' .. package.path

local R = { now = 0, threads = {}, events = {}, netEvents = {}, clientEvents = {}, sql = {} }

-------------------------------------------------------------------------------
-- Ordonnanceur (temps virtuel en ms)
-------------------------------------------------------------------------------
function CreateThread(fn)
    local co = coroutine.create(fn)
    local info = debug.getinfo(2, 'Sl')
    R.threads[#R.threads + 1] = { co = co, wakeAt = R.now, origin = info and (info.short_src .. ':' .. (info.currentline or 0)) }
end
Citizen = { CreateThread = CreateThread }

function Wait(ms)
    coroutine.yield(ms or 0)
end

function SetTimeout(ms, fn)
    CreateThread(function() Wait(ms) fn() end)
end

function GetGameTimer() return R.now end

promise = {}
function promise.new()
    local p = { done = false }
    function p:resolve(v) if not self.done then self.done, self.value = true, v end end
    return p
end
function Citizen.Await(p)
    while not p.done do coroutine.yield(0) end
    return p.value
end

--- Avance le temps virtuel de `ms` en exécutant les threads prêts.
function R.advance(ms, step)
    step = step or 10
    local target = R.now + ms
    while R.now <= target do
        local i = 1
        while i <= #R.threads do
            local t = R.threads[i]
            if t.wakeAt <= R.now then
                local ok, res = coroutine.resume(t.co)
                if not ok then error('thread : ' .. tostring(res) .. '\n' .. debug.traceback(t.co)) end
                if coroutine.status(t.co) == 'dead' then
                    table.remove(R.threads, i)
                else
                    t.wakeAt = R.now + math.max(res or 0, 1)
                    i = i + 1
                end
            else
                i = i + 1
            end
        end
        R.now = R.now + step
    end
end

-------------------------------------------------------------------------------
-- Vecteurs
-------------------------------------------------------------------------------
local vmt = {}
vmt.__index = vmt
vmt.__sub = function(a, b) return vector3(a.x - b.x, a.y - b.y, a.z - b.z) end
vmt.__len = function(a) return math.sqrt(a.x * a.x + a.y * a.y + a.z * a.z) end
function vector3(x, y, z) return setmetatable({ x = x, y = y, z = z }, vmt) end
vec3 = vector3

-------------------------------------------------------------------------------
-- Événements
-------------------------------------------------------------------------------
function AddEventHandler(name, fn)
    R.events[name] = R.events[name] or {}
    table.insert(R.events[name], fn)
end
function RegisterNetEvent(name, fn)
    R.netEvents[name] = fn
end
function TriggerEvent(name, ...)
    for _, fn in ipairs(R.events[name] or {}) do fn(...) end
end

--- Simule un event réseau envoyé par le client `src`.
function R.clientSends(src, name, ...)
    local fn = R.netEvents[name]
    if not fn then error('event serveur non enregistré : ' .. name) end
    local args = table.pack(...)
    CreateThread(function()
        source = src
        fn(table.unpack(args, 1, args.n))
    end)
end

function TriggerLatentClientEvent(name, target, _, ...)
    return TriggerClientEvent(name, target, ...)
end

function TriggerClientEvent(name, target, ...)
    R.clientEvents[#R.clientEvents + 1] = { name = name, target = target, args = table.pack(...) }
    local h = R.clientHandlers and R.clientHandlers[name]
    if h then h(target, ...) end
end

-------------------------------------------------------------------------------
-- Joueurs et entités
-------------------------------------------------------------------------------
R.players = {}   -- src -> { ped, bucket }
R.entities = {}  -- handle -> entité
local nextHandle = 1000

local function newEntity(kind, x, y, z, h)
    nextHandle = nextHandle + 1
    local e = { handle = nextHandle, kind = kind, x = x, y = y, z = z, h = h or 0, bucket = 0,
        plate = '', lock = 1, frozen = false, state = {}, owner = -1, netId = nextHandle - 1000, model = 0 }
    R.entities[nextHandle] = e
    return e
end

function R.addPlayer(src, x, y, z)
    local ped = newEntity('ped', x, y, z or 30.0)
    R.players[src] = { ped = ped.handle, bucket = 0 }
    source = src
    TriggerEvent('playerJoining', src)
    return ped
end

function R.movePlayer(src, x, y)
    local ped = R.entities[R.players[src].ped]
    ped.x, ped.y = x, y
end

function R.removePlayer(src)
    R.entities[R.players[src].ped] = nil
    R.players[src] = nil
    source = src
    TriggerEvent('playerDropped', 'quit')
end

function GetPlayers()
    local out = {}
    for src in pairs(R.players) do out[#out + 1] = tostring(src) end
    return out
end
function GetPlayerPed(src) local p = R.players[tonumber(src)] return p and p.ped or 0 end
function GetPlayerName(src) return 'joueur' .. tostring(src) end
function GetPlayerRoutingBucket(src) local p = R.players[src] return p and p.bucket or 0 end
function IsPlayerAceAllowed() return true end
function IsPrincipalAceAllowed() return false end

function DoesEntityExist(h) return R.entities[h] ~= nil end
function GetEntityCoords(h) local e = R.entities[h] return e and vector3(e.x, e.y, e.z) or vector3(0, 0, 0) end
function GetEntityHeading(h) return R.entities[h] and R.entities[h].h or 0.0 end
function GetEntityRoutingBucket(h) return R.entities[h] and R.entities[h].bucket or 0 end
function SetEntityRoutingBucket(h, b) R.entities[h].bucket = b end
function GetEntityType(h) local e = R.entities[h] return e and (e.kind == 'vehicle' and 2 or 1) or 0 end
function GetEntityModel(h) return R.entities[h].model end
function GetEntityVelocity(h) local e = R.entities[h] return vector3(e and e.vx or 0, e and e.vy or 0, 0) end
function GetEntityHealth() return 1000 end
function GetVehicleEngineHealth(h) return R.entities[h] and R.entities[h].engine or 1000.0 end
function GetVehicleBodyHealth(h) return R.entities[h] and R.entities[h].body or 1000.0 end
function GetVehiclePetrolTankHealth() return 1000.0 end
function GetVehicleType() return 'automobile' end
function GetEntityPopulationType(h) local e = R.entities[h] return e and (e.popType or 7) or 0 end
--- Crée un véhicule PNJ (trafic ambiant, population 5) — comme le fait le jeu, pas un script.
function R.spawnTraffic(x, y, plate)
    local e = newEntity('vehicle', x, y, 30.0, 0.0)
    e.model, e.popType, e.plate = GetHashKey('blista'), 5, plate or ('NPC' .. e.handle)
    TriggerEvent('entityCreated', e.handle)
    return e.handle
end
-- Créateur : -1 = serveur (CreateVehicleServerSetter) ; R.createdBy(h, src) simule une création client
function NetworkGetFirstEntityOwner(h) local e = R.entities[h] return e and (e.firstOwner or -1) or -1 end
function R.createdBy(h, src) R.entities[h].firstOwner = src end
function GetVehicleNumberPlateText(h) return R.entities[h] and R.entities[h].plate or '' end
function SetVehicleNumberPlateText(h, p) R.entities[h].plate = p end
function GetVehicleDoorLockStatus(h) return R.entities[h] and R.entities[h].lock or 0 end
function SetVehicleDoorsLocked(h, s) R.entities[h].lock = s end
-- comme le vrai natif serveur : 1 si le moteur tourne, sinon false
function GetIsVehicleEngineRunning(h) return (R.entities[h] and R.entities[h].running == true) and 1 or false end
function FreezeEntityPosition(h, f) if R.entities[h] then R.entities[h].frozen = f end end
function SetEntityOrphanMode(h, m) if R.entities[h] then R.entities[h].orphan = m end end
function GetPedInVehicleSeat(h, seat) local e = R.entities[h] return e and e.driver or 0 end
function GetVehiclePedIsIn() return 0 end
function SetEntityCoords(h, x, y, z) local e = R.entities[h] e.x, e.y, e.z = x, y, z end

function DeleteEntity(h)
    if not R.entities[h] then return end
    R.entities[h] = nil
    TriggerEvent('entityRemoved', h)
end

function GetAllVehicles()
    local out = {}
    for h, e in pairs(R.entities) do if e.kind == 'vehicle' then out[#out + 1] = h end end
    return out
end

R.created = 0
function CreateVehicleServerSetter(model, vtype, x, y, z, h)
    local e = newEntity('vehicle', x, y, z, h)
    e.model = model
    R.created = R.created + 1
    TriggerEvent('entityCreated', e.handle)
    return e.handle
end

--- Propriétaire réseau simulé : joueur le plus proche à moins de 424 m.
function NetworkGetEntityOwner(h)
    local e = R.entities[h]
    if not e then return -1 end
    if e.forcedOwner then return e.forcedOwner end
    local best, bestD = -1, 424 * 424
    for src, p in pairs(R.players) do
        local ped = R.entities[p.ped]
        local d = (ped.x - e.x) ^ 2 + (ped.y - e.y) ^ 2
        if d < bestD and p.bucket == e.bucket then best, bestD = src, d end
    end
    return best
end
function NetworkGetNetworkIdFromEntity(h) return R.entities[h] and R.entities[h].netId or 0 end
function NetworkGetEntityFromNetworkId(netId)
    for h, e in pairs(R.entities) do if e.netId == netId then return h end end
    return 0
end

function Entity(h)
    local e = R.entities[h]
    local st = e and e.state or {}
    return { state = setmetatable({}, {
        __index = function(_, k)
            if k == 'set' then return function(_, key, value) st[key] = value end end
            return st[k]
        end,
    }) }
end

-------------------------------------------------------------------------------
-- Divers runtime
-------------------------------------------------------------------------------
function IsDuplicityVersion() return true end
function GetInvokingResource() return 'sim' end
function GetCurrentResourceName() return 'bluff-persist' end
-- état des autres ressources (R.resourceStates[nom] = 'started' pour simuler une ressource démarrée)
R.resourceStates = {}
function GetResourceState(name) return R.resourceStates[name] or 'missing' end
function GetConvar(_, default) return default end
function LoadResourceFile(_, path)
    local f = io.open(path, 'r')
    if not f then return nil end
    local s = f:read('a') f:close()
    return s
end
function PerformHttpRequest() end
function GetHashKey(s)
    local h = 0
    for i = 1, #s do
        h = (h + s:byte(i)) & 0xFFFFFFFF
        h = (h + (h << 10)) & 0xFFFFFFFF
        h = h ~ (h >> 6)
    end
    h = (h + (h << 3)) & 0xFFFFFFFF
    h = h ~ (h >> 11)
    h = (h + (h << 15)) & 0xFFFFFFFF
    if h >= 0x80000000 then h = h - 0x100000000 end
    return h
end
joaat = GetHashKey

json = require 'tools.sim.json'

R.myExports = {}
exports = setmetatable({}, {
    __call = function(_, name, fn) R.myExports[name] = fn end,
    __index = function(_, res)
        return setmetatable({}, { __index = function(_, fn)
            return function(_, ...)
                local impl = R.exports[res] and R.exports[res][fn]
                if impl then return impl(...) end
                return nil
            end
        end })
    end,
})
R.exports = {
    -- qbx_vehiclekeys : l'état des portières vit dans le statebag `doorslockstate`
    qbx_vehiclekeys = {
        SetLockState = function(h, state)
            local e = R.entities[h]
            if not e then return end
            e.state = e.state or {}
            e.state.doorslockstate = state == 'lock' and 2 or 1
        end,
    },
}

-------------------------------------------------------------------------------
-- ox_lib / oxmysql
-------------------------------------------------------------------------------
R.callbacks = {}
R.commands = {}
R.logs = {}
lib = {
    addAce = function() end,
    logger = function(_, event, message) R.logs[#R.logs + 1] = event .. ' ' .. message end,
    addCommand = function(name, _, fn) R.commands[name] = fn end,
    callback = { register = function(name, fn) R.callbacks[name] = fn end },
}

local nextId = 0
R.db = { inserts = 0, transactions = 0, queries = 0, rows = {} }
MySQL = {
    ready = function(fn) R.readyFn = fn end,
    query = { await = function(q)
        R.db.queries = R.db.queries + 1
        if q:find('FROM persist_vehicles$') or q:find('FROM persist_vehicles%s*$') then return R.db.rows end
        return {}
    end },
    insert = { await = function()
        nextId = nextId + 1
        R.db.inserts = R.db.inserts + 1
        return nextId
    end },
    single = { await = function(q, params)
        R.db.queries = R.db.queries + 1
        if R.sqlSingle then return R.sqlSingle(q, params) end
        return nil
    end },
    update = { await = function() return 1 end },
    transaction = setmetatable({ await = function(qs)
        R.db.transactions = R.db.transactions + 1
        R.db.lastTransactionSize = #qs
        if R.failTransactions then return false end
        return true
    end }, { __call = function(_, qs) R.db.transactions = R.db.transactions + 1 R.db.lastTransactionSize = #qs end }),
}

function R.setNextId(n) nextId = n end

return R
