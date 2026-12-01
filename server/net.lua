--[[
    Points d'entrée réseau client → serveur.
    C'est TOUTE la surface d'attaque côté réseau : chaque handler valide ses
    entrées. Aucun ne permet de spawner, déplacer ou supprimer un véhicule.
]]
local config = require 'config'
local U = require 'shared.utils'
local Bridge = require 'bridge.server'
local Security = require 'server.security'
local Snapshots = require 'server.snapshots'
local Spawner = require 'server.spawner'
local Persist = require 'server.persist'
local Exclusions = require 'server.exclusions'

-------------------------------------------------------------------------------
-- Acquittement d'application des props
-- args : netId, token, correction { x, y, z, h } | nil
-------------------------------------------------------------------------------
RegisterNetEvent('qbx_persistence:server:applied', function(netId, token, correction)
    local src = source
    if not Security.allow(src, 'applied') then return end
    local entity, rec = Security.resolve(netId)
    if not rec or rec.spawnState ~= 'applying' then return end
    if rec.applyOwner ~= src or rec.applyToken ~= token or math.type(token) ~= 'integer' then return end

    local fix
    if type(correction) == 'table' then
        local x, y, z, h = tonumber(correction.x), tonumber(correction.y), tonumber(correction.z), tonumber(correction.h)
        -- correction acceptée seulement à proximité de la position connue
        if x and y and z and h and U.dist2(x, y, rec.x, rec.y) <= 50.0 * 50.0 then
            fix = { x = x, y = y, z = z, h = h }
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
    if not validReasons[reason] or type(payload) ~= 'table' then
        Security.strike(src, 'bad-event', 'snapshot mal formé')
        return
    end
    if reason == 'request' then
        -- réponse à une demande du serveur : bornée par le serveur lui-même
        if math.type(reqId) ~= 'integer' or not Snapshots.hasPending(src, reqId) then return end
    elseif not Security.allow(src, 'snapshot') then
        return
    end
    local entity, rec = Security.resolve(netId)
    if not rec then return end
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
    if not config.Save.autoPersistOwned or not Bridge.garage.enabled then return end
    if not Security.allow(src, 'candidate') then return end
    local entity, rec = Security.resolve(netId)
    if not entity or rec then return end
    if GetEntityType(entity) ~= 2 then return end
    if Entity(entity).state.persistentId then return end

    local allowed = Security.canReport(src, entity)
    if not allowed then return end
    if Exclusions.checkEntity(entity) then return end -- shell / intérieur : géré par un autre script

    local plate = U.normalizePlate(GetVehicleNumberPlateText(entity))
    if not plate or plate == '' then return end
    local now = os.time()
    if negativeCache[plate] and negativeCache[plate] > now then return end

    local owned = Bridge.garage.lookupByPlate(plate)
    if not owned or owned.state ~= 'out' then
        negativeCache[plate] = now + config.Security.candidateCooldown
        return
    end

    local ok, res = Persist.register(entity, { owned = owned, src = src, preferNew = true })
    U.debug('auto-persistance %s : %s %s', plate, tostring(ok), tostring(res))
end)

-- Nettoyage périodique du cache négatif
CreateThread(function()
    while true do
        Wait(300000)
        local now = os.time()
        for plate, exp in pairs(negativeCache) do
            if exp <= now then negativeCache[plate] = nil end
        end
    end
end)

return true
