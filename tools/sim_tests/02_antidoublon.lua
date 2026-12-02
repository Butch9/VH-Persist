--[[
    Anti-doublon : copie d'un véhicule en données / en jeu, plaque clonée
    Exécuté par tools/sim_test.lua, dans l'ordre, sur le MÊME monde simulé que les fichiers
    précédents. Les objets partagés entre fichiers passent par `ctx` (les natifs simulés
    remplacés pour un test sont toujours restaurés à la fin de ce test).
    luacheck: ignore 211 212 213 311 411 412 421 431 432
]]
local ctx = ...
local R = require 'tools.sim.runtime'
local config = require 'config.server'
local check = ctx.check
local Persist = ctx.Persist
local Store = ctx.Store

-- 8. Anti-dupe : le véhicule « en données » est déjà en jeu (sorti du garage ailleurs)
local target
for _, rec in pairs(Store.records) do
    if rec.spawnState == 'data' and rec.vehicleId then target = rec break end
end
local targetPlate, targetId = target.plate, target.id
-- copie SANS preuve d'origine (pas créée par le garage) : rien n'est transféré ni supprimé, pas de doublon
local ext = CreateVehicleServerSetter(GetHashKey('sultan'), 'automobile', 3000.0, 3000.0, 30.0, 0.0)
SetVehicleNumberPlateText(ext, targetPlate)
R.movePlayer(1, target.x, target.y)
R.advance(20000)
check('anti-dupe : copie non prouvée → persistance conservée', Store.get(targetId) ~= nil and Store.getByEntity(ext) == nil)
local copies = 0
for _, e in pairs(R.entities) do if e.kind == 'vehicle' and e.plate == targetPlate then copies = copies + 1 end end
check('anti-dupe : copie non prouvée → pas de second spawn', copies == 1 and DoesEntityExist(ext), copies)
-- même copie, créée par le garage pour CE véhicule (statebag serveur vehicleid) : transfert
Entity(ext).state:set('vehicleid', target.vehicleId, false)
R.advance(65000)
local now = Store.getByPlate(targetPlate)
check('anti-dupe : ancien record remplacé', Store.get(targetId) == nil)
check('anti-dupe : persistance transférée à l\'entité vivante', now and now.entity == ext, now and now.entity)
local count = 0
for _, e in pairs(R.entities) do if e.kind == 'vehicle' and e.plate == targetPlate then count = count + 1 end end
check('anti-dupe : une seule entité avec cette plaque', count == 1, count)

-- 9. Doublon d'un véhicule persistant EN JEU (filet de sécurité périodique) : le véhicule
--    persistant n'est JAMAIS remplacé (même par une copie créée par le serveur), la copie est supprimée
local liveRec
for _, rec in pairs(Store.records) do if rec.spawnState == 'live' and rec.vehicleId then liveRec = rec break end end
local livePlate, oldEntity = liveRec.plate, liveRec.entity
local clone = CreateVehicleServerSetter(GetHashKey('sultan'), 'automobile', liveRec.x + 3.0, liveRec.y, 30.0, 0.0)
SetVehicleNumberPlateText(clone, livePlate)
Entity(clone).state:set('vehicleid', liveRec.vehicleId, false) -- même avec une « preuve » d'origine
R.advance(20000)
local after = Store.getByPlate(livePlate)
check('doublon en jeu : véhicule persistant conservé', DoesEntityExist(oldEntity) and after and after.entity == oldEntity)
check('doublon en jeu : copie supprimée', not DoesEntityExist(clone))

-- 9 bis. Course : le garage sort le véhicule (origine prouvée) au moment où le streamer fait
--        apparaître sa copie persistante → le véhicule du garage gagne, pas de doublon
do
    local raceRec
    for _, rec in pairs(Store.records) do
        if rec.spawnState == 'data' and rec.vehicleId and math.abs(rec.x) < 250 and math.abs(rec.y) < 250 then raceRec = rec break end
    end
    R.movePlayer(1, raceRec.x + 2.0, raceRec.y)
    R.advance(4000) -- la copie persistante apparaît
    check('course : copie persistante apparue', raceRec.spawnState == 'live' and raceRec.entity ~= nil, raceRec.spawnState)
    local racePlate, raceId, persistedEntity = raceRec.plate, raceRec.id, raceRec.entity
    local garageCopy = CreateVehicleServerSetter(raceRec.hash, 'automobile', raceRec.x + 6.0, raceRec.y, 30.0, 0.0)
    SetVehicleNumberPlateText(garageCopy, racePlate)
    Entity(garageCopy).state:set('vehicleid', raceRec.vehicleId, false) -- posé par qbx_garages
    TriggerEvent('entityCreated', garageCopy)
    R.advance(20000)
    local now2 = Store.getByPlate(racePlate)
    check('course : le véhicule du garage devient persistant', now2 and now2.entity == garageCopy and Store.get(raceId) == nil)
    check('course : la copie persistante est retirée', not DoesEntityExist(persistedEntity))
    local n = 0
    for _, en in pairs(R.entities) do if en.kind == 'vehicle' and en.plate == racePlate then n = n + 1 end end
    check('course : une seule entité avec cette plaque', n == 1, n)
end

-- 10. Plaque clonée sur un autre modèle : refus
local fake = CreateVehicleServerSetter(GetHashKey('adder'), 'automobile', 0.0, 0.0, 30.0, 0.0)
SetVehicleNumberPlateText(fake, livePlate)
local okFake, errFake
CreateThread(function() okFake, errFake = Persist.register(fake, { trusted = true }) end)
R.advance(600)
check('plaque clonée sur autre modèle refusée', okFake == false and errFake == 'model_mismatch', errFake)
DeleteEntity(fake)

-- partagé avec les fichiers suivants
ctx.Persist = Persist
ctx.Store = Store
