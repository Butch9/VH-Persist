--[[
    Tests de la validation de configuration (server/configcheck.lua) :
    lua5.4 tools/config_test.lua (depuis la racine)
      - la configuration livrée est valide ;
      - chaque erreur typique (type, borne, valeur permise, clé inconnue, incohérence)
        est détectée avec un message qui nomme le réglage ;
      - avec une configuration invalide, la ressource reste inerte (aucun event réseau,
        GetStatus().ready = false, erreurs listées).
    luacheck: ignore
]]
package.path = './?.lua;' .. package.path
local ConfigCheck = require 'server.configcheck'

local passed, failed = 0, 0
local function check(name, cond, extra)
    if cond then passed = passed + 1
    else failed = failed + 1 print('ÉCHEC : ' .. name .. (extra and (' — ' .. tostring(extra)) or '')) end
end

--- Copie profonde de la configuration livrée (fichiers relus, jamais modifiés).
local function freshConfig()
    package.loaded['config.shared'], package.loaded['config.server'] = nil, nil
    return require('config.server')
end

local base = ConfigCheck.run(freshConfig())
check('configuration livrée valide', #base == 0, table.concat(base, ' | '))

-- Chaque cas : modification, fragment attendu dans un message d'erreur
local cases = {
    { 'rayon négatif', function(c) c.Streaming.spawnRadius = -5 end, 'Streaming.spawnRadius' },
    { 'texte au lieu d\'un nombre', function(c) c.Save.flushInterval = '30' end, 'Save.flushInterval : nombre attendu' },
    { 'entier attendu', function(c) c.Streaming.maxSpawned = 12.5 end, 'Streaming.maxSpawned : entier attendu' },
    { 'NaN', function(c) c.Policies.waterLevel = 0 / 0 end, 'Policies.waterLevel' },
    { 'action inconnue', function(c) c.Policies.water = 'delet' end, 'Policies.water : « delet » invalide' },
    { 'faute de frappe dans une clé', function(c) c.Streaming.spawnRadus = 150 end, 'clé inconnue « spawnRadus »' },
    { 'section inconnue', function(c) c.Streming = {} end, 'section inconnue « Streming »' },
    { 'réglage manquant', function(c) c.Save.flushInterval = nil end, 'Save.flushInterval : réglage manquant' },
    { 'booléen attendu', function(c) c.Debug = 'false' end, 'Debug : true ou false attendu' },
    { 'hystérésis trop faible', function(c) c.Streaming.despawnRadius = 160.0 end, 'Streaming.despawnRadius' },
    { 'chunk plus petit que le despawn', function(c) c.Chunks.size = 150.0 end, 'Chunks.size' },
    { 'plafond par joueur > global', function(c) c.Streaming.maxPerPlayer = 400 end, 'maxPerPlayer' },
    { 'identifiant SQL invalide', function(c) c.Garage.columns.plate = 'plate; DROP' end, 'Garage.columns.plate' },
    { 'états garage identiques', function(c) c.Garage.states.garaged = 0 end, 'Garage.states' },
    { 'commandes en double', function(c) c.Commands.debug = 'padmin' end, 'même nom « padmin »' },
    { 'nom de commande invalide', function(c) c.Commands.admin = 'p admin' end, 'Commands.admin' },
    { 'rate limit invalide', function(c) c.Security.rateLimits.snapshot = { rate = 0, burst = 8 } end, 'rateLimits.snapshot.rate' },
    { 'rate limit inconnu', function(c) c.Security.rateLimits.snapshots = { rate = 1, burst = 8 } end, 'clé inconnue « snapshots »' },
    { 'zone sans condition', function(c) c.Exclusions.zones = { { name = 'vide' } } end, 'aucune condition' },
    { 'zone à moitié définie', function(c) c.Exclusions.zones = { { name = 'b', min = { x = 0, y = 0, z = 0 } } } end, 'min et max vont ensemble' },
    { 'zone clé inconnue', function(c) c.Policies.waterZones = { { name = 'l', minZ = 0, rayon = 5 } } end, 'clé inconnue « rayon »' },
    { 'plage de buckets inversée', function(c) c.Exclusions.bucketRanges = { { 10, 5 } } end, 'Exclusions.bucketRanges[1]' },
    { 'liste de modèles vide', function(c) c.LoadTest.models = {} end, 'LoadTest.models : au moins 1' },
    { 'valeur permise (snapshot de despawn)', function(c) c.Save.despawnSnapshot = 'parfois' end, 'Save.despawnSnapshot' },
    { 'grille de déformation hors bornes', function(c) c.Deformation.grid.x = 40 end, 'Deformation.grid.x' },
    { 'débit d\'arriéré < débit nominal', function(c) c.Save.fullIngestBacklog = 1 end, 'fullIngestBacklog' },
}
for _, case in ipairs(cases) do
    local c = freshConfig()
    case[2](c)
    local errors = ConfigCheck.run(c)
    local found = false
    for _, e in ipairs(errors) do if e:find(case[3], 1, true) then found = true end end
    check('détecté : ' .. case[1], found, #errors > 0 and table.concat(errors, ' | ') or 'aucune erreur')
end

-- Plusieurs erreurs : toutes listées d'un coup (pas une par redémarrage)
do
    local c = freshConfig()
    c.Streaming.spawnRadius, c.Policies.water, c.Save.flushIntervall = -1, 'x', 30
    check('erreurs multiples toutes listées', #ConfigCheck.run(c) >= 3)
end

-- Chaque réglage de la config livrée est couvert par le schéma (et inversement)
do
    local function walk(t, rule, path, out)
        for k, v in pairs(t) do
            local r = rule[k]
            if r == nil then out[#out + 1] = path .. k
            elseif r.kind == nil and type(v) == 'table' then walk(v, r, path .. k .. '.', out) end
        end
    end
    local missing = {}
    walk(freshConfig(), ConfigCheck.SCHEMA, '', missing)
    check('schéma complet (aucun réglage livré sans règle)', #missing == 0, table.concat(missing, ', '))
end

-- Configuration invalide : la ressource reste inerte
do
    local R = require 'tools.sim.runtime'
    local c = freshConfig()
    c.Debug, c.Logs.console = false, false
    c.Policies.water = 'nulle'
    local main = require 'server.main'
    check('config invalide : démarrage interrompu', type(main) == 'table' and main.configErrors and #main.configErrors >= 1)
    local status = R.myExports.GetStatus()
    check('config invalide : GetStatus().ready = false + erreur', status.ready == false and status.error:find('Policies.water', 1, true) ~= nil, status.error)
    check('config invalide : aucun event réseau enregistré', next(R.netEvents) == nil)
    check('config invalide : aucun accès base', MySQL == nil or R.readyFn == nil)
end

print(('%d tests de configuration OK, %d échec(s)'):format(passed, failed))
os.exit(failed == 0 and 0 or 1)
