--[[
    Démarrage : points d'entrée avant le démarrage, chargement de 400 véhicules
    Exécuté par tools/sim_test.lua, dans l'ordre, sur le MÊME monde simulé que les fichiers
    précédents. Les objets partagés entre fichiers passent par `ctx` (les natifs simulés
    remplacés pour un test sont toujours restaurés à la fin de ce test).
    luacheck: ignore 211 212 213 311 411 412 421 431 432
]]
local ctx = ...
local R = require 'tools.sim.runtime'
local config = require 'config.server'
local check = ctx.check


-- État garage simulé : par défaut tout véhicule joueur est « sorti » (0)
local garageState = {}
R.sqlSingle = function(q, params)
    if q:find('AS state, ') and q:find('WHERE') and not q:find('AS id') then
        local s = garageState[params[1]]
        if s == 'deleted' then return nil end
        return { state = s or 0, citizenid = 'CIT' .. params[1] }
    end
    if q:find('AS id, ') then -- lookupByPlate
        local plate = params[1]
        local vid = R.plateToVehicleId and R.plateToVehicleId[plate]
        if vid then return { id = vid, citizenid = 'CIT' .. vid, state = garageState[vid] or 0, model = 'sultan' } end
        return nil
    end
    return nil
end

-- Clients simulés : acquittent l'application, répondent aux demandes de snapshot
R.clientHandlers = {
    ['qbx_persistence:client:apply'] = function(target, netId, token)
        R.clientSends(target, 'qbx_persistence:server:applied', netId, token, nil)
    end,
    ['qbx_persistence:client:requestSnapshot'] = function(target, netId, reqId)
        local h = NetworkGetEntityFromNetworkId(netId)
        local e = R.entities[h]
        if not e then return end
        R.clientSends(target, 'qbx_persistence:server:snapshot', netId, 'request',
            { props = { plate = e.plate, model = e.model, bodyHealth = 1000.0 }, extra = { engineOn = false } }, reqId)
    end,
}

-- 400 véhicules dans le chunk (0,0) : grille 20 x 20 espacée de 12 m
R.plateToVehicleId = {}
for i = 1, 400 do
    local gx, gy = (i - 1) % 20, (i - 1) // 20
    local owned = i % 2 == 0
    local plate = ('SIM%05d'):format(i)
    R.db.rows[#R.db.rows + 1] = {
        id = i, vehicle_id = owned and (1000 + i) or nil, citizenid = owned and ('CIT' .. (1000 + i)) or nil,
        plate = plate, model = 'sultan', model_hash = GetHashKey('sultan'), vtype = 'automobile',
        x = 5.0 + gx * 12.0, y = 5.0 + gy * 12.0, z = 30.0, heading = 90.0,
        chunk_x = 0, chunk_y = 0, bucket = 0, flags = owned and 0 or 16, props_hash = 777, last_interaction = os.time(),
    }
    if owned then R.plateToVehicleId[plate] = 1000 + i end
end
-- un véhicule enregistré dans une zone désormais exclue (shell dans le ciel) : retiré au démarrage
R.db.rows[#R.db.rows + 1] = {
    id = 401, vehicle_id = nil, citizenid = nil, plate = 'SIMSKY', model = 'sultan', model_hash = GetHashKey('sultan'),
    vtype = 'automobile', x = 50.0, y = 50.0, z = 1500.0, heading = 0.0, chunk_x = 0, chunk_y = 0, bucket = 0,
    flags = 16, props_hash = 777, last_interaction = os.time(),
}
R.setNextId(500)

-- Boot
require 'server.main'
local Store = require 'server.store'
local Streamer = require 'server.streamer'
local Persist = require 'server.persist'

-- getStatesForPersisted (query multi-lignes) : on renvoie les véhicules joueurs « sortis »
local origQuery = MySQL.query.await
MySQL.query.await = function(q, p)
    if q:find('INNER JOIN persist_vehicles') then
        local rows = {}
        for _, r in ipairs(R.db.rows) do
            if r.vehicle_id then rows[#rows + 1] = { id = r.vehicle_id, state = 0, citizenid = r.citizenid } end
        end
        return rows
    end
    return origQuery(q, p)
end

-- 0. Avant la fin du démarrage : tous les points d'entrée refusent le travail
local Diagnostics = require 'server.diagnostics'
do
    R.addPlayer(50, 9000.0, 9000.0)
    local pre = CreateVehicleServerSetter(GetHashKey('sultan'), 'automobile', 9001.0, 9000.0, 30.0, 0.0)
    SetVehicleNumberPlateText(pre, 'SIM00001') -- plaque d'un véhicule persistant en base
    R.entities[pre].driver = R.players[50].ped
    local inserts0 = R.db.inserts
    R.clientSends(50, 'qbx_persistence:server:candidate', R.entities[pre].netId)
    R.clientSends(50, 'qbx_persistence:server:snapshot', R.entities[pre].netId, 'exit', { props = {} })
    R.clientSends(50, 'qbx_persistence:server:applied', R.entities[pre].netId, 1, nil)
    local okExp, errExp
    CreateThread(function() okExp, errExp = R.myExports.SetPersistent(pre, true) end)
    local myList, staffList
    CreateThread(function() myList = R.callbacks['qbx_persistence:server:getMyVehicles'](50) end)
    CreateThread(function() staffList = R.callbacks['qbx_persistence:server:admin:list'](50, 0) end)
    R.advance(1000)
    check('avant démarrage : export SetPersistent refusé', okExp == false and errExp == 'not_ready', errExp)
    check('avant démarrage : aucune insertion en base', R.db.inserts == inserts0)
    check('avant démarrage : callbacks refusés', myList == false and staffList == false)
    check('avant démarrage : ForceSave refusé', R.myExports.ForceSave(1) == false)
    check('avant démarrage : statut « non prêt »', R.myExports.GetStatus().ready == false)
    DeleteEntity(pre)
    R.removePlayer(50)
end

R.readyFn()
R.advance(500)
check('autodiagnostic : sain après le démarrage', select(2, Diagnostics.run()) == 0, table.concat(Diagnostics.run(), ' | '))
check('boot : 400 véhicules chargés', Store.count == 400, Store.count)
check('boot : aucune entité sans joueur', Store.liveCount == 0)

local function vehicleEntities()
    local n = 0
    for _, e in pairs(R.entities) do if e.kind == 'vehicle' then n = n + 1 end end
    return n
end

local function countState(state)
    local n = 0
    for _, rec in pairs(Store.records) do if rec.spawnState == state then n = n + 1 end end
    return n
end

-- partagé avec les fichiers suivants
ctx.Diagnostics = Diagnostics
ctx.Persist = Persist
ctx.Store = Store
ctx.countState = countState
ctx.garageState = garageState
ctx.vehicleEntities = vehicleEntities
