--[[
    Simulation « resmon » : lua5.4 tools/resmon_sim.lua            (tous les scénarios)
                            lua5.4 tools/resmon_sim.lua <scénario> (un seul, sortie brute)
    Variables : NATIVE_US (coût d'un natif en µs, défaut 0.5), RESMON_OUT (fichier rapport markdown)

    Chaque scénario tourne dans un processus séparé (état vierge). Les valeurs sont en
    ms par image à 60 images/s, l'unité affichée par resmon (F8).
    luacheck: ignore
]]
package.path = './?.lua;' .. package.path

local TARGET_IDLE, TARGET_PEAK = 0.005, 0.02 -- « 0.00 » affiché = < 0,005 ms ; pics ≤ 0,02 ms

-------------------------------------------------------------------------------
-- Scénarios
-------------------------------------------------------------------------------
local S = {}
local order = {}
local function scenario(id, side, kind, label, fn)
    S[id] = { side = side, kind = kind, label = label, fn = fn }
    order[#order + 1] = id
end

-- Mise en place serveur commune ----------------------------------------------
local function serverSetup(opts)
    local R = require 'tools.sim.runtime'
    local config = require 'config.server'
    config.Debug, config.Logs.console = false, false
    for k, v in pairs(opts.config or {}) do
        for k2, v2 in pairs(v) do config[k][k2] = v2 end
    end
    local garageState = {}
    R.sqlSingle = function(q, params)
        if q:find('AS state, ') and not q:find('AS id') then
            return { state = garageState[params[1]] or 0, citizenid = 'CIT' .. tostring(params[1]) }
        end
        return nil
    end
    R.clientHandlers = {
        ['qbx_persistence:client:apply'] = function(target, netId, token)
            R.clientSends(target, 'qbx_persistence:server:applied', netId, token, nil)
        end,
        ['qbx_persistence:client:requestSnapshot'] = function(target, netId, reqId)
            local h = NetworkGetEntityFromNetworkId(netId)
            local e = R.entities[h]
            if not e then return end
            R.clientSends(target, 'qbx_persistence:server:snapshot', netId, 'request', R.fakeSnapshot(e), reqId)
        end,
    }
    -- snapshot réaliste (~110 clés comme lib.getVehicleProperties)
    function R.fakeSnapshot(e)
        local p = { plate = e.plate, model = e.model, bodyHealth = 987.3, engineHealth = 1000.0, tankHealth = 1000.0,
            fuelLevel = 63.2, oilLevel = 5.1, dirtLevel = 3.4, color1 = { 12, 40, 200 }, color2 = 3, pearlescentColor = 5,
            interiorColor = 0, dashboardColor = 0, wheelColor = 156, wheelWidth = 1.0, wheelSize = 1.0, wheels = 0,
            windowTint = 1, xenonColor = 255, neonEnabled = { true, true, false, false }, neonColor = { 255, 0, 255 },
            extras = { ['1'] = 0, ['2'] = 1 }, tyreSmokeColor = { 255, 255, 255 }, livery = -1, windows = { 1 },
            doors = {}, tyres = {}, plateIndex = 0, paintType1 = 1, paintType2 = 0 }
        local mods = { 'Spoilers', 'FrontBumper', 'RearBumper', 'SideSkirt', 'Exhaust', 'Frame', 'Grille', 'Hood',
            'Fender', 'RightFender', 'Roof', 'Engine', 'Brakes', 'Transmission', 'Horns', 'Suspension', 'Armor',
            'Nitrous', 'Subwoofer', 'Hydraulics', 'FrontWheels', 'BackWheels', 'PlateHolder', 'VanityPlate', 'TrimA',
            'Ornaments', 'Dashboard', 'Dial', 'DoorSpeaker', 'Seats', 'SteeringWheel', 'ShifterLeavers', 'APlate',
            'Speakers', 'Trunk', 'Hydrolic', 'EngineBlock', 'AirFilter', 'Struts', 'ArchCover', 'Aerials', 'TrimB',
            'Tank', 'Windows', 'DoorR', 'Livery', 'RoofLivery', 'Lightbar' }
        for i, m in ipairs(mods) do p['mod' .. m] = (i % 5) - 1 end
        p.modTurbo, p.modXenon, p.modSmokeEnabled = true, false, false
        return { props = p, extra = { engineOn = false }, deform = '5,7,3|4:0.12:0:-0.05;12:0.3:0.1:0' }
    end
    local rows = R.db.rows
    local rng = 1
    local function rand() rng = (rng * 1103515245 + 12345) % 2147483648 return rng / 2147483648 end
    R.rand = rand
    -- parkings répartis sur la carte
    R.parkings = {}
    local id = 0
    for p = 1, opts.parkings or 0 do
        local px, py = -3000 + rand() * 7000, -3000 + rand() * 10000
        R.parkings[p] = { x = px, y = py }
        for v = 1, opts.perParking or 0 do
            id = id + 1
            rows[#rows + 1] = {
                id = id, vehicle_id = id % 2 == 0 and id or nil, citizenid = id % 2 == 0 and ('CIT' .. id) or nil,
                plate = ('P%07d'):format(id), model = 'sultan', model_hash = GetHashKey('sultan'), vtype = 'automobile',
                x = px + (v % 20) * 6.0, y = py + (v // 20) * 8.0, z = 30.0, heading = 0.0,
                chunk_x = math.floor((px + (v % 20) * 6.0) / config.Chunks.size), chunk_y = math.floor((py + (v // 20) * 8.0) / config.Chunks.size),
                bucket = 0, flags = id % 2 == 0 and 0 or 16, props_hash = 777, last_interaction = os.time(),
            }
        end
    end
    R.setNextId(id + 1000)
    local origQuery = MySQL.query.await
    MySQL.query.await = function(q, p)
        if q:find('INNER JOIN persist_vehicles') then
            local out = {}
            for _, r in ipairs(rows) do if r.vehicle_id then out[#out + 1] = { id = r.vehicle_id, state = 0, citizenid = r.citizenid } end end
            return out
        end
        return origQuery(q, p)
    end
    local P = require 'tools.sim.profiler'
    P.install(R)
    require 'server.main'
    R.readyFn()
    R.advance(1000)
    return R, P
end

local function placePlayers(R, n, nearParking)
    for i = 1, n do
        local pk = R.parkings[(i - 1) % #R.parkings + 1]
        if nearParking then R.addPlayer(i, pk.x + 40.0, pk.y + 40.0)
        else R.addPlayer(i, -3000 + R.rand() * 7000, -3000 + R.rand() * 10000) end
    end
end

-- Scénarios serveur ----------------------------------------------------------
scenario('srv_empty', 'serveur', 'repos', 'Serveur sans joueur, 5 000 véhicules en données', function()
    local R, P = serverSetup({ parkings = 100, perParking = 50 })
    R.advance(5000)
    P.start() R.advance(60000) return P.stop()
end)

scenario('srv_idle64', 'serveur', 'repos', '64 joueurs immobiles près de véhicules en jeu (≈ 350 entités)', function()
    local R, P = serverSetup({ parkings = 64, perParking = 30 })
    placePlayers(R, 64, true)
    R.advance(60000) -- montée en charge terminée
    P.start() R.advance(60000) return P.stop()
end)

scenario('srv_move64', 'serveur', 'stress', 'Stress : 64 joueurs qui roulent en permanence (25 m/s) sur une carte de 5 000 véhicules', function()
    local R, P = serverSetup({ parkings = 100, perParking = 50 })
    placePlayers(R, 64, true)
    R.advance(30000)
    local dirs = {}
    for i = 1, 64 do local a = R.rand() * math.pi * 2 dirs[i] = { math.cos(a) * 25.0, math.sin(a) * 25.0 } end
    P.start()
    for _ = 1, 600 do -- 60 s, pas de 100 ms
        for i = 1, 64 do
            local ped = R.entities[R.players[i].ped]
            ped.x, ped.y = ped.x + dirs[i][1] * 0.1, ped.y + dirs[i][2] * 0.1
        end
        R.advance(100)
    end
    return P.stop()
end)

scenario('srv_traffic', 'serveur', 'repos', '64 joueurs immobiles + trafic PNJ (6 véhicules créés/supprimés par seconde, 400 en circulation)', function()
    local R, P = serverSetup({ parkings = 64, perParking = 30,
        config = os.getenv('TRAFFIC_TRACK_ALL') and { AntiDupe = { ignorePopulationTypes = {} } } or nil })
    placePlayers(R, 64, true)
    -- trafic initial
    local traffic = {}
    for i = 1, 400 do traffic[#traffic + 1] = R.spawnTraffic(R.rand() * 6000 - 3000, R.rand() * 9000 - 3000) end
    R.advance(60000)
    P.start()
    for _ = 1, 600 do -- 60 s : 6 créations + 6 suppressions par seconde (renouvellement du trafic)
        if R.now % 1000 < 100 then
            for _ = 1, 6 do
                DeleteEntity(table.remove(traffic, 1))
                traffic[#traffic + 1] = R.spawnTraffic(R.rand() * 6000 - 3000, R.rand() * 9000 - 3000)
            end
        end
        R.advance(100)
    end
    return P.stop()
end)

scenario('srv_parking400', 'serveur', 'action', 'Un joueur arrive au milieu d\'un parking de 400 véhicules', function()
    local R, P = serverSetup({ parkings = 1, perParking = 400 })
    R.addPlayer(1, 5000.0, 5000.0)
    R.advance(5000)
    P.start()
    R.movePlayer(1, R.parkings[1].x + 60.0, R.parkings[1].y + 80.0)
    R.advance(30000)
    return P.stop()
end)

scenario('srv_flush', 'serveur', 'action', 'Flush de 350 véhicules modifiés (toutes les 30 s)', function()
    local R, P = serverSetup({ parkings = 1, perParking = 350 })
    local Store = require 'server.store'
    local Saver = require 'server.saver'
    for _, rec in pairs(Store.records) do
        Store.putHeavy(rec.id, { props = ('{"p":{"color1":3,"plate":"%s"},"x":{}}'):format(rec.plate) })
        Saver.markDirty(rec, Store.D.META | Store.D.PROPS)
    end
    P.start() R.advance(31000) return P.stop()
end)

scenario('srv_snapshots', 'serveur', 'action', '20 joueurs descendent de leur véhicule dans la même seconde', function()
    local R, P = serverSetup({ parkings = 20, perParking = 10 })
    placePlayers(R, 20, true)
    R.advance(30000)
    local Store = require 'server.store'
    P.start()
    local n = 0
    for _, rec in pairs(Store.records) do
        if rec.spawnState == 'live' and n < 20 then
            n = n + 1
            local e = R.entities[rec.entity]
            e.forcedOwner = nil
            local owner = NetworkGetEntityOwner(rec.entity)
            if owner > 0 then
                local snap = R.fakeSnapshot(e)
                R.clientSends(owner, 'qbx_persistence:server:snapshot', e.netId, 'exit', snap)
            end
        end
    end
    R.advance(10000)
    return P.stop()
end)

scenario('srv_txadmin', 'serveur', 'action', 'Restart planifié txAdmin : 300 véhicules en jeu (dont 30 utilisés) + flush', function()
    local R, P = serverSetup({ parkings = 10, perParking = 30, config = { Streaming = { maxPerPlayer = 40 } } })
    placePlayers(R, 10, true)
    R.advance(40000)
    local Store = require 'server.store'
    local n = 0
    for _, rec in pairs(Store.records) do
        if rec.spawnState == 'live' and n < 30 then n = n + 1 rec.activeSinceSnap = true end
    end
    P.start()
    TriggerEvent('txAdmin:events:scheduledRestart', { secondsRemaining = 60 })
    R.advance(45000)
    return P.stop()
end)

-- Mise en place client commune -----------------------------------------------
local function clientSetup()
    local R = require 'tools.sim.client_runtime'
    local config = require 'config.server'
    config.Debug, config.Logs.console = false, false
    local P = require 'tools.sim.profiler'
    P.install(R)
    require 'client.main'
    R.advance(1000)
    return R, P, config
end

scenario('cli_idle', 'client', 'repos', 'Joueur à pied, rien ne se passe', function()
    local R, P = clientSetup()
    P.start() R.advance(60000) return P.stop()
end)

scenario('cli_drive', 'client', 'repos', 'Conduite d\'un véhicule persistant (surveillance moteur)', function()
    local R, P = clientSetup()
    local veh, e = R.newVehicle('DRIVE001')
    e.state.persistentId = 1
    e.engineOn = true
    CreateThread(function() R.setCache('vehicle', veh) R.setCache('seat', -1) end)
    R.advance(2000)
    P.start() R.advance(60000) return P.stop()
end)

scenario('cli_combat', 'client', 'action', 'Fusillade : 60 événements de dégâts/s sur des PNJ et véhicules non persistants', function()
    local R, P = clientSetup()
    local targets = {}
    for i = 1, 10 do targets[i] = R.newVehicle('NPC' .. i) end
    -- les événements de jeu arrivent par paquets de 6 toutes les 100 ms (60/s)
    P.start()
    for _ = 1, 600 do
        CreateThread(function()
            for k = 1, 6 do TriggerEvent('gameEventTriggered', 'CEventNetworkEntityDamage', { targets[k], R.ped.handle }) end
        end)
        R.advance(100)
    end
    return P.stop()
end)

--- Props réalistes (~110 clés, comme lib.getVehicleProperties sur un véhicule moddé)
local function realisticProps()
    local p = { plate = 'X', model = 1, bodyHealth = 987.3, engineHealth = 1000.0, tankHealth = 1000.0,
        fuelLevel = 63.2, oilLevel = 5.1, dirtLevel = 3.4, color1 = { 12, 40, 200 }, color2 = 3, pearlescentColor = 5,
        interiorColor = 0, dashboardColor = 0, wheelColor = 156, wheelWidth = 1.0, wheelSize = 1.0, wheels = 0,
        windowTint = 1, xenonColor = 255, neonEnabled = { true, true, false, false }, neonColor = { 255, 0, 255 },
        extras = { ['1'] = 0, ['2'] = 1 }, tyreSmokeColor = { 255, 255, 255 }, livery = -1, windows = { 1 },
        doors = {}, tyres = {}, plateIndex = 0, paintType1 = 1, paintType2 = 0 }
    for i = 1, 48 do p['modX' .. i] = (i % 5) - 1 end
    for i = 1, 30 do p['extraKey' .. i] = i end -- clés supplémentaires des versions récentes d'ox_lib
    return p
end

local function applyMany(R, count, perSecond, withDeform)
    local U = require 'shared.utils'
    local stored = U.canonicalJson({ p = realisticProps(), x = {} })
    local deform = withDeform and '5,7,3|4:0.12:0:-0.05;12:0.3:0.1:0;30:0.2:0:0;55:0.15:0:0' or nil
    local interval = 1000 / perSecond
    for i = 1, count do
        local veh, e = R.newVehicle(('APP%05d'):format(i), 50.0 + i, 0.0, 30.0)
        e.state.persistentId = i
        R.serverSends('qbx_persistence:client:apply', e.netId, i, stored, deform, 0)
        R.advance(interval)
    end
end

scenario('cli_parking', 'client', 'action', 'Arrivée dans un parking : application de 80 véhicules (cadence serveur)', function()
    local R, P, config = clientSetup()
    -- cadence vue par UN client : plafond de spawns par joueur et par seconde
    local rate = math.min(1000 / config.Streaming.queueInterval * config.Streaming.spawnBudget,
        config.Streaming.maxSpawnsPerPlayerPerSecond)
    P.start()
    applyMany(R, 80, rate, false)
    R.advance(5000)
    return P.stop()
end)

scenario('cli_deform', 'client', 'action', 'Réapparition de 10 véhicules déformés', function()
    local R, P, config = clientSetup()
    local rate = math.min(1000 / config.Streaming.queueInterval * config.Streaming.spawnBudget,
        config.Streaming.maxSpawnsPerPlayerPerSecond)
    P.start()
    applyMany(R, 10, rate, true)
    R.advance(5000)
    return P.stop()
end)

scenario('cli_exit', 'client', 'action', 'Sortie d\'un véhicule persistant accidenté (snapshot + déformation)', function()
    local R, P = clientSetup()
    local veh, e = R.newVehicle('EXIT0001')
    e.state.persistentId = 1
    e.body = 650.0
    e.deform = {}
    R.setCache('vehicle', veh) R.setCache('seat', -1)
    R.advance(2000)
    P.start()
    CreateThread(function() R.setCache('seat', false) R.setCache('vehicle', false) end)
    R.advance(5000)
    return P.stop()
end)

-------------------------------------------------------------------------------
-- Exécution
-------------------------------------------------------------------------------
local function fmt(v) return ('%.4f'):format(v) end

local only = arg and arg[1]
if only then
    local s = assert(S[only], 'scénario inconnu : ' .. only)
    if os.getenv('HOTSPOTS') then require('tools.sim.profiler').hotspots = {} end
    if os.getenv('PEAKS') then require('tools.sim.profiler').peaks = {} end
    local r = s.fn()
    if os.getenv('TIMELINE') then
        local f = require('tools.sim.profiler').frames
        -- coût par tranche de 250 ms sur les 6 premières secondes
        local per = math.floor(250 / (1000 / 60))
        local line = {}
        for i = 1, math.min(#f, per * 24), per do
            local acc = 0
            for j = i, math.min(i + per - 1, #f) do acc = acc + f[j] end
            line[#line + 1] = ('%.2f'):format(acc)
        end
        print('ms par 250 ms : ' .. table.concat(line, ' '))
        -- autour de la pire seconde
        local win, best, bi, acc = 60, 0, 1, 0
        for i = 1, #f do
            acc = acc + f[i]
            if i > win then acc = acc - f[i - win] end
            if acc > best then best, bi = acc, i end
        end
        local parts = {}
        for i = math.max(1, bi - 90), math.min(#f, bi + 30), per do
            local a2 = 0
            for j = i, math.min(i + per - 1, #f) do a2 = a2 + f[j] end
            parts[#parts + 1] = ('%.2f'):format(a2)
        end
        print(('pire seconde à t=%.1f s : '):format(bi / 60) .. table.concat(parts, ' '))
    end
    if os.getenv('PHASES') then
        local st = require('server.streamer').stats
        local t = math.max(st.ticks, 1)
        print(('phases/tick : joueurs %.3f  spawn %.3f  en jeu %.3f  anti-dupe %.3f ms'):format(
            st.phase.players / t, st.phase.eval / t, st.phase.live / t, st.phase.sweep / t))
    end
    local pk = require('tools.sim.profiler').peaks
    if pk then
        local list = {}
        for k, v in pairs(pk) do list[#list + 1] = { k, v } end
        table.sort(list, function(a, b) return a[2].total > b[2].total end)
        print('origine du thread                         total ms   max ms   reprises   instr. total   instr. max')
        for i = 1, math.min(15, #list) do
            local e = list[i][2]
            print(('%-42s %8.3f %8.3f %8d %14d %12d'):format(list[i][1], e.total, e.max, e.n, e.itotal or 0, e.imax or 0))
        end
    end
    local hs = require('tools.sim.profiler').hotspots
    if hs then
        local list = {}
        for k, v in pairs(hs) do if not k:find('tools/') then list[#list + 1] = { k, v } end end
        table.sort(list, function(a, b) return a[2] > b[2] end)
        for i = 1, math.min(25, #list) do print(('%6d  %s'):format(list[i][2], list[i][1])) end
    end
    -- répartition image par image (instructions, natifs + allocations) pour l'agrégation
    local framesOut = os.getenv('FRAMES_OUT')
    if framesOut then
        local P = require('tools.sim.profiler')
        local ff = assert(io.open(framesOut, 'w'))
        for i = 1, #P.fInstr do ff:write(('%d %.6f\n'):format(P.fInstr[i], P.fOther[i])) end
        ff:close()
    end
    print(('LUA %.6f %d'):format(r.luaTotalMs, r.instrTotal))
    print(('RESULT %s %s %s %s %s %s %s'):format(fmt(r.avg), fmt(r.peak1s), fmt(r.peakFrame), fmt(r.cpuPerSec), ('%.0f'):format(r.nativesPerSec), ('%.0f'):format(r.seconds), ('%.1f'):format(r.allocKbPerSec)))
    os.exit(0)
end

local lines = {
    ('# Simulation resmon — qbx_persistence (%s)'):format(os.date('%Y-%m-%d')),
    '',
    ('Coût modélisé d\'un natif : %s µs. Valeurs en **ms par image à 60 i/s** (unité de resmon).'):format(os.getenv('NATIVE_US') or '0.5'),
    ('Cibles : repos **< %.3f** (affiché 0.00) · actions **≤ %.2f** en moyenne sur 1 s.'):format(TARGET_IDLE, TARGET_PEAK),
    '',
    '| Côté | Scénario | Type | Moyenne | Pire 1 s | Pire image | Natifs/s | Alloc. Ko/s | Cible |',
    '|---|---|---|---:|---:|---:|---:|---:|:---:|',
}
local allOk = true
for _, id in ipairs(order) do
    local s = S[id]
    -- Mesure en deux temps (voir docs/RESMON.md, « Méthode ») :
    --  1. RUNS exécutions au temps réel : médiane des natifs et allocations, et MEILLEUR temps
    --     Lua total (une pointe de la machine ne fait qu'augmenter le temps : le minimum est
    --     l'estimation la moins bruitée du coût propre du script) ;
    --  2. une exécution qui compte les instructions image par image (déterministe) : elle
    --     répartit ce temps dans les images. coût(image) = instructions × (temps / instructions)
    --     + natifs + allocations de cette image.
    local runs, luaTotals = {}, {}
    local out
    local env = 'MALLOC_TRIM_THRESHOLD_=2000000000 MALLOC_TOP_PAD_=67108864'
    for _ = 1, tonumber(os.getenv('RUNS') or 3) do
        local p = io.popen(('%s lua5.4 tools/resmon_sim.lua %s 2>&1'):format(env, id))
        out = p:read('a')
        p:close()
        local r = { out:match('RESULT (%S+) (%S+) (%S+) (%S+) (%S+) (%S+) (%S+)') }
        if #r == 7 then runs[#runs + 1] = r end
        local lt = tonumber(out:match('LUA (%S+)'))
        if lt then luaTotals[#luaTotals + 1] = lt end
    end
    local function median(i)
        local v = {}
        for k = 1, #runs do v[k] = tonumber(runs[k][i]) end
        table.sort(v)
        return v[(#v + 1) // 2]
    end
    local avg, pk, pf, cps, nps, akb
    if #runs > 0 then avg, pk, pf, cps, nps, akb = median(1), median(2), median(3), median(4), median(5), median(7) end
    local framesFile = os.tmpname()
    local p = io.popen(('COUNT_INSTR=1 FRAMES_OUT=%s %s lua5.4 tools/resmon_sim.lua %s 2>&1'):format(framesFile, env, id))
    local outI = p:read('a')
    p:close()
    local instrTotal = tonumber(outI:match('LUA %S+ (%d+)'))
    table.sort(luaTotals)
    if avg and instrTotal and instrTotal > 0 and #luaTotals > 0 then
        local msPerInstr = luaTotals[1] / instrTotal
        local frames = {}
        for line in io.lines(framesFile) do
            local ins, other = line:match('(%S+) (%S+)')
            frames[#frames + 1] = tonumber(ins) * msPerInstr + tonumber(other)
        end
        avg, pk, pf = require('tools.sim.profiler').summarize(frames)
    end
    os.remove(framesFile)
    if not avg then
        print('ERREUR ' .. id .. '\n' .. out)
        allOk = false
    else
        avg, pk, pf = tonumber(avg), tonumber(pk), tonumber(pf)
        local ok
        if s.kind == 'repos' then ok = pk < TARGET_IDLE else ok = pk <= TARGET_PEAK end
        -- « stress » : charge extrême hors usage normal, comparée à la cible d'action mais
        -- documentée comme hors cible (docs/RESMON.md) : n'entre pas dans le verdict global
        if s.kind ~= 'stress' then allOk = allOk and ok end
        nps = ('%.0f'):format(nps)
        lines[#lines + 1] = ('| %s | %s | %s | %.3f | %.3f | %.3f | %s | %.1f | %s |'):format(
            s.side, s.label, s.kind, avg, pk, pf, nps, akb, ok and '✅' or '❌')
        print(('%-15s %-7s moy %.4f  pire1s %.4f  pire image %.4f  natifs/s %s  alloc %.1f Ko/s  %s'):format(
            id, s.kind, avg, pk, pf, nps, akb, ok and 'OK' or 'HORS CIBLE'))
    end
end
lines[#lines + 1] = ''
lines[#lines + 1] = '« Pire image » : une seule image isolée ; resmon affiche une moyenne glissante, comparable à « Pire 1 s ».'
local outFile = os.getenv('RESMON_OUT')
if outFile then
    local f = io.open(outFile, 'w') f:write(table.concat(lines, '\n') .. '\n') f:close()
end
print(allOk and 'RESMON OK' or 'RESMON HORS CIBLE')
os.exit(allOk and 0 or 1)
