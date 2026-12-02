--[[
    Points d'entrée réseau client → serveur.
    C'est TOUTE la surface d'attaque côté réseau : chaque handler valide ses
    entrées. Aucun ne permet de spawner, déplacer ou supprimer un véhicule.
]]
local config = require 'config.server'
local U = require 'shared.utils'
local Bridge = require 'bridge.server'
local Security = require 'server.security'
local Snapshots = require 'server.snapshots'
local Spawner = require 'server.spawner'
local Persist = require 'server.persist'
local Exclusions = require 'server.exclusions'
local Store = require 'server.store'
local AntiDupe = require 'server.antidupe'

-------------------------------------------------------------------------------
-- Acquittement d'application des props
-- args : netId, token, correction { x, y, z, h } | nil
-------------------------------------------------------------------------------
RegisterNetEvent('qbx_persistence:server:applied', function(netId, token, correction)
    local src = source
    if not Store.ready then return end
    if not Security.allow(src, 'applied') then return end
    local entity, rec = Security.resolve(netId)
    if not rec or rec.spawnState ~= 'applying' then return end
    if rec.applyOwner ~= src or rec.applyToken ~= token or math.type(token) ~= 'integer' then return end

    local fix
    if correction ~= nil then
        fix = Security.validCorrection(correction, rec)
        if not fix then
            Security.strike(src, 'bad-event', ('correction de position refusée pour le véhicule %s'):format(rec.id))
        end
    end
    Spawner.onApplied(rec, entity, fix)
end)

-------------------------------------------------------------------------------
-- Snapshot d'un véhicule persistant
-- args : netId, reason, payload { props, extra }, reqId|nil
-------------------------------------------------------------------------------
local validReasons = { exit = true, engine = true, damage = true, request = true }

RegisterNetEvent('qbx_persistence:server:snapshot', function(netId, reason, payload, reqId)
    local src = source
    if not Store.ready then return end
    -- Réponse à une demande du serveur : bornée par le serveur lui-même (une demande en
    -- attente, pour CE véhicule). Tout le reste passe par le rate limit, y compris les
    -- envois mal formés (sinon ils pourraient inonder les logs).
    local requestedId = reason == 'request' and math.type(reqId) == 'integer' and Snapshots.pendingFor(src, reqId)
    if not requestedId and not Security.allow(src, 'snapshot') then return end
    if not validReasons[reason] or type(payload) ~= 'table' then
        Security.strike(src, 'bad-event', 'snapshot mal formé')
        return
    end
    if reason == 'request' and not requestedId then return end -- non sollicité
    local entity, rec = Security.resolve(netId)
    if not rec then return end
    if requestedId and rec.id ~= requestedId then
        -- demande en attente pour un autre véhicule : contournement du rate limit
        Security.strike(src, 'bad-event', ('réponse à la demande %d pour le mauvais véhicule'):format(reqId))
        return
    end
    -- jamais avant application des props ; 'despawning' = dernier snapshot demandé avant suppression
    if not rec.applied or (rec.spawnState ~= 'live' and rec.spawnState ~= 'despawning') then return end

    local allowed, why = Security.canReport(src, entity, reason == 'request')
    if not allowed then
        U.debug('snapshot refusé (%s) de %s pour %s', why, src, rec.id)
        if math.type(reqId) == 'integer' then Snapshots.resolveRequest(src, reqId, rec.id, false) end
        return
    end

    local ok = Snapshots.submit(src, rec, entity, reason, payload)
    if math.type(reqId) == 'integer' then Snapshots.resolveRequest(src, reqId, rec.id, ok) end
end)

-------------------------------------------------------------------------------
-- Candidat à la persistance automatique (le conducteur vient de descendre
-- d'un véhicule non persistant). Le serveur vérifie lui-même la propriété.
-------------------------------------------------------------------------------
local negativeCache = {} -- plaque -> horodatage d'expiration

RegisterNetEvent('qbx_persistence:server:candidate', function(netId)
    local src = source
    if not Store.ready then return end
    if not config.Save.autoPersistOwned or not Bridge.garage.enabled then return end
    if not Security.allow(src, 'candidate') then return end
    local entity, rec = Security.resolve(netId)
    if not entity or rec then return end
    if GetEntityType(entity) ~= 2 then return end
    if Entity(entity).state.persistentId then return end

    local allowed = Security.canReport(src, entity)
    if not allowed then return end
    if Exclusions.checkEntity(entity) then return end -- shell / intérieur : géré par un autre script

    -- Trafic PNJ volé : jamais un véhicule de garage, aucune requête SQL
    if AntiDupe.isAmbient(entity) then return end

    local plate = U.normalizePlate(GetVehicleNumberPlateText(entity))
    if not plate or plate == '' then return end
    local now = os.time()
    if negativeCache[plate] and negativeCache[plate] > now then return end

    local owned = Bridge.garage.lookupByPlate(plate)
    if not owned or owned.state ~= 'out' then
        negativeCache[plate] = now + config.Security.candidateCooldown
        return
    end

    -- Jamais de remplacement d'un véhicule déjà en jeu depuis ce chemin : un client pourrait
    -- cloner la plaque d'un autre joueur pour faire supprimer son véhicule.
    local ok, res = Persist.register(entity, { owned = owned, src = src })
    if not ok and (res == 'plate_conflict' or res == 'model_mismatch') then
        Security.strike(src, 'incoherence', ('plaque %s déjà en jeu ou sur un autre modèle (%s)'):format(plate, res))
    end
    U.debug('auto-persistance %s : %s %s', plate, tostring(ok), tostring(res))
end)

-- Nettoyage périodique du cache négatif
U.every('cache des candidats', 300000, function()
    local now = os.time()
    for plate, exp in pairs(negativeCache) do
        if exp <= now then negativeCache[plate] = nil end
    end
end)

return true
