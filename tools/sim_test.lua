--[[
    Tests de scénario sur runtime simulé : lua5.4 tools/sim_test.lua (depuis la racine).

    Un seul monde simulé (400 véhicules, joueurs, base simulée), parcouru par des fichiers
    thématiques exécutés dans l'ordre (tools/sim_tests/NN_*.lua). Chaque fichier reçoit
    `ctx` : la fonction check et les objets partagés avec les fichiers suivants.
    Lancer un thème seul n'a pas de sens : chacun part de l'état laissé par les précédents.
    luacheck: ignore 111 112 113 121 122
]]
local R = require 'tools.sim.runtime'
local config = require 'config.server'
config.Debug = false
config.Logs.console = false
-- Géométrie des scénarios (distances de despawn, chunks voisins…) écrite pour ces valeurs :
-- fixées ici pour ne pas dépendre des valeurs par défaut de la config.
config.Streaming.spawnRadius = 150.0
config.Streaming.despawnRadius = 200.0
config.Chunks.size = 250.0
config.Streaming.maxPerPlayer = 80
config.Streaming.maxSpawned = 350
-- file des snapshots modifiés accélérée pour des tests rapides (cadence réelle testée au §24)
config.Save.fullIngestPerSecond = 20
config.Save.fullIngestBacklog = 20
config.Policies.waterZones = { { name = 'lac', center = { x = 7000.0, y = 7000.0, z = 25.0 }, radius = 50.0, maxZ = 30.0 } }
config.Exclusions = {
    buckets = { 77 },
    bucketRanges = { { 5000, 5999 } },
    zones = {
        { name = 'ciel', minZ = 1000.0 },
        { name = 'boite', min = { x = 4000.0, y = 4000.0, z = 0.0 }, max = { x = 4100.0, y = 4100.0, z = 100.0 } },
        { name = 'sphere_b9', center = { x = 6000.0, y = 6000.0, z = 30.0 }, radius = 20.0, bucket = 9 },
    },
}

-- Horloge du découpage du streamer (U.nowMs) sur le temps VIRTUEL : sinon le découpage suit le
-- temps CPU réel et l'ordre des événements varie d'une exécution à l'autre (tests instables).
-- Le découpage au temps réel est mesuré par tools/resmon_sim.lua.
local U = require 'shared.utils'
U.nowMs = function() return R.now + 0.0 end

local passed, failed = 0, 0
local ctx = {}
function ctx.check(name, cond, extra)
    if cond then passed = passed + 1
    else failed = failed + 1 print('ÉCHEC : ' .. name .. (extra and (' — ' .. tostring(extra)) or '')) end
end

local FILES = {
    '00_demarrage', '01_streaming', '02_antidoublon', '03_sauvegarde', '04_securite',
    '05_fonctions', '06_charge_invariants', '07_audit_v1', '08_audit_v2', '09_correctifs_2_2_2', '10_verrou_moteur',
}
for _, name in ipairs(FILES) do
    local before = passed + failed
    local chunk = assert(loadfile(('tools/sim_tests/%s.lua'):format(name)))
    chunk(ctx)
    if os.getenv('VERBOSE') then print(('%-22s %d tests'):format(name, passed + failed - before)) end
end

local Streamer = require 'server.streamer'
print(('Streamer : dernier tick %.3f ms, max %.3f ms, file max %d'):format(
    Streamer.stats.lastTickMs, Streamer.stats.maxTickMs, Streamer.stats.queuePeak))
print(('%d tests OK, %d échec(s)'):format(passed, failed))
os.exit(failed == 0 and 0 or 1)
