--[[
    Tests d'intégration SQL contre une VRAIE base MariaDB.
    Exécute les requêtes réelles du script (server/db.lua, adaptateur garage,
    lots du Saver, sql/*.sql) via le client `mariadb`.

    Usage (depuis la racine) : lua5.4 tools/db_test.lua
    Base utilisée : QBXP_TEST_DB (défaut qbxp_test), recréée à chaque exécution.
    ⚠ Ne JAMAIS pointer vers la base du serveur.
]]
local R = require 'tools.sim.runtime'
local config = require 'config.server'
config.Debug = false
config.Logs.console = false

local DBNAME = os.getenv('QBXP_TEST_DB') or 'qbxp_test'
assert(DBNAME:match('^[%w_]+$') and DBNAME:find('test'), 'le nom de base de test doit contenir "test"')

local tmp = os.tmpname()
local lastError

local function exec(sql)
    local f = assert(io.open(tmp, 'w'))
    f:write(sql)
    f:close()
    local p = io.popen(('mariadb --batch --raw -D %s < %s 2>&1; echo "__EXIT=$?"'):format(DBNAME, tmp))
    local out = p:read('a')
    p:close()
    local code = tonumber(out:match('__EXIT=(%d+)%s*$'))
    out = out:gsub('__EXIT=%d+%s*$', '')
    return code == 0, out
end

-- colonnes renvoyées comme chaînes par oxmysql (les autres numériques sont converties)
local stringCols = { plate = true, citizenid = true, model = true, vtype = true, props = true, ddata = true,
    data = true, garage = true, vehicle = true, Key_name = true, Column_name = true, Table = true, name = true }

local function parse(out)
    local rows, header = {}, nil
    for line in out:gmatch('[^\n]+') do
        local cells = {}
        for cell in (line .. '\t'):gmatch('([^\t]*)\t') do cells[#cells + 1] = cell end
        if not header then
            header = cells
        else
            local row = {}
            for i, name in ipairs(header) do
                local v = cells[i]
                if v == 'NULL' then v = nil
                elseif not stringCols[name] and tonumber(v) then v = tonumber(v) end
                row[name] = v
            end
            rows[#rows + 1] = row
        end
    end
    return rows
end

local function quote(v)
    local t = type(v)
    if v == nil then return 'NULL' end
    if t == 'boolean' then return v and '1' or '0' end
    if t == 'number' then
        if math.type(v) == 'integer' then return tostring(v) end
        return ('%.17g'):format(v)
    end
    v = tostring(v):gsub('\\', '\\\\'):gsub("'", "\\'"):gsub('\n', '\\n'):gsub('\r', '\\r'):gsub('%z', '\\0')
    return "'" .. v .. "'"
end

local function bind(query, params)
    params = params or {}
    local i = 0
    local n = select('#', table.unpack(params))
    local maxIndex = 0
    for k in pairs(params) do if math.type(k) == 'integer' and k > maxIndex then maxIndex = k end end
    local sql = query:gsub('%?', function()
        i = i + 1
        return quote(params[i])
    end)
    assert(i >= math.max(n, maxIndex), ('trop de paramètres (%d placeholders) pour : %s'):format(i, query))
    return sql
end

local function runRows(sql)
    local ok, out = exec(sql)
    if not ok then lastError = out return nil end
    return parse(out)
end

MySQL = {
    ready = function(fn) fn() end,
    query = { await = function(q, p) return runRows(bind(q, p)) end },
    single = { await = function(q, p) local r = runRows(bind(q, p)) return r and r[1] end },
    insert = { await = function(q, p)
        local r = runRows(bind(q, p) .. ';\nSELECT LAST_INSERT_ID() AS id;')
        return r and r[1] and r[1].id or nil
    end },
    update = { await = function(q, p)
        local r = runRows(bind(q, p) .. ';\nSELECT ROW_COUNT() AS n;')
        return r and r[1] and r[1].n or nil
    end },
    transaction = setmetatable({ await = function(qs)
        local parts = { 'START TRANSACTION;' }
        for _, q in ipairs(qs) do parts[#parts + 1] = bind(q.query, q.values) .. ';' end
        parts[#parts + 1] = 'COMMIT;'
        local ok, out = exec(table.concat(parts, '\n'))
        if not ok then lastError = out end
        return ok
    end }, { __call = function(self, qs) return self.await(qs) end }),
}

-------------------------------------------------------------------------------
local passed, failed = 0, 0
local function check(name, cond, extra)
    if cond then passed = passed + 1
    else failed = failed + 1 print('ÉCHEC : ' .. name .. (extra and (' — ' .. tostring(extra)) or '')) end
end

-- Base de test vierge
local ok0 = os.execute(('mariadb -e "DROP DATABASE IF EXISTS %s; CREATE DATABASE %s CHARACTER SET utf8mb4;"'):format(DBNAME, DBNAME))
assert(ok0, 'impossible de créer la base de test')

-- Schéma qbx_vehicles (player_vehicles), tel que publié par Qbox
assert(exec([[
CREATE TABLE IF NOT EXISTS `player_vehicles` (
  `id` int(11) NOT NULL AUTO_INCREMENT,
  `license` varchar(50) DEFAULT NULL,
  `citizenid` varchar(50) DEFAULT NULL,
  `vehicle` varchar(50) DEFAULT NULL,
  `hash` varchar(50) DEFAULT NULL,
  `mods` longtext CHARACTER SET utf8mb4 COLLATE utf8mb4_bin DEFAULT NULL,
  `plate` varchar(8) NOT NULL,
  `fakeplate` varchar(8) DEFAULT NULL,
  `garage` varchar(50) DEFAULT NULL,
  `fuel` int(11) DEFAULT 100,
  `engine` float DEFAULT 1000,
  `body` float DEFAULT 1000,
  `state` int(11) DEFAULT 1,
  `depotprice` int(11) NOT NULL DEFAULT 0,
  `drivingdistance` int(50) DEFAULT NULL,
  `status` text DEFAULT NULL,
  PRIMARY KEY (`id`),
  UNIQUE KEY `plate` (`plate`),
  KEY `citizenid` (`citizenid`)
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4;
INSERT INTO player_vehicles (citizenid, vehicle, plate, garage, state) VALUES
  ('CIT001', 'sultan', 'ABC123', 'pillboxgarage', 0),
  ('CIT002', 'adder',  'XYZ789', 'pillboxgarage', 1),
  ('CIT003', 'futo',   'IMP001', 'pillboxgarage', 2);
]]), lastError)

local U = require 'shared.utils'
local DB = require 'server.db'
local Store = require 'server.store'
local Saver = require 'server.saver'
local Bridge = require 'bridge.server'
local garage = Bridge.garage

-- 1. Migrations : appliquées une fois, relance sans effet
DB.migrate()
DB.migrate()
local tables = runRows("SHOW TABLES LIKE 'persist_%'") or {}
check('migrations : 3 tables + persist_schema', #tables == 4, #tables)
local versions = runRows('SELECT version, name FROM persist_schema ORDER BY version') or {}
check('migrations : versions 1 et 2 enregistrées une seule fois', #versions == 2 and versions[1].version == 1
    and versions[2].version == 2, #versions)
local idx = runRows('SHOW INDEX FROM persist_vehicles') or {}
local keys = {}
for _, r in ipairs(idx) do keys[r.Key_name] = (keys[r.Key_name] or '') .. r.Column_name .. ',' end
check('index : plate unique', keys.uq_plate == 'plate,')
check('index : vehicle_id unique', keys.uq_vehicle_id == 'vehicle_id,')
check('migration 002 : index inutilisés retirés', keys.idx_chunk == nil and keys.idx_citizenid == nil)

-- 2. Insertion d'un véhicule joueur et d'un véhicule staff
local function newRec(t)
    local rec = {
        vehicleId = t.vehicleId, citizenid = t.citizenid, plate = t.plate, model = t.model or 'sultan',
        hash = U.toSigned32(GetHashKey(t.model or 'sultan')), vtype = 'automobile',
        x = t.x or -1234.567, y = t.y or 2345.678, z = t.z or 30.25, h = t.h or 359.5,
        bucket = t.bucket or 0, flags = t.flags or 0, propsHash = 0, lastInteraction = os.time(),
    }
    rec.cx, rec.cy = U.chunkOf(rec.x, rec.y)
    return rec
end

local recA = newRec({ vehicleId = 1, citizenid = 'CIT001', plate = 'ABC123' })
recA.id = DB.insert(recA)
check('insert : id renvoyé', math.type(recA.id) == 'integer', lastError)
local recS = newRec({ plate = 'ST000001', flags = 16, x = 10.0, y = 20.0, bucket = 7 })
recS.hash = -1953998795 -- hash négatif (32 bits signé)
recS.id = DB.insert(recS)
check('insert staff : id renvoyé', recS.id == recA.id + 1, lastError)
local dup = newRec({ plate = 'ABC123' })
check('insert : plaque en double refusée (unique)', DB.insert(dup) == nil)

-- 3. Chargement au démarrage : colonnes attendues par server/main.lua
local rows = DB.loadAll()
check('loadAll : 2 lignes', #rows == 2, #rows)
local rowA
for _, r in ipairs(rows) do if r.id == recA.id then rowA = r end end
check('loadAll : colonnes', rowA and rowA.vehicle_id == 1 and rowA.citizenid == 'CIT001' and rowA.plate == 'ABC123'
    and rowA.model == 'sultan' and rowA.vtype == 'automobile' and rowA.chunk_x == recA.cx and rowA.chunk_y == recA.cy
    and rowA.bucket == 0 and rowA.flags == 0 and rowA.props_hash == 0 and rowA.last_interaction == recA.lastInteraction)
check('loadAll : hash signé conservé', rowA and U.toSigned32(rowA.model_hash) == recA.hash)
check('loadAll : précision des coordonnées (FLOAT) < 1 cm', rowA and math.abs(rowA.x - recA.x) < 0.01
    and math.abs(rowA.y - recA.y) < 0.01 and math.abs(rowA.heading - recA.h) < 0.01, rowA and rowA.x)
for _, r in ipairs(rows) do
    if r.id == recS.id then
        check('loadAll : hash négatif', r.model_hash == -1953998795, r.model_hash)
        check('loadAll : véhicule staff sans propriétaire', r.vehicle_id == nil and r.citizenid == nil and r.bucket == 7)
    end
end

-- 4. Lots du Saver (meta + props + déformation) dans une transaction
Store.add(recA)
Store.add(recS)
local props = { p = { plate = 'ABC123', model = recA.hash, color1 = { 255, 0, 12 }, extras = { ['1'] = true },
    weird = 'guillemets " apostrophe \' antislash \\ unicode é€' }, x = { mileage = 1234.5 } }
local json = U.canonicalJson(props)
Store.putHeavy(recA.id, { props = json, deform = '5,7,3|3:0.05:0:0;12:0.1:-0.2:0', dversion = 1 })
recA.propsHash = GetHashKey(json)
recA.x, recA.flags = 100.5, 1 | 128
Saver.markDirty(recA, Store.D.META | Store.D.PROPS | Store.D.DEFORM)
check('flush : transaction OK', Saver.flush() == true, lastError)
check('flush : plus rien de sale', Saver.dirtyCount == 0 and recA.dirty == 0)
local heavy = DB.loadHeavy(recA.id)
check('props : relues à l\'identique (caractères spéciaux)', heavy.props == json, heavy.props)
check('déformation : relue', heavy.deform == '5,7,3|3:0.05:0:0;12:0.1:-0.2:0' and heavy.dversion == 1)
local meta = MySQL.single.await('SELECT x, flags, props_hash FROM persist_vehicles WHERE id = ?', { recA.id })
check('meta : mise à jour', meta and math.abs(meta.x - 100.5) < 0.01 and meta.flags == 129 and meta.props_hash == recA.propsHash)

-- upsert (2e écriture) puis suppression de la déformation
local json2 = U.canonicalJson({ p = { plate = 'ABC123', color1 = 3 }, x = {} })
Store.putHeavy(recA.id, { props = json2, deform = nil, dversion = 1 })
Saver.markDirty(recA, Store.D.PROPS | Store.D.DEFORM)
check('flush 2 : OK', Saver.flush() == true, lastError)
heavy = DB.loadHeavy(recA.id)
check('props : upsert', heavy.props == json2)
check('déformation : supprimée à la réparation', heavy.deform == nil)
local cnt = MySQL.single.await('SELECT COUNT(*) AS n FROM persist_vehicle_props WHERE id = ?', { recA.id })
check('props : une seule ligne après upsert', cnt and cnt.n == 1)
check('loadHeavy : véhicule sans props', DB.loadHeavy(recS.id).props == nil)
check('loadHeavy : id inexistant', next(DB.loadHeavy(999999)) == nil)

-- 5. Atomicité : une requête invalide annule tout le lot
local before = MySQL.single.await('SELECT x FROM persist_vehicles WHERE id = ?', { recS.id }).x
local okTx = DB.transaction({
    { query = 'UPDATE persist_vehicles SET x = ? WHERE id = ?', values = { 999.0, recS.id } },
    { query = DB.Q.insert, values = { nil, nil, 'ABC123', 'm', 1, 'automobile', 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 } }, -- plaque en double
})
local after = MySQL.single.await('SELECT x FROM persist_vehicles WHERE id = ?', { recS.id }).x
check('transaction : échec signalé', okTx == false)
check('transaction : rollback complet', math.abs(after - before) < 0.001, after)

-- échec de flush : bits restaurés
recS.flags = 2
Saver.markDirty(recS, Store.D.META)
local realTx = MySQL.transaction.await
MySQL.transaction.await = function() return false end
check('flush en échec : renvoie false', Saver.flush() == false)
check('flush en échec : record toujours sale', recS.dirty ~= 0 and Saver.dirtyCount == 1)
MySQL.transaction.await = realTx
check('flush suivant : OK', Saver.flush() == true and recS.dirty == 0)

-- 5b. Un record fautif (z NaN / infini / hors plage FLOAT) ne bloque plus son lot
--      (avant la v2.0.0 : tout le lot échouait et était rejoué à l'identique)
local recC = newRec({ plate = 'GOOD0001', x = 50.0 })
recC.id = DB.insert(recC)
Store.add(recC)
-- Couche 1 : une position non finie / hors plage n'atteint jamais SQL (métadonnées écartées)
for _, bad in ipairs({ 0 / 0, math.huge, 1e39 }) do
    recS.z = bad
    recC.x = recC.x + 1.0
    Saver.markDirty(recS, Store.D.META)
    Saver.markDirty(recC, Store.D.META)
    local okF = Saver.flush()
    local savedX = MySQL.single.await('SELECT x FROM persist_vehicles WHERE id = ?', { recC.id }).x
    local savedZ = MySQL.single.await('SELECT z FROM persist_vehicles WHERE id = ?', { recS.id }).z
    check('position z=' .. tostring(bad) .. ' : flush sans erreur SQL', okF == true, lastError)
    check('position z=' .. tostring(bad) .. ' : le voisin est sauvé', math.abs(savedX - recC.x) < 0.01, savedX)
    check('position z=' .. tostring(bad) .. ' : valeur invalide jamais écrite', savedZ == savedZ and math.abs(savedZ) < 1e30, savedZ)
end
local invalidLogged = false
for _, l in ipairs(R.logs) do if l:find('^save:invalid') then invalidLogged = true end end
check('position invalide : alerte journalisée', invalidLogged)
recS.z = 30.0

-- Couche 2 : une vraie erreur SQL (version de déformation hors TINYINT) ne bloque pas le lot
Store.putHeavy(recS.id, { props = '{}', deform = '5,7,3|1:0.1:0:0', dversion = 300 })
for i = 1, 3 do
    recC.x = recC.x + 1.0
    Saver.markDirty(recS, Store.D.DEFORM)
    Saver.markDirty(recC, Store.D.META)
    local okF = Saver.flush()
    local savedX = MySQL.single.await('SELECT x FROM persist_vehicles WHERE id = ?', { recC.id }).x
    check('erreur SQL ' .. i .. ' : échec signalé', okF == false)
    check('erreur SQL ' .. i .. ' : le voisin du lot est quand même sauvé', math.abs(savedX - recC.x) < 0.01, savedX)
    check('erreur SQL ' .. i .. ' : le fautif reste à sauver', recS.dirty ~= 0)
end
check('3 échecs : record fautif mis de côté', recS.quarantinedUntil ~= nil and Saver.stats.quarantined >= 1)
local alerted = false
for _, l in ipairs(R.logs) do if l:find('^save:failed') then alerted = true end end
check('3 échecs : alerte journalisée', alerted)
recC.x = recC.x + 1.0
Saver.markDirty(recC, Store.D.META)
check('record mis de côté : ne bloque plus le flush', Saver.flush() == true and recS.dirty ~= 0)
Store.getHeavy(recS.id).dversion = 1 -- valeur réparée, quarantaine expirée
recS.quarantinedUntil = 0
Saver.markDirty(recS, Store.D.META)
check('record réparé : sauvé au flush suivant', Saver.flush() == true and recS.dirty == 0 and recS.saveFailures == nil)

-- 5c. Suppression SQL en échec : rejouée au flush suivant (sinon réapparition au redémarrage)
local realTx2 = MySQL.transaction.await
MySQL.transaction.await = function() return false end
Saver.deferDelete(recC.id)
check('suppression en échec : mise en attente', Saver.pendingDeletes[recC.id] == true and Saver.flush() == false)
MySQL.transaction.await = realTx2
check('suppression en attente : rejouée', Saver.flush() == true and Saver.pendingDeletes[recC.id] == nil)
local goneC = MySQL.single.await('SELECT COUNT(*) AS n FROM persist_vehicles WHERE id = ?', { recC.id })
check('suppression en attente : ligne supprimée', goneC.n == 0)
Store.remove(recC.id)

-- 6. Adaptateur garage (qbx_garages / player_vehicles)
local owned = garage.lookupByPlate('ABC123')
check('garage : lookupByPlate', owned and owned.vehicleId == 1 and owned.citizenid == 'CIT001'
    and owned.state == 'out' and owned.model == 'sultan')
check('garage : lookupByPlate inconnue', garage.lookupByPlate('NOPE0000') == false)
check('garage : états 0/1/2 → out/garaged/impounded',
    garage.getState(1) == 'out' and garage.getState(2) == 'garaged' and garage.getState(3) == 'impounded')
check('garage : véhicule supprimé → nil', garage.getState(999) == nil)
local states = garage.getStatesForPersisted()
check('garage : états des véhicules persistés (jointure)', states[1] and states[1].state == 'out'
    and states[1].citizenid == 'CIT001' and states[2] == nil)
check('garage : plateExists', garage.plateExists('XYZ789') == true and garage.plateExists('ZZZ') == false)
garage.setState(1, 'impounded', { garage = 'impoundlot', depotPrice = 500 })
local pv = MySQL.single.await('SELECT state, garage, depotprice FROM player_vehicles WHERE id = 1')
check('garage : fourrière (state, garage, frais)', pv.state == 2 and pv.garage == 'impoundlot' and pv.depotprice == 500)
garage.setState(1, 'garaged')
pv = MySQL.single.await('SELECT state, garage FROM player_vehicles WHERE id = 1')
check('garage : assurance (rangé, garage conservé)', pv.state == 1 and pv.garage == 'impoundlot')
check('garage : état inconnu refusé', garage.setState(1, 'volé') == false)
garage.setState(1, 'out')

-- 7. Suppression : cascade sur les tables lourdes
Store.putHeavy(recA.id, { props = json2, deform = '5,7,3|1:0.1:0:0', dversion = 1 })
Saver.markDirty(recA, Store.D.PROPS | Store.D.DEFORM)
Saver.flush()
DB.transaction({ { query = DB.Q.delete, values = { recA.id } } })
local leftP = MySQL.single.await('SELECT COUNT(*) AS n FROM persist_vehicle_props WHERE id = ?', { recA.id })
local leftD = MySQL.single.await('SELECT COUNT(*) AS n FROM persist_vehicle_deformation WHERE id = ?', { recA.id })
check('suppression : cascade props + déformation', leftP.n == 0 and leftD.n == 0)

-- 8. Clé étrangère optionnelle vers player_vehicles
local fk = io.open('sql/optional_fk.sql'):read('a')
local okFk = exec(fk)
check('optional_fk.sql : appliqué', okFk, lastError)
local recB = newRec({ vehicleId = 2, citizenid = 'CIT002', plate = 'XYZ789', x = 5.0 })
recB.id = DB.insert(recB)
exec('DELETE FROM player_vehicles WHERE id = 2;')
local gone = MySQL.single.await('SELECT COUNT(*) AS n FROM persist_vehicles WHERE id = ?', { recB.id })
check('optional_fk : cascade depuis player_vehicles', gone.n == 0)
check('optional_fk : vehicle_id inexistant refusé', DB.insert(newRec({ vehicleId = 4242, plate = 'FKFAIL' })) == nil)

-- 9. Injection : les valeurs ne sont jamais interprétées comme du SQL
local evil = newRec({ plate = "X');DROP", citizenid = "a' OR '1'='1" })
evil.id = DB.insert(evil)
local still = runRows("SHOW TABLES LIKE 'persist_vehicles'") or {}
check('injection : valeurs traitées comme des données', evil.id ~= nil and #still == 1)
check('injection : lookupByPlate avec quote', garage.lookupByPlate("' OR 1=1 -- ") == false)

os.remove(tmp)
os.execute(('mariadb -e "DROP DATABASE IF EXISTS %s;"'):format(DBNAME))
print(('%d tests SQL OK, %d échec(s)'):format(passed, failed))
os.exit(failed == 0 and 0 or 1)
