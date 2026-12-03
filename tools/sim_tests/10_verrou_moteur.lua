--[[
    Correctifs verrou / moteur (constatés en jeu)
    - véhicule laissé ouvert : recréé avec le statebag `doorslockstate` = 1 (sinon
      qbx_vehiclekeys le prend pour un véhicule de PNJ et tire son verrou au sort)
    - verrou lu dans le statebag de qbx_vehiclekeys (source de vérité), pas seulement le natif
    - moteur laissé allumé sans conducteur : enregistré au despawn par éloignement
    - véhicule rendu persistant (/persist, sortie de garage) : ré-adopté tel quel au restart de la
      ressource (statebag qbxp:ready), pas supprimé puis recréé
    luacheck: ignore 211 212 213 311 411 412 421 431 432
]]
local ctx = ...
local R = require 'tools.sim.runtime'
local check = ctx.check
local Store = ctx.Store
local F = Store.F

local function pickLive()
    R.movePlayer(1, -9000.0, -9000.0)
    R.advance(15000)
    for _, rec in pairs(Store.records) do
        if rec.spawnState == 'data' and not rec.removed and rec.vehicleId then
            R.movePlayer(1, rec.x, rec.y)
            R.advance(15000)
            if rec.spawnState == 'live' then return rec end
        end
    end
end

local rec = pickLive()
check('verrou/moteur : un véhicule recréé disponible', rec ~= nil)
if rec then
    local e = R.entities[rec.entity]
    check('respawn : statebag doorslockstate posé',
        e.state.doorslockstate == (F.LOCKED & rec.flags ~= 0 and 2 or 1), tostring(e.state.doorslockstate))

    -- Le joueur déverrouille (qbx_vehiclekeys : statebag seul) et laisse tourner le moteur
    e.state.doorslockstate = 1
    e.lock = 2 -- natif serveur pas encore à jour : le statebag doit l'emporter
    e.running = true
    local id = rec.id

    R.movePlayer(1, -9000.0, -9000.0) -- éloignement : despawn
    R.advance(40000)
    check('despawn : véhicule repassé en données', rec.spawnState == 'data', rec.spawnState)
    check('despawn : verrou ouvert enregistré (statebag)', rec.flags & F.LOCKED == 0, rec.flags)
    check('despawn : moteur allumé enregistré', rec.flags & F.ENGINE ~= 0, rec.flags)

    R.movePlayer(1, rec.x, rec.y) -- retour
    R.advance(15000)
    local e2 = rec.entity and R.entities[rec.entity]
    check('retour : véhicule recréé', e2 ~= nil and rec.id == id, rec.spawnState)
    check('retour : portières ouvertes (natif)', e2 and e2.lock == 1, e2 and e2.lock)
    check('retour : portières ouvertes (qbx_vehiclekeys)', e2 and e2.state.doorslockstate == 1,
        e2 and tostring(e2.state.doorslockstate))
    check('retour : flag moteur transmis au client', rec.flags & F.ENGINE ~= 0, rec.flags)
end
R.movePlayer(1, -9000.0, -9000.0)
R.advance(40000)

-- Véhicule rendu persistant en jeu, puis restart de la ressource : ré-adopté, pas recréé
do
    local Persist = require 'server.persist'
    local Spawner = require 'server.spawner'
    local ent = CreateVehicleServerSetter(GetHashKey('sultan'), 'automobile', 8000.0, 8000.0, 30.0, 0.0)
    SetVehicleNumberPlateText(ent, 'READY001')
    local ok, id
    CreateThread(function() ok, id = Persist.register(ent, { owned = false, trusted = true }) end)
    R.advance(1000)
    check('register : véhicule persistant', ok == true and id ~= nil, tostring(id))
    check('register : statebag qbxp:ready posée', R.entities[ent] and R.entities[ent].state['qbxp:ready'] == true)
    local prec = id and Store.get(id)
    if prec then
        -- restart : la ressource oublie l'entité, qui reste en jeu
        Store.clearLive(prec)
        Spawner.adoptExisting()
        check('restart : véhicule ré-adopté (pas supprimé)', R.entities[ent] ~= nil and prec.entity == ent, prec.spawnState)
        require('server.persist').unregister(id, 'test', { deleteEntity = true })
    end
end

-- Gel staff : connu des clients par la statebag qbxp:frozen (sinon le client dégèle après l'application)
do
    local Persist = require 'server.persist'
    local ent = CreateVehicleServerSetter(GetHashKey('sultan'), 'automobile', 8100.0, 8100.0, 30.0, 0.0)
    SetVehicleNumberPlateText(ent, 'FROZ0001')
    local ok, id
    CreateThread(function() ok, id = Persist.register(ent, { owned = false, trusted = true }) end)
    R.advance(1000)
    local act
    CreateThread(function() act = R.callbacks['bluff-persist:server:admin:action'](1, id, 'freeze') end)
    R.advance(600)
    check('gel staff : statebag qbxp:frozen posée', act == true and R.entities[ent].state['qbxp:frozen'] == true, tostring(act))
    CreateThread(function() act = R.callbacks['bluff-persist:server:admin:action'](1, id, 'unfreeze') end)
    R.advance(600)
    check('dégel staff : statebag qbxp:frozen retirée', R.entities[ent].state['qbxp:frozen'] == nil)
    Persist.unregister(id, 'test', { deleteEntity = true })
end
