--[[
    Politiques de gestion du monde : abandon, véhicule détruit, véhicule dans l'eau,
    envoi en fourrière (aussi utilisé par le panneau staff).
]]
local config = require 'config'
local U = require 'shared.utils'
local L = require 'shared.locale'
local Store = require 'server.store'
local Bridge = require 'bridge.server'
local Saver = require 'server.saver'
local Snapshots = require 'server.snapshots'
local Persist = require 'server.persist'

local F, D = Store.F, Store.D
local cfg = config.Policies

local Policies = { stats = { applied = 0 } }

local validActions = { impound = true, insurance = true, keep = true, delete = true }
for _, key in ipairs({ 'destroyed', 'water', 'abandonAction' }) do
    if not validActions[cfg[key]] then
        U.warn('Policies.%s invalide (%s) : "impound" utilisé', key, tostring(cfg[key]))
        cfg[key] = 'impound'
    end
end

local function notifyOwner(rec, key, ...)
    if not rec.citizenid then return end
    local src = Bridge.framework.getSourceByCitizenId(rec.citizenid)
    if src then Bridge.framework.notify(src, L(key, ...), 'inform') end
end

--- Applique une action à un véhicule. reason : texte libre pour les logs.
function Policies.apply(rec, action, reason, src)
    if not rec or rec.removed then return false end
    if not validActions[action] then return false end

    if action == 'keep' then
        if reason == 'destroyed' and not U.hasFlag(rec.flags, F.DESTROYED) then
            rec.flags = rec.flags | F.DESTROYED
            Saver.markDirty(rec, D.META)
        end
        return true
    end

    if rec.vehicleId and Bridge.garage.enabled then
        if action == 'impound' then
            Bridge.garage.setState(rec.vehicleId, 'impounded', {
                garage = config.Garage.impoundGarage, depotPrice = cfg.impoundPrice,
            })
        elseif action == 'insurance' then
            Bridge.garage.setState(rec.vehicleId, 'garaged')
        end
    end

    local plate = rec.plate
    Persist.unregister(rec.id, reason, { deleteEntity = true })
    notifyOwner(rec, 'notify_' .. action, plate, L('reason_' .. tostring(reason)))
    Bridge.logs.log(src or 0, 'policy:' .. action, ('véhicule %s (%s) : %s'):format(rec.id, plate, tostring(reason)))
    Policies.stats.applied = Policies.stats.applied + 1
    return true
end

-------------------------------------------------------------------------------
-- Détruit / dans l'eau : évalué à chaque snapshot
-------------------------------------------------------------------------------
local function serverSaysDestroyed(entity)
    if not entity or not DoesEntityExist(entity) then return false end
    -- À VÉRIFIER : valeurs serveur d'une épave (moteur ≈ -4000 après explosion)
    return GetVehicleEngineHealth(entity) <= -3900.0 or GetEntityHealth(entity) <= 0
end

local function evaluate(rec, entity, extra)
    rec.lastSubmerged = type(extra.submerged) == 'number' and extra.submerged or 0
    if rec.policyPending then return end

    -- « détruit » doit être confirmé par l'état serveur (un client ne peut pas le simuler)
    local destroyed = extra.destroyed == true and serverSaysDestroyed(entity)
    local submerged = rec.lastSubmerged >= cfg.waterLevel
    if not destroyed and not submerged then return end

    local action = destroyed and cfg.destroyed or cfg.water
    local reason = destroyed and 'destroyed' or 'water'
    if action == 'keep' then
        Policies.apply(rec, 'keep', reason)
        return
    end

    rec.policyPending = true
    U.debug('véhicule %s : %s, politique "%s" dans %d s', rec.id, reason, action, cfg.delay)
    SetTimeout(cfg.delay * 1000, function()
        rec.policyPending = nil
        if rec.removed then return end
        if rec.entity and DoesEntityExist(rec.entity) then
            if destroyed then
                if not serverSaysDestroyed(rec.entity) then return end -- réparé entre-temps
            else
                Snapshots.requestSnapshot(rec) -- état d'immersion à jour
                if rec.removed or (rec.lastSubmerged or 0) < cfg.waterLevel then return end
            end
        end
        Policies.apply(rec, action, reason)
    end)
end

Snapshots.onSnapshot = function(rec, entity, extra)
    evaluate(rec, entity, extra)
end

-------------------------------------------------------------------------------
-- Abandon
-------------------------------------------------------------------------------
function Policies.checkAbandoned()
    if cfg.abandonDays <= 0 then return 0 end
    local limit = os.time() - cfg.abandonDays * 86400
    -- parcours par id (pas de pairs : on peut céder la main sans risque), étalé :
    -- 200 ids toutes les 100 ms → 20 000 véhicules examinés en ~10 s
    local list = {}
    for id = 1, Store.maxId do
        if id % 200 == 0 then Wait(100) end
        local rec = Store.records[id]
        if rec and rec.spawnState == 'data' and rec.lastInteraction > 0 and rec.lastInteraction < limit
            and (rec.vehicleId or cfg.abandonStaff) and not U.hasFlag(rec.flags, F.TEST) then
            list[#list + 1] = rec
        end
    end
    for i = 1, #list do
        Policies.apply(list[i], cfg.abandonAction, 'abandon')
        if i % 20 == 0 then Wait(0) end
    end
    if #list > 0 then U.info('abandon : %d véhicule(s) traité(s)', #list) end
    return #list
end

function Policies.start()
    if cfg.abandonDays <= 0 then return end
    -- premier passage 60 s après le démarrage, puis toutes les abandonCheckInterval s
    local first = true
    U.every('abandon', function()
        if first then first = false return 60000 end
        return cfg.abandonCheckInterval * 1000
    end, Policies.checkAbandoned)
end

return Policies
