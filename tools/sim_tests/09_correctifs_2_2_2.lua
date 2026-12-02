--[[
    Correctifs 2.2.2 (constatés au premier test en jeu)
    - entityCreated sur une entité déjà supprimée : pas d'erreur de natif
    - respawn d'un véhicule possédé : statebag serveur `vehicleid` (clés du propriétaire)
    luacheck: ignore 211 212 213 311 411 412 421 431 432
]]
local ctx = ...
local R = require 'tools.sim.runtime'
local check = ctx.check
local Store = ctx.Store

-- 1. entityCreated pour une entité disparue. Le vrai natif lève une erreur sur un handle
--    invalide (le natif simulé renvoyait 0, ce qui masquait le bug) : on le rend strict ici.
do
    local lenient = GetEntityType
    GetEntityType = function(h)
        if R.entities[h] == nil then error('Tried to access invalid entity: ' .. tostring(h)) end
        return lenient(h)
    end
    local ok, err = pcall(TriggerEvent, 'entityCreated', 987654)
    GetEntityType = lenient
    check('entityCreated : entité déjà supprimée ignorée sans erreur', ok, err)
end

-- 2. Respawn : `vehicleid` posé pour un véhicule possédé, jamais pour un véhicule staff
local function respawnOne(pred)
    local target
    for _, rec in pairs(Store.records) do
        if rec.spawnState == 'data' and not rec.removed and pred(rec) then target = rec break end
    end
    if not target then return nil end
    R.movePlayer(1, target.x, target.y)
    R.advance(15000)
    return target
end

local owned = respawnOne(function(rec) return rec.vehicleId ~= nil end)
check('respawn possédé : un véhicule « en données » disponible', owned ~= nil)
if owned then
    local e = owned.entity and R.entities[owned.entity]
    check('respawn possédé : entité recréée', e ~= nil, owned.spawnState)
    check('respawn possédé : statebag vehicleid = id du garage', e and e.state.vehicleid == owned.vehicleId,
        e and tostring(e.state.vehicleid))
end

local staff = respawnOne(function(rec) return rec.vehicleId == nil end)
check('respawn staff : un véhicule « en données » disponible', staff ~= nil)
if staff then
    local e = staff.entity and R.entities[staff.entity]
    check('respawn staff : entité recréée', e ~= nil, staff.spawnState)
    check('respawn staff : aucune statebag vehicleid', e and e.state.vehicleid == nil)
end

-- 3. Ré-adoption (restart de la ressource) d'un véhicule possédé créé sans `vehicleid`
--    (entité apparue avec une version antérieure) : la statebag est posée
R.movePlayer(1, -9000.0, -9000.0) -- tout repasse « en données »
R.advance(15000)
local old
for _, rec in pairs(Store.records) do
    if rec.spawnState == 'data' and not rec.removed and rec.vehicleId then old = rec break end
end
check('ré-adoption possédé : un véhicule « en données » disponible', old ~= nil)
if old then
    local ent = CreateVehicleServerSetter(old.hash, 'automobile', old.x, old.y, old.z, 0.0)
    Entity(ent).state:set('persistentId', old.id, true)
    Entity(ent).state:set('qbxp:ready', true, true)
    require('server.spawner').adoptExisting()
    check('ré-adoption possédé : entité reprise', old.entity == ent)
    check('ré-adoption possédé : statebag vehicleid posée', R.entities[ent].state.vehicleid == old.vehicleId,
        tostring(R.entities[ent].state.vehicleid))
end
R.advance(3000)
