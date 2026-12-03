-- Tests unitaires hors serveur (lua5.4 tools/test_pure.lua depuis la racine).
-- Couvre le code pur : utilitaires, JSON canonique, index de chunks, LRU.
package.path = './?.lua;' .. package.path
IsDuplicityVersion = function() return true end -- luacheck: ignore 121

local config = require 'config.server'
config.Cache.heavyMax = 3
-- Les tests de chunks ci-dessous supposent des chunks de 250 m : fixés ici pour ne pas
-- dépendre de la valeur par défaut de config/shared.lua (lue par shared.utils au chargement)
config.Chunks.size = 250.0

local U = require 'shared.utils'
local Store = require 'server.store'

local passed, failed = 0, 0
local function check(name, cond)
    if cond then passed = passed + 1 else failed = failed + 1 print('ÉCHEC : ' .. name) end
end

-- chunks
local cx, cy = U.chunkOf(-10, 260)
check('chunkOf négatif', cx == -1 and cy == 1)
local k = U.chunkKey(-5, 7)
local a, b = U.keyToChunk(k)
check('chunkKey aller-retour', a == -5 and b == 7)
check('ringFor', U.ringFor(200) == 1 and U.ringFor(300) == 2)

-- hash signé
check('toSigned32', U.toSigned32(0xFFFFFFFF) == -1 and U.toSigned32(123) == 123 and U.toSigned32(-5) == -5)
check('normalizePlate', U.normalizePlate('  ab12 cd ') == 'AB12 CD')

-- JSON canonique : indépendant de l'ordre d'insertion
local t1 = { b = 1, a = { 3, 2, 1 }, c = { [0] = 2, [3] = 1 }, d = 1.5, e = true, f = 'x"y' }
local t2 = { f = 'x"y', e = true, d = 1.5, c = { [3] = 1, [0] = 2 }, a = { 3, 2, 1 }, b = 1 }
local j1, j2 = U.canonicalJson(t1), U.canonicalJson(t2)
check('json déterministe', j1 == j2)
check('json contenu', j1 == '{"a":[3,2,1],"b":1,"c":{"0":2,"3":1},"d":1.5,"e":true,"f":"x\\"y"}')
check('json float entier', U.canonicalJson({ 1000.0 }) == '[1000]')
check('json nan', U.canonicalJson({ 0 / 0 }) == '[0]')

-- Empreinte rapide
local fa = U.fingerprint({ plate = 'A', color = { 1, 2, 3 }, h = 987.30001, mods = { modX = 1 } })
local fb = U.fingerprint({ mods = { modX = 1 }, h = 987.3, color = { 1, 2, 3 }, plate = 'A' })
check('empreinte : indépendante de l\'ordre et du bruit flottant', fa == fb and fa ~= nil)
check('empreinte : sensible aux valeurs', U.fingerprint({ color = { 1, 2, 3 } }) ~= U.fingerprint({ color = { 1, 3, 2 } }))
check('empreinte : sensible aux clés', U.fingerprint({ a = 1 }) ~= U.fingerprint({ b = 1 }))
check('empreinte : nombres extrêmes sans erreur', U.fingerprint({ x = 1e300, y = -1 / 0, z = 0 / 0 }) ~= nil)
local deep = {} local cur = deep for _ = 1, 10 do cur.n = {} cur = cur.n end
check('empreinte : profondeur bornée', U.fingerprint(deep) == nil)
local many = {} for i = 1, 400 do many['k' .. i] = i end
check('empreinte : taille bornée', U.fingerprint(many) == nil)

-- Store : index de chunks
local function rec(id, x, y)
    return { id = id, plate = 'P' .. id, x = x, y = y, z = 0, h = 0, hash = 1, model = 'm', vtype = 'automobile' }
end
Store.add(rec(1, 10, 10))
Store.add(rec(2, 20, 20))
local c = Store.getChunk(0, U.chunkKey(0, 0))
check('chunk count', c.count == 2)
local v0 = c.version
Store.setPosition(Store.get(1), 300, 10, 0, 0, 0)
check('chunk move out', c.count == 1 and c.version > v0)
check('chunk move in', Store.getChunk(0, U.chunkKey(1, 0)).count == 1)
Store.remove(2)
check('remove', Store.count == 1 and c.count == 0 and Store.byPlate.P2 == nil)

-- Compteurs par chunk : en données / en jeu (évaluation incrémentale)
local cr = { id = 50, plate = 'CNT', x = 1000, y = 1000, z = 0, h = 0, hash = 1, model = 'm', vtype = 'automobile' }
Store.add(cr)
local cc = Store.getChunk(0, cr.ckey)
check('compteurs : ajout en données', cc.dataCount == 1 and cc.nonData == 0 and cc.data[50])
Store.setState(cr, 'queued')
check('compteurs : passage en file', cc.dataCount == 0 and cc.nonData == 1 and not cc.data[50])
Store.setState(cr, 'live')
check('compteurs : en jeu (inchangé)', cc.dataCount == 0 and cc.nonData == 1)
Store.setPosition(cr, 1300, 1000, 0, 0, 0)
local cc2 = Store.getChunk(0, cr.ckey)
check('compteurs : déplacement de chunk', cc.nonData == 0 and cc2.nonData == 1 and cc2.dataCount == 0)
Store.setState(cr, 'data')
check('compteurs : retour en données', cc2.dataCount == 1 and cc2.nonData == 0)
Store.remove(50)
check('compteurs : suppression', cc2.dataCount == 0 and cc2.nonData == 0 and cc2.count == 0)

-- LRU : éviction et épinglage
for i = 10, 14 do Store.add(rec(i, 0, 0)) end
Store.get(10).dirty = 1 -- épinglé
for i = 10, 14 do Store.putHeavy(i, { props = tostring(i) }) end
check('lru taille', Store.heavyStats.size == 3)
check('lru épinglé conservé', Store.getHeavy(10) ~= nil)
check('lru récents conservés', Store.getHeavy(14) ~= nil and Store.getHeavy(13) ~= nil)
check('lru ancien évincé', Store.getHeavy(11) == nil)

print(('%d tests OK, %d échec(s)'):format(passed, failed))
os.exit(failed == 0 and 0 or 1)
