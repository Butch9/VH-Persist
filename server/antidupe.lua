--[[
    Anti-doublon : un véhicule ne doit exister qu'une fois en jeu.

    Index des plaques des véhicules NON persistés en jeu, tenu à jour par
    événements (entityCreated / entityRemoved) au lieu de parcourir
    GetAllVehicles à chaque spawn. Une reconstruction complète, étalée,
    sert de filet de sécurité. Le trafic PNJ n'est pas suivi.

    Utilisé par le streamer :
      AntiDupe.checkBeforeSpawn(rec)  avant de faire apparaître un véhicule
      AntiDupe.sweep(yield)           balayage périodique des véhicules en jeu
      AntiDupe.rebuild()              reconstruction complète de l'index
]]
local config = require 'config.server'
local U = require 'shared.utils'
local Store = require 'server.store'
local Bridge = require 'bridge.server'
local Persist = require 'server.persist'
local Security = require 'server.security'

local AntiDupe = { stats = { ambientIgnored = 0, copies = 0 } }

local foreignPlates = {}   -- plaque -> entité
local foreignByEntity = {} -- entité -> plaque

-------------------------------------------------------------------------------
-- Trafic PNJ : les véhicules du trafic ambiant ne sont jamais des véhicules de
-- garage, inutile de suivre leur plaque. Types de population GTA :
-- 0 inconnu, 1 aléatoire permanent, 2 aléatoire garé, 3 patrouille, 4 scénario,
-- 5 ambiant, 6 permanent, 7 mission (créé par un script : garages, spawns…).
-- À VÉRIFIER : valeurs renvoyées côté serveur par GetEntityPopulationType (OneSync).
-- Si le natif est absent ou renvoie un type non listé, le véhicule est suivi.
-------------------------------------------------------------------------------
local ignoredPopulation = {}
for _, t in ipairs(config.AntiDupe.ignorePopulationTypes) do ignoredPopulation[t] = true end
local hasPopulationNative = type(GetEntityPopulationType) == 'function'

function AntiDupe.isAmbient(entity)
    if not hasPopulationNative then return false end
    local ok, pop = pcall(GetEntityPopulationType, entity)
    return ok and ignoredPopulation[pop] == true
end

-------------------------------------------------------------------------------
-- Index des plaques
-------------------------------------------------------------------------------
local function untrack(entity)
    local plate = foreignByEntity[entity]
    if plate then
        foreignByEntity[entity] = nil
        if foreignPlates[plate] == entity then foreignPlates[plate] = nil end
    end
end

local function track(entity)
    untrack(entity)
    if Store.byEntity[entity] or not DoesEntityExist(entity) then return end
    local plate = U.normalizePlate(GetVehicleNumberPlateText(entity))
    if plate and plate ~= '' then
        foreignPlates[plate] = entity
        foreignByEntity[entity] = plate
    end
end

