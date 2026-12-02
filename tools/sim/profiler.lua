--[[
    Profileur « resmon » simulé.

    Mesure, image par image, le temps CPU du code Lua du script (os.clock) en
    EXCLUANT le temps passé dans les natifs simulés (qui ne sont que des stubs),
    puis ajoute un coût modélisé par appel de natif :

        coût(image) = temps Lua réel du script + Σ natifs × coût unitaire × poids

    - coût unitaire : NATIVE_US (µs) par appel, 0,5 µs par défaut (FiveM avec
      use_experimental_fxv2_oal ; un natif simple coûte typiquement 0,1–1 µs)
    - poids : certains appels valent plusieurs natifs (lib.setVehicleProperties
      ≈ 100 natifs, événements réseau = sérialisation, json ∝ taille…)

    Comptage d'instructions (COUNT_INSTR=1) : instructions Lua exécutées par image
    (crochet de comptage). Le temps réel d'une machine partagée a des pointes aléatoires
    sans rapport avec le script ; tools/resmon_sim.lua combine ce comptage (répartition
    déterministe dans le temps) avec le meilleur temps total de plusieurs exécutions
    sans crochet (niveau). Voir docs/RESMON.md, « Méthode ».

    Ce n'est PAS le resmon de FiveM : c'est une estimation reproductible pour
    comparer des versions et vérifier des budgets. La machine de test (Xeon
    2,1 GHz) est plus lente qu'un PC de jeu ou un serveur dédié récent : les
    temps Lua mesurés ici sont plutôt pessimistes.
    luacheck: ignore
]]
local P = {
    nativeUs = tonumber(os.getenv('NATIVE_US')) or 0.5,
    -- coût du ramasse-miettes par octet alloué par le script (allocation + collecte)
    gcNsPerByte = tonumber(os.getenv('GC_NS_PER_BYTE')) or 2,
    stubKb = 0,      -- Ko alloués par les stubs dans l'image courante (exclus)
    allocKb = 0,     -- Ko alloués par le script (cumul de la mesure)
    frameMs = 1000 / 60,
    inThread = false,
    stub = 0,        -- secondes de stub dans l'image courante
    calls = 0,       -- appels de natifs dans l'image courante
    residualUs = 0,  -- surcoût résiduel mesuré d'un appel enrobé (soustrait)
    natives = 0,     -- poids de natifs dans l'image courante
    frames = {},     -- coûts (ms) image par image
    nativeTotal = 0,
    instr = 0,       -- instructions Lua comptées (crochet), cumul
    stubInstr = 0,   -- instructions exécutées dans les stubs (exclues)
    instrStep = 25,  -- granularité du crochet de comptage
    countInstr = os.getenv('COUNT_INSTR') == '1',
}

local clock = os.clock

-- Fonctions du runtime qui ne sont PAS des natifs (ordonnanceur, événements locaux…)
local notNative = {
    CreateThread = true, Wait = true, SetTimeout = true, Citizen = true, AddEventHandler = true,
    RegisterNetEvent = true, TriggerEvent = true, RegisterCommand = true, RegisterKeyMapping = true,
    AddStateBagChangeHandler = true, GetGameTimer = true, IsDuplicityVersion = true,
    GetCurrentResourceName = true, LoadResourceFile = true, GetConvar = true, PlayerId = true,
}

