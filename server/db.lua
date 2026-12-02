--[[
    Accès base de données (oxmysql).
    Toutes les requêtes sont paramétrées (placeholders « ? ») : aucune valeur
    n'est jamais concaténée dans le SQL.
]]
local config = require 'config.server'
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

-------------------------------------------------------------------------------
-- Migrations versionnées : sql/migrations/NNN_nom.sql, appliquées dans l'ordre et
-- une seule fois chacune (table persist_schema). Pour faire évoluer le schéma :
-- ajouter un fichier ET son nom à la fin de cette liste (FiveM ne liste pas les
-- dossiers), sans jamais modifier une migration déjà livrée.
-------------------------------------------------------------------------------
local MIGRATIONS = {
    '001_tables',
    '002_drop_unused_indexes',
}

local SCHEMA_TABLE = [[CREATE TABLE IF NOT EXISTS persist_schema (
    version    SMALLINT UNSIGNED NOT NULL PRIMARY KEY,
    name       VARCHAR(64)       NOT NULL,
    applied_at TIMESTAMP         NOT NULL DEFAULT CURRENT_TIMESTAMP
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4]]

--- Découpe un fichier SQL en requêtes (commentaires « -- » retirés, séparateur « ; »).
local function statements(raw)
    local out = {}
    raw = raw:gsub('%-%-[^\n]*', '')
    for statement in raw:gmatch('[^;]+') do
        if statement:find('%S') then out[#out + 1] = statement end
    end
    return out
end

--- Applique les migrations manquantes. Lève une erreur si l'une échoue
--- (le démarrage s'arrête alors plutôt que de tourner sur un schéma incomplet).
function DB.migrate()
    if not config.Database.autoInstall then return end
    MySQL.query.await(SCHEMA_TABLE)
    local applied = {}
    for _, row in ipairs(MySQL.query.await('SELECT version FROM persist_schema') or {}) do
        applied[row.version] = true
    end
    for version, name in ipairs(MIGRATIONS) do
        assert(tonumber(name:match('^(%d+)_')) == version, ('migration mal numérotée : %s'):format(name))
        if not applied[version] then
            local path = ('sql/migrations/%s.sql'):format(name)
            local raw = LoadResourceFile(GetCurrentResourceName(), path)
            if not raw then error(('fichier de migration introuvable : %s'):format(path)) end
            for _, statement in ipairs(statements(raw)) do
                MySQL.query.await(statement)
            end
            MySQL.insert.await('INSERT INTO persist_schema (version, name) VALUES (?, ?)', { version, name })
            U.info('migration SQL %s appliquée', name)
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