-- Plaque lue 1 s puis 5 s après la création (le temps que la ressource qui l'a créé la définisse)
AddEventHandler('entityCreated', function(entity)
    -- L'entité peut déjà avoir été supprimée quand l'événement arrive (création puis
    -- suppression immédiate, fréquente à la connexion d'un joueur) : GetEntityType
    -- lèverait alors « Tried to access invalid entity ».
    if not DoesEntityExist(entity) or GetEntityType(entity) ~= 2 then return end
    if AntiDupe.isAmbient(entity) then
        AntiDupe.stats.ambientIgnored = AntiDupe.stats.ambientIgnored + 1
        return
    end
    SetTimeout(1000, function() track(entity) end)
    SetTimeout(5000, function() track(entity) end)
end)

AddEventHandler('entityRemoved', function(entity)
    if foreignByEntity[entity] then untrack(entity) end
end)

--- Reconstruction complète de l'index (filet de sécurité si un événement a été manqué),
--- très étalée : 8 véhicules toutes les 100 ms (≈ 10 s pour 800 véhicules), sans pic.
--- Les véhicules suivis par événement pendant la reconstruction sont conservés. Bloquant.
function AntiDupe.rebuild()
    local vehicles = GetAllVehicles()
    local fresh, freshByEntity = {}, {}
    for i = 1, #vehicles do
        local veh = vehicles[i]
        if not Store.byEntity[veh] and DoesEntityExist(veh) and not AntiDupe.isAmbient(veh) then
            local plate = U.normalizePlate(GetVehicleNumberPlateText(veh))
            if plate and plate ~= '' then
                fresh[plate] = veh
                freshByEntity[veh] = plate
            end
        end
        if i % 8 == 0 then Wait(100) end
    end
    -- créés pendant le parcours (suivis par entityCreated) : gardés
    for veh, plate in pairs(foreignByEntity) do
        if not freshByEntity[veh] and not Store.byEntity[veh] and DoesEntityExist(veh) then
            fresh[plate] = veh
            freshByEntity[veh] = plate
        end
    end
    foreignPlates, foreignByEntity = fresh, freshByEntity
end

--- Entité non persistée suivie pour cette plaque (diagnostic / tests), ou nil.
function AntiDupe.tracked(plate)
    return foreignPlates[plate]
end

--- Entité non persistée portant réellement cette plaque (vérifiée avec les natifs), ou nil.
local function liveForeign(plate)
    local other = foreignPlates[plate]
    if not other then return nil end
    if Store.byEntity[other] or not DoesEntityExist(other)
        or U.normalizePlate(GetVehicleNumberPlateText(other)) ~= plate then
        untrack(other)
        return nil
    end
    return other
end

-------------------------------------------------------------------------------
-- Copies : une entité NON persistée qui porte la plaque d'un véhicule persistant.
--   - copie d'un véhicule persistant EN JEU : jamais légitime (qbx_garages refuse de sortir
--     un véhicule dont la plaque est déjà sur la map) → supprimée (AntiDupe.duplicates) ;
--   - copie d'un véhicule « en données » : légitime seulement si son origine est prouvée
--     (Persist.provenOrigin : créée par le garage pour CE véhicule) → persistance transférée.
-- Une copie créée par un client (executor) vaut un avertissement de sécurité à son créateur.
-------------------------------------------------------------------------------
local function handleCopy(entity, plate, rec, why)
    untrack(entity)
    local delete = config.AntiDupe.duplicates == 'delete'
    local creator = Security.createdByClient(entity)
    local message = ('copie de la plaque %s (véhicule %s, %s) : %s'):format(
        plate, rec.id, why, delete and 'supprimée' or 'signalée')
    if creator then
        Security.strike(creator, 'anti-dupe', message .. ' — créée par ce joueur')
    else
        Bridge.logs.log(0, 'anti-dupe', message)
    end
    if delete and DoesEntityExist(entity) then DeleteEntity(entity) end
    AntiDupe.stats.copies = AntiDupe.stats.copies + 1
    return delete
end

-------------------------------------------------------------------------------
-- Contrôles
-------------------------------------------------------------------------------
--- Un véhicule non persisté avec la même plaque est-il déjà en jeu ?
--- Renvoie true si le spawn peut avoir lieu (aucune copie, ou copie supprimée).
function AntiDupe.checkBeforeSpawn(rec)
    local other = liveForeign(rec.plate)
    if not other then return true end
    if U.toSigned32(GetEntityModel(other)) ~= rec.hash or Security.createdByClient(other) then
        -- autre modèle ou créée par un client : jamais une sortie de garage légitime
        return handleCopy(other, rec.plate, rec, 'avant spawn')
    end
    if rec.vehicleId and Persist.provenOrigin(other, rec) then
        -- sorti du garage entre-temps (fourrière…) : l'entité vivante gagne, la persistance lui est transférée
        untrack(other)
        Bridge.logs.log(0, 'anti-dupe', ('véhicule %s (%s) déjà en jeu : persistance transférée'):format(rec.id, rec.plate))
        Persist.unregister(rec.id, 'superseded')
        Persist.register(other, {})
        return false
    end
    -- origine non prouvée (autre script serveur ?) : rien n'est supprimé, spawn reporté
    if not rec.dupeLogged then
        rec.dupeLogged = true
        Bridge.logs.log(0, 'anti-dupe', ('véhicule %s : plaque %s déjà en jeu (origine non prouvée), spawn reporté'):format(rec.id, rec.plate))
    end
    rec.retryAt = GetGameTimer() + 60000
    Store.setState(rec, 'data')
    return false
end

local sweepRejected, sweeps = {}, 0 -- copies déjà signalées (mode 'log')
-- Fenêtre de course : une copie prouvée (garage) apparue pendant que le streamer faisait
-- apparaître le véhicule persistant (index pas encore à jour) gagne si notre entité a moins de 15 s.
local RACE_MS = 15000

--- Filet de sécurité : une entité non persistée porte la plaque d'un véhicule persistant
--- EN JEU. Le véhicule persistant n'est jamais remplacé ; la copie est supprimée (ou signalée).
--- Parcourt les plaques NON persistées suivies (souvent peu nombreuses, trafic exclu) plutôt
--- que tous les véhicules en jeu. yield : appelé entre deux véhicules (étalement).
function AntiDupe.sweep(yield)
    sweeps = sweeps + 1
    if sweeps % 40 == 0 then sweepRejected = {} end
    -- copie : on cède la main pendant le parcours
    local plates, n = {}, 0
    for plate in pairs(foreignPlates) do n = n + 1 plates[n] = plate end
    for i = 1, n do
        yield()
        local plate = plates[i]
        local id = Store.byPlate[plate]
        local rec = id and Store.records[id]
        local candidate = rec and rec.spawnState == 'live' and foreignPlates[plate]
        if candidate and not sweepRejected[candidate] then
            local other = liveForeign(plate)
            if other and rec.spawnedAt and GetGameTimer() - rec.spawnedAt < RACE_MS
                and Persist.provenOrigin(other, rec) then
                -- Course : le garage a sorti ce véhicule (origine prouvée) juste avant que le
                -- streamer fasse apparaître la copie persistante. Le véhicule du garage gagne.
                untrack(other)
                Bridge.logs.log(0, 'anti-dupe', ('véhicule %s (%s) sorti du garage pendant son spawn : persistance transférée'):format(rec.id, plate))
                Persist.unregister(rec.id, 'superseded', { deleteEntity = true })
                CreateThread(function() Persist.register(other, {}) end)
            elseif other and not handleCopy(other, plate, rec, 'en jeu') then
                sweepRejected[other] = true
            end
        end
    end
end

return AntiDupe