-- Poids (en nombre de natifs équivalents)
local weights = {
    TriggerClientEvent = 10, TriggerServerEvent = 10, -- sérialisation msgpack + envoi
    Entity = 2,                                        -- accès statebag
    GetAllVehicles = function(_, res) return 1 + (res and #res or 0) / 10 end,
    GetPlayers = function(_, res) return 1 + (res and #res or 0) / 10 end,
    GetHashKey = function(args) return 1 + #(tostring(args[1] or '')) / 1000 end,
}

local depth = 0

local function wrap(name, fn, weight)
    return function(...)
        -- seul l'appel le plus externe compte (un stub peut appeler d'autres stubs)
        if not P.inThread or depth > 0 then return fn(...) end
        -- tout le temps passé ici (stub + comptabilité de l'enrobage) est exclu de la
        -- mesure ; seul le coût modélisé du natif (poids × NATIVE_US) est ajouté
        local i0 = P.instr
        local t0 = clock()
        local m0 = collectgarbage('count')
        depth = depth + 1
        local res = table.pack(pcall(fn, ...))
        depth = depth - 1
        if not res[1] then
            P.stubKb = P.stubKb + (collectgarbage('count') - m0)
            P.stub = P.stub + (clock() - t0)
            P.stubInstr = P.stubInstr + (P.instr - i0)
            error(res[2], 0)
        end
        table.remove(res, 1)
        res.n = res.n - 1
        local w = weight or weights[name] or 1
        if type(w) == 'function' then w = w(table.pack(...), res[1]) end
        P.natives = P.natives + w
        P.calls = P.calls + 1
        P.stubKb = P.stubKb + (collectgarbage('count') - m0)
        P.stub = P.stub + (clock() - t0)
        P.stubInstr = P.stubInstr + (P.instr - i0) -- stub + enrobage : jamais comptés au script
        return table.unpack(res, 1, res.n)
    end
end

--- Enveloppe tous les natifs globaux (fonctions en CamelCase) et les API coûteuses.
function P.install(R)
    for name, fn in pairs(_G) do
        if type(fn) == 'function' and name:match('^%u') and not notNative[name] then
            _G[name] = wrap(name, fn)
        end
    end
    -- json (C dans FiveM) : coût ∝ taille
    local jd, je = json.decode, json.encode
    json.decode = wrap('json.decode', jd, function(args) return 1 + #(args[1] or '') / 1000 end)
    json.encode = wrap('json.encode', je, 2)
    weights['json.decode'] = function(args) return 1 + #(tostring(args[1] or '')) / 1000 end
    -- oxmysql : l'appel d'export coûte, la requête s'exécute hors du thread Lua
    if MySQL then
        for _, kind in ipairs({ 'query', 'single', 'insert', 'update', 'prepare' }) do
            local t = MySQL[kind]
            if t and t.await then t.await = wrap('MySQL', t.await, 20) end
        end
        if MySQL.transaction and MySQL.transaction.await then
            MySQL.transaction.await = wrap('MySQL', MySQL.transaction.await, 20)
        end
    end
    -- ox_lib (client) : fonctions composées de nombreux natifs
    if lib then
        local function countKeys(args)
            local n = 0
            if type(args[2]) == 'table' then for _ in pairs(args[2]) do n = n + 1 end end
            return 2 + n * 1.2 -- ~1 à 2 natifs par propriété appliquée
        end
        local libWeights = {
            setVehicleProperties = countKeys, getVehicleProperties = 130, notify = 20,
            registerContext = 20, showContext = 20, inputDialog = 20, alertDialog = 20, logger = 5,
        }
        for k, w in pairs(libWeights) do
            if type(lib[k]) == 'function' then lib[k] = wrap('lib.' .. k, lib[k], w) end
        end
        if lib.callback and lib.callback.await then lib.callback.await = wrap('lib.callback', lib.callback.await, 10) end
    end
    -- exports d'autres ressources (qbx_core, garages…) : appel inter-ressources
    if R.exports then
        local mt = getmetatable(exports)
        if mt and mt.__index then
            local idx = mt.__index
            mt.__index = function(t, res)
                local proxy = idx(t, res)
                return setmetatable({}, { __index = function(_, f)
                    return wrap('export', proxy[f], 10)
                end })
            end
        end
    end

    -- Étalonnage : surcoût résiduel d'un appel enrobé (appel + retour non couverts
    -- par la mesure interne), soustrait ensuite par appel. Meilleur de 5 essais.
    do
        local probe = wrap('probe', function(a) return a end, 0)
        local best = math.huge
        for _ = 1, 5 do
            local co = coroutine.create(function()
                P.inThread = true
                P.stub, P.calls = 0, 0
                local t0 = clock()
                for i = 1, 20000 do probe(i) end
                local total = clock() - t0
                P.inThread = false
                return (total - P.stub) / 20000
            end)
            local _, per = coroutine.resume(co)
            if per and per < best then best = per end
        end
        P.residualUs = math.max(0, best * 1e6)
        P.stub, P.calls, P.natives = 0, 0, 0
    end

    local function countHook() P.instr = P.instr + P.instrStep end

    -- Le ramasse-miettes automatique est arrêté : il tourne entre les images (hors mesure),
    -- et le coût du GC est modélisé à partir des octets alloués par le script lui-même.
    collectgarbage('collect')
    collectgarbage('stop')
    local lastGcKb = collectgarbage('count')

    -- Ordonnanceur instrumenté : une « image » = frameMs de temps virtuel
    R.advance = function(ms)
        local step = P.frameMs
        local target = R.now + ms
        while R.now < target do
            P.stub, P.natives, P.calls, P.stubKb = 0, 0, 0, 0
            local lua, kb = 0, 0
            local instrFrame0, stubInstr0 = P.instr, P.stubInstr
            local i = 1
            while i <= #R.threads do
                local t = R.threads[i]
                if t.wakeAt <= R.now then
                    P.inThread = true
                    if P.hotspots and P.recording then
                        debug.sethook(t.co, function()
                            local info = debug.getinfo(2, 'Sl')
                            if info then
                                local key = info.short_src .. ':' .. (info.currentline or 0)
                                P.hotspots[key] = (P.hotspots[key] or 0) + 1
                            end
                        end, '', 200)
                    end
                    if P.countInstr and not P.hotspots then debug.sethook(t.co, countHook, '', P.instrStep) end
                    local t0 = clock()
                    local m0 = collectgarbage('count')
                    t.instr0 = P.instr
                    local stub0, nat0, calls0 = P.stub, P.natives, P.calls
                    local ok, res = coroutine.resume(t.co)
                    local dt = clock() - t0
                    lua = lua + dt
                    kb = kb + (collectgarbage('count') - m0)
                    if P.peaks and P.recording then
                        local cost = math.max(0, dt - (P.stub - stub0) - (P.calls - calls0) * P.residualUs / 1e6) * 1000
                            + (P.natives - nat0) * P.nativeUs / 1000
                        local o = t.origin or '?'
                        local e = P.peaks[o]
                        if not e then e = { max = 0, total = 0, n = 0 } P.peaks[o] = e end
                        e.n, e.total = e.n + 1, e.total + cost
                        if cost > e.max then e.max = cost end
                        local di = P.instr - (t.instr0 or P.instr)
                        e.itotal = (e.itotal or 0) + di
                        if di > (e.imax or 0) then e.imax = di end
                    end
                    P.inThread = false
                    if not ok then error('thread : ' .. tostring(res) .. '\n' .. debug.traceback(t.co)) end
                    if coroutine.status(t.co) == 'dead' then
                        table.remove(R.threads, i)
                    else
                        t.wakeAt = R.now + math.max(res or 0, 1)
                        i = i + 1
                    end
                else
                    i = i + 1
                end
            end
            local ownKb = math.max(0, kb - P.stubKb)
            local ownInstr = math.max(0, (P.instr - instrFrame0) - (P.stubInstr - stubInstr0))
            local luaMs = math.max(0, lua - P.stub - P.calls * P.residualUs / 1e6) * 1000
            local otherMs = P.natives * P.nativeUs / 1000 + ownKb * 1024 * P.gcNsPerByte / 1e6
            local cost = luaMs + otherMs
            if P.recording then
                P.frames[#P.frames + 1] = cost
                P.fInstr[#P.fInstr + 1] = ownInstr
                P.fLua[#P.fLua + 1] = luaMs
                P.fOther[#P.fOther + 1] = otherMs
                P.nativeTotal = P.nativeTotal + P.natives
                P.allocKb = P.allocKb + ownKb
            end
            R.now = R.now + step
            -- collecte hors mesure dès que le tas a grossi de 1 Mo (un tas qui grossit
            -- beaucoup d'un coup fait facturer des défauts de page au thread en cours :
            -- artefact du simulateur, absent du vrai GC incrémental de FiveM)
            if collectgarbage('count') - lastGcKb > 1024 then
                collectgarbage('collect')
                collectgarbage('stop')
                lastGcKb = collectgarbage('count')
            end
        end
    end
end

function P.start()
    P.frames, P.nativeTotal, P.recording, P.allocKb = {}, 0, true, 0
    P.fInstr, P.fLua, P.fOther = {}, {}, {}
end

--- Moyenne, pire moyenne glissante sur ~1 s et pire image d'une suite de coûts.
local function summarize(f)
    local n, total, peakFrame = #f, 0, 0
    for i = 1, n do
        total = total + f[i]
        if f[i] > peakFrame then peakFrame = f[i] end
    end
    local win = math.floor(1000 / P.frameMs + 0.5)
    local peak1s, acc = 0, 0
    for i = 1, n do
        acc = acc + f[i]
        if i > win then acc = acc - f[i - win] end
        if i >= math.min(win, n) then
            local avg = acc / math.min(i, win)
            if avg > peak1s then peak1s = avg end
        end
    end
    return n > 0 and total / n or 0, peak1s, peakFrame, total
end

function P.stop()
    P.recording = false
    local avg, peak1s, peakFrame, total = summarize(P.frames)
    local n = #P.frames
    local seconds = n * P.frameMs / 1000
    local luaTotal, instrTotal = 0, 0
    for i = 1, n do luaTotal, instrTotal = luaTotal + P.fLua[i], instrTotal + P.fInstr[i] end
    return {
        frames = n,
        seconds = seconds,
        avg = avg,                             -- ms par image (≈ resmon au repos)
        peak1s = peak1s,                       -- pire moyenne sur 1 s (≈ pic resmon)
        peakFrame = peakFrame,                 -- pire image isolée
        cpuPerSec = seconds > 0 and total / seconds or 0,
        nativesPerSec = seconds > 0 and P.nativeTotal / seconds or 0,
        allocKbPerSec = seconds > 0 and P.allocKb / seconds or 0,
        luaTotalMs = luaTotal,                 -- temps Lua propre du script (niveau)
        instrTotal = instrTotal,               -- instructions comptées (COUNT_INSTR=1)
    }
end

P.summarize = summarize

return P
