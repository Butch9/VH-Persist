--[[
    Diagnostics : vérification des invariants en mémoire.

    Diagnostics.run() parcourt tous les records et index et renvoie la liste des
    anomalies (vide = état sain). Utilisé :
      - en jeu par le staff : /pcheck (config.Commands.check) et l'export SelfCheck() ;
      - par les tests (tools/sim_test.lua) après chaque groupe de scénarios et après le
        fuzz réseau : toute incohérence fait échouer la vérification.
    Coût : un parcours complet (≈ 1 ms pour 5 000 véhicules). Jamais lancé automatiquement.
]]
local U = require 'shared.utils'
local Store = require 'server.store'
local Saver = require 'server.saver'

local Diagnostics = {}

local validStates = {
    data = true, queued = true, spawning = true, applying = true,
    live = true, despawning = true, hold = true,
}

--- Renvoie { 'anomalie', ... } (au plus `limit`, 50 par défaut) et le nombre total.
function Diagnostics.run(limit)
    limit = limit or 50
    local problems, total = {}, 0
    local function bad(fmt, ...)
        total = total + 1
        if #problems < limit then problems[#problems + 1] = fmt:format(...) end
    end

    -- 1. Records : champs, état, index directs
    local count, live, owned = 0, 0, 0
    for id, rec in pairs(Store.records) do
        count = count + 1
        if rec.id ~= id then bad('record %s : id interne %s', id, tostring(rec.id)) end
        if rec.removed then bad('record %s : marqué supprimé mais encore présent', id) end
        if not validStates[rec.spawnState] then bad('record %s : état inconnu %s', id, tostring(rec.spawnState)) end
        if not (U.finite(rec.x) and U.finite(rec.y) and U.finite(rec.z) and U.finite(rec.h)) then
            bad('record %s : position non finie', id)
        elseif rec.z < U.MIN_Z or rec.z > U.MAX_Z then
            bad('record %s : altitude hors plage (%.1f)', id, rec.z)
        end
        if math.type(rec.hash) ~= 'integer' or rec.hash < -2147483648 or rec.hash > 2147483647 then
            bad('record %s : hash de modèle hors INT signé', id)
        end
        if math.type(rec.propsHash) ~= 'integer' or rec.propsHash < -2147483648 or rec.propsHash > 2147483647 then
            bad('record %s : props_hash hors INT signé', id)
        end
        local cx, cy = U.chunkOf(rec.x, rec.y)
        if U.finite(rec.x) and (cx ~= rec.cx or cy ~= rec.cy) then bad('record %s : chunk périmé', id) end
        if Store.byPlate[rec.plate] ~= id then bad('record %s : index plaque %s incohérent', id, tostring(rec.plate)) end
        if rec.vehicleId and Store.byVehicleId[rec.vehicleId] ~= id then bad('record %s : index vehicleId incohérent', id) end
        if rec.citizenid then
            owned = owned + 1
            local set = Store.byCitizen[rec.citizenid]
            if not (set and set[id]) then bad('record %s : absent de l\'index propriétaire', id) end
        end
        if rec.dirty ~= 0 and not Saver.dirtySet[id] then bad('record %s : sale mais absent du set de sauvegarde', id) end

        -- entité en jeu
        local entity = Store.live[id]
        if entity then
            live = live + 1
            if rec.entity ~= entity then bad('record %s : entité en jeu ≠ rec.entity', id) end
            if Store.byEntity[entity] ~= id then bad('record %s : index entité incohérent', id) end
            if rec.spawnState == 'data' then bad('record %s : en jeu mais état « data »', id) end
            if DoesEntityExist(entity) then
                if Entity(entity).state.persistentId ~= id then bad('record %s : statebag persistentId ≠ id', id) end
            elseif rec.spawnState == 'live' then
                bad('record %s : entité en jeu disparue', id)
            end
        elseif rec.entity and rec.spawnState == 'live' then
            bad('record %s : « live » sans entrée dans Store.live', id)
        end
    end
    if count ~= Store.count then bad('Store.count = %d, records = %d', Store.count, count) end
    if live ~= Store.liveCount then bad('Store.liveCount = %d, en jeu = %d', Store.liveCount, live) end

    -- 2. Index inverses : aucune entrée orpheline
    for plate, id in pairs(Store.byPlate) do
        local rec = Store.records[id]
        if not rec or rec.plate ~= plate then bad('index plaque orphelin : %s → %s', plate, id) end
    end
    for vid, id in pairs(Store.byVehicleId) do
        local rec = Store.records[id]
        if not rec or rec.vehicleId ~= vid then bad('index vehicleId orphelin : %s → %s', vid, id) end
    end
    for entity, id in pairs(Store.byEntity) do
        if Store.live[id] ~= entity then bad('index entité orphelin : %s → %s', entity, id) end
    end
    local indexedOwned = 0
    for cid, set in pairs(Store.byCitizen) do
        for id in pairs(set) do
            indexedOwned = indexedOwned + 1
            local rec = Store.records[id]
            if not rec or rec.citizenid ~= cid then bad('index propriétaire orphelin : %s → %s', cid, id) end
        end
    end
    if indexedOwned ~= owned then bad('index propriétaire : %d entrées pour %d véhicules', indexedOwned, owned) end

    -- 3. Index spatial : compteurs et cellules par chunk
    for bucket, chunks in pairs(Store.chunks) do
        for key, c in pairs(chunks) do
            local n, d, nd = 0, 0, 0
            for id in pairs(c.ids) do
                n = n + 1
                local rec = Store.records[id]
                if not rec then
                    bad('chunk %s/%s : id %s inconnu', bucket, key, id)
                else
                    if rec.bucket ~= bucket or rec.ckey ~= key then bad('chunk %s/%s : record %s mal rangé', bucket, key, id) end
                    if rec.spawnState == 'data' then
                        d = d + 1
                        if not c.data[id] then bad('chunk %s/%s : record %s « data » absent de data', bucket, key, id) end
                    else
                        nd = nd + 1
                    end
                end
            end
            local inCells = 0
            for k, set in pairs(c.cells) do
                for id in pairs(set) do
                    inCells = inCells + 1
                    local rec = Store.records[id]
                    if not c.data[id] or not rec or rec.cell ~= k then bad('chunk %s/%s : cellule incohérente (%s)', bucket, key, id) end
                end
            end
            if n ~= c.count or d ~= c.dataCount or nd ~= c.nonData or inCells ~= c.dataCount then
                bad('chunk %s/%s : compteurs %d/%d/%d attendus %d/%d/%d', bucket, key,
                    c.count, c.dataCount, c.nonData, n, d, nd)
            end
        end
    end

    -- 4. Sauvegarde : set des sales cohérent
    local dirty = 0
    for id in pairs(Saver.dirtySet) do
        dirty = dirty + 1
        if not Store.records[id] then bad('set de sauvegarde : id %s inconnu', id) end
    end
    if dirty ~= Saver.dirtyCount then bad('Saver.dirtyCount = %d, set = %d', Saver.dirtyCount, dirty) end

    return problems, total
end

return Diagnostics
