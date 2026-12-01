--[[
    Accès base de données (oxmysql).
    Toutes les requêtes sont paramétrées (placeholders « ? ») : aucune valeur
    n'est jamais concaténée dans le SQL.
]]
local config = require 'config'
local U = require 'shared.utils'

local DB = {}

local Q = {
    selectAll = [[SELECT id, vehicle_id, citizenid, plate, model, model_hash, vtype, x, y, z, heading,
        chunk_x, chunk_y, bucket, flags, props_hash, last_interaction FROM persist_vehicles]],

    insert = [[INSERT INTO persist_vehicles (vehicle_id, citizenid, plate, model, model_hash, vtype,
        x, y, z, heading, chunk_x, chunk_y, bucket, flags, props_hash, last_interaction)
        VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)]],

    updateMeta = [[UPDATE persist_vehicles SET citizenid = ?, x = ?, y = ?, z = ?, heading = ?,
        chunk_x = ?, chunk_y = ?, bucket = ?, flags = ?, props_hash = ?, last_interaction = ? WHERE id = ?]],

    upsertProps = [[INSERT INTO persist_vehicle_props (id, props) VALUES (?, ?)
        ON DUPLICATE KEY UPDATE props = VALUES(props)]],

    upsertDeform = [[INSERT INTO persist_vehicle_deformation (id, version, data) VALUES (?, ?, ?)
        ON DUPLICATE KEY UPDATE version = VALUES(version), data = VALUES(data)]],

    deleteDeform = 'DELETE FROM persist_vehicle_deformation WHERE id = ?',

    delete = 'DELETE FROM persist_vehicles WHERE id = ?',

    loadHeavy = [[SELECT p.props AS props, d.version AS dversion, d.data AS ddata
        FROM persist_vehicles v
        LEFT JOIN persist_vehicle_props p ON p.id = v.id
        LEFT JOIN persist_vehicle_deformation d ON d.id = v.id
        WHERE v.id = ?]],
}
DB.Q = Q

--- Crée les tables à partir de sql/install.sql (idempotent).
function DB.install()
    if not config.Database.autoInstall then return end
    local raw = LoadResourceFile(GetCurrentResourceName(), 'sql/install.sql')
    if not raw then
        U.warn('sql/install.sql introuvable : installation automatique ignorée')
        return
    end
    -- retire les commentaires « -- » puis découpe sur « ; »
    raw = raw:gsub('%-%-[^\n]*', '')
    for statement in raw:gmatch('[^;]+') do
        if statement:find('%S') then
            MySQL.query.await(statement)
        end
    end
end

function DB.loadAll()
    return MySQL.query.await(Q.selectAll) or {}
end

local function metaParams(rec)
    return {
        rec.citizenid, rec.x, rec.y, rec.z, rec.h,
        rec.cx, rec.cy, rec.bucket, rec.flags, rec.propsHash, rec.lastInteraction,
        rec.id,
    }
end
DB.metaParams = metaParams

--- Insère un nouvel enregistrement et renvoie son id (persistent_id).
function DB.insert(rec)
    return MySQL.insert.await(Q.insert, {
        rec.vehicleId, rec.citizenid, rec.plate, rec.model, rec.hash, rec.vtype,
        rec.x, rec.y, rec.z, rec.h, rec.cx, rec.cy, rec.bucket, rec.flags,
        rec.propsHash, rec.lastInteraction,
    })
end

--- Charge les données lourdes d'un véhicule : { props = string|nil, deform = string|nil, dversion = int|nil }
function DB.loadHeavy(id)
    local row = MySQL.single.await(Q.loadHeavy, { id })
    if not row then return { } end
    return { props = row.props, deform = row.ddata, dversion = row.dversion }
end

--- Exécute une liste de requêtes { query = ..., values = {...} } dans une transaction.
function DB.transaction(queries)
    if #queries == 0 then return true end
    return MySQL.transaction.await(queries)
end

--- Variante non bloquante (utilisée à l'arrêt de la ressource).
function DB.transactionAsync(queries)
    if #queries == 0 then return end
    MySQL.transaction(queries, function() end)
end

return DB
