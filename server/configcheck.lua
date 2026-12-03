--[[
    Validation complète de la configuration (config/shared.lua + config/server.lua),
    exécutée AVANT le chargement des autres modules (server/main.lua).

    Pour chaque réglage : type, bornes, valeurs permises. Toute clé inconnue est une
    erreur (une faute de frappe — `spawnRadus` — serait sinon ignorée en silence et la
    valeur par défaut utilisée). S'ajoutent les cohérences entre réglages (rayon de
    despawn > rayon de spawn, taille de chunk…).

    ConfigCheck.run(config) -> { 'message d'erreur', ... } (vide = configuration valide)
]]
local ConfigCheck = {}

-------------------------------------------------------------------------------
-- Règles
-------------------------------------------------------------------------------
local function num(min, max, int) return { kind = 'number', min = min, max = max, int = int } end
local function int(min, max) return num(min, max, true) end
local BOOL = { kind = 'boolean' }
local function str(pattern, hint) return { kind = 'string', pattern = pattern, hint = hint } end
local function enum(...) return { kind = 'enum', values = { ... } } end
local function custom(fn) return { kind = 'custom', fn = fn } end -- fn(value, path, err)

local IDENT = str('^[%w_]+$', 'lettres, chiffres, _')
local COMMAND = str('^[%w_]+$', 'nom de commande : lettres, chiffres, _')
local ACTION = enum('impound', 'insurance', 'keep', 'delete')

local function listOf(rule, minLen)
    return custom(function(v, path, err, check)
        if type(v) ~= 'table' then return err('%s : liste attendue', path) end
        local n = 0
        for k in pairs(v) do
            n = n + 1
            if math.type(k) ~= 'integer' or k < 1 then return err('%s : liste attendue (clé %s)', path, tostring(k)) end
        end
        if n ~= #v then return err('%s : liste à trous', path) end
        if minLen and n < minLen then return err('%s : au moins %d élément(s)', path, minLen) end
        for i = 1, n do check(rule, v[i], ('%s[%d]'):format(path, i)) end
    end)
end

local function point(path, p, err)
    if type(p) ~= 'table' and type(p) ~= 'vector3' then return err('%s : point { x, y, z } attendu', path) end
    for _, axis in ipairs({ 'x', 'y', 'z' }) do
        local c = p[axis]
        if type(c) ~= 'number' or c ~= c or c == math.huge or c == -math.huge then
            return err('%s.%s : nombre fini attendu', path, axis)
        end
    end
end

-- Zone (format Exclusions.zones / Policies.waterZones)
local ZONE_KEYS = { name = true, minZ = true, maxZ = true, min = true, max = true, center = true, radius = true, bucket = true }
local zones = custom(function(v, path, err)
    if type(v) ~= 'table' then return err('%s : liste de zones attendue', path) end
    for i, z in ipairs(v) do
        local zp = ('%s[%d]'):format(path, i)
        if type(z) ~= 'table' then
            err('%s : table attendue', zp)
        else
            for k in pairs(z) do
                if not ZONE_KEYS[k] then err('%s : clé inconnue « %s »', zp, tostring(k)) end
            end
            if z.name ~= nil and type(z.name) ~= 'string' then err('%s.name : texte attendu', zp) end
            if z.minZ ~= nil and type(z.minZ) ~= 'number' then err('%s.minZ : nombre attendu', zp) end
            if z.maxZ ~= nil and type(z.maxZ) ~= 'number' then err('%s.maxZ : nombre attendu', zp) end
            if (z.min == nil) ~= (z.max == nil) then err('%s : min et max vont ensemble', zp) end
            if z.min ~= nil then point(zp .. '.min', z.min, err) point(zp .. '.max', z.max, err) end
            if (z.center == nil) ~= (z.radius == nil) then err('%s : center et radius vont ensemble', zp) end
            if z.center ~= nil then
                point(zp .. '.center', z.center, err)
                if type(z.radius) ~= 'number' or z.radius <= 0 then err('%s.radius : nombre > 0 attendu', zp) end
            end
            if z.bucket ~= nil and math.type(z.bucket) ~= 'integer' then err('%s.bucket : entier attendu', zp) end
            if z.minZ == nil and z.maxZ == nil and z.min == nil and z.center == nil then
                err('%s : aucune condition (minZ, maxZ, min/max ou center/radius)', zp)
            end
        end
    end
end)

local RATE = custom(function(v, path, err)
    if type(v) ~= 'table' then return err('%s : table { rate, burst } attendue', path) end
    for k in pairs(v) do if k ~= 'rate' and k ~= 'burst' then err('%s : clé inconnue « %s »', path, tostring(k)) end end
    if type(v.rate) ~= 'number' or v.rate <= 0 or v.rate > 1000 then err('%s.rate : nombre dans ]0, 1000] attendu', path) end
    if math.type(v.burst) ~= 'integer' or v.burst < 1 or v.burst > 10000 then err('%s.burst : entier dans [1, 10000] attendu', path) end
end)

local SCHEMA = {
    Debug = BOOL,
    Locale = enum('fr', 'en', 'auto'),
    Bridge = {
        framework = IDENT, garage = IDENT, keys = IDENT, fuel = IDENT, mileage = IDENT, logs = IDENT, notify = IDENT,
    },
    Garage = {
        table = IDENT,
        columns = {
            id = IDENT, citizenid = IDENT, plate = IDENT, model = IDENT,
            state = IDENT, garage = IDENT, depotPrice = IDENT,
        },
        states = { out = int(-1000, 1000), garaged = int(-1000, 1000), impounded = int(-1000, 1000) },
        impoundGarage = str('^.+$', 'non vide'),
        stateCacheTtl = num(0, 3600),
        maxStalePurge = int(0, 1000000),
        maxStaleRatio = num(0, 1),
    },
    Keys = { giveToOwnerOnSpawn = BOOL },
    Database = { autoInstall = BOOL },
    Chunks = { size = num(50, 2000), cellSize = num(10, 2000) },
    Streaming = {
        tickInterval = int(250, 10000),
        sliceBudgetMs = num(0.005, 5),
        spawnRadius = num(20, 1000),
        despawnRadius = num(30, 1500),
        moveThreshold = num(1, 500),
        forceEvalEvery = int(1, 1000),
        queueInterval = int(10, 5000),
        spawnBudget = int(1, 100),
        maxSpawnsPerPlayerPerSecond = int(1, 100),
        coldPollEvery = int(1, 100),
        maxInflight = int(1, 200),
        maxSpawned = int(1, 5000),
        maxPerPlayer = int(1, 1000),
        ownerWaitTimeout = int(500, 60000),
        applyTimeout = int(500, 60000),
        applyRetries = int(0, 20),
        retryDelay = int(0, 600000),
        collisionTimeout = int(500, 60000),
    },
    Save = {
        autoPersistOwned = BOOL,
        snapshotTimeout = int(250, 60000),
        restoreEngineState = BOOL,
        flushInterval = int(5, 3600),
        engineCheckInterval = int(100, 60000),
        damageDebounce = int(100, 60000),
        despawnSnapshot = enum('active', 'always', 'never'),
        requestsPerSecond = int(1, 100),
        fullIngestPerSecond = num(0.1, 100),
        backlogThreshold = int(1, 500),
        fullIngestBacklog = num(0.1, 100),
        maxQueuedPerPlayer = int(1, 500),
    },
    Deformation = {
        enabled = BOOL,
        grid = { x = int(1, 12), y = int(1, 12), z = int(1, 12) },
        inset = num(0.1, 1),
        threshold = num(0, 1),
        decimals = int(0, 6),
        maxPasses = int(1, 50),
        passDelay = int(0, 5000),
        tolerance = num(0.05, 1),
        damageMultiplier = num(0, 100000),
        positionScale = num(0.5, 5),
        radius = num(0.01, 2000),
        maxChars = int(64, 65535),
    },
    Exclusions = {
        buckets = listOf(int(0, 2147483647)),
        bucketRanges = listOf(custom(function(v, path, err)
            if type(v) ~= 'table' or math.type(v[1]) ~= 'integer' or math.type(v[2]) ~= 'integer' or v[1] > v[2] then
                err('%s : { min, max } entiers avec min <= max attendu', path)
            end
        end)),
        zones = zones,
    },
    Policies = {
        destroyed = ACTION,
        water = ACTION,
        waterLevel = num(0, 1),
        waterMaxZ = num(-500, 500),
        waterZones = zones,
        delay = int(0, 3600),
        impoundPrice = int(0, 100000000),
        abandonDays = int(0, 3650),
        abandonAction = ACTION,
        abandonStaff = BOOL,
        abandonCheckInterval = int(60, 86400),
        externalDelete = enum('respawn', 'drop'),
        externalCheckDelay = int(0, 120),
    },
    AntiDupe = {
        ignorePopulationTypes = listOf(int(0, 10)),
        duplicates = enum('delete', 'log'),
        requireGarageProof = BOOL,
    },
    Cache = { heavyMax = int(16, 100000) },
    Security = {
        maxReportDistance = num(5, 1000),
        candidateCooldown = int(0, 86400),
        maxPropsSize = int(1024, 1048576),
        keepUnknownProps = BOOL,
        teleportDistance = num(10, 100000),
        rateLimits = { snapshot = RATE, applied = RATE, candidate = RATE, player = RATE, admin = RATE },
        strikesBeforeAlert = int(1, 10000),
    },
    Permissions = { group = str('^[%w_%.%-]+$', 'principal ACE, ex. group.admin') },
    Commands = {
        myVehicles = COMMAND,
        myVehiclesKey = str('^[%w_]*$', 'touche (ex. F7) ou vide'),
        persist = COMMAND, unpersist = COMMAND, spawn = COMMAND, admin = COMMAND,
        debug = COMMAND, profile = COMMAND, check = COMMAND, loadtest = COMMAND,
    },
    Admin = {
        listMax = int(1, 5000),
        debugRadius = num(10, 2000),
        debugInterval = int(250, 60000),
        debugDrawDistance = num(10, 2000),
    },
    LoadTest = {
        models = listOf(str('^[%w_]+$', 'nom de modèle'), 1),
        spacing = num(2, 100),
        max = int(1, 10000),
    },
    Logs = {
        webhookConvar = IDENT,
        console = BOOL,
    },
}
ConfigCheck.SCHEMA = SCHEMA

-------------------------------------------------------------------------------
-- Vérification
-------------------------------------------------------------------------------
local function typeName(v) return type(v) == 'number' and math.type(v) or type(v) end

local function checkValue(rule, v, path, err)
    if rule.kind == nil then -- section : table de règles
        if type(v) ~= 'table' then return err('%s : section attendue (%s trouvé)', path, typeName(v)) end
        for k in pairs(v) do
            if rule[k] == nil then err('%s : clé inconnue « %s » (faute de frappe ?)', path, tostring(k)) end
        end
        for k, sub in pairs(rule) do
            if v[k] == nil then
                err('%s.%s : réglage manquant', path, k)
            else
                checkValue(sub, v[k], path .. '.' .. k, err)
            end
        end
    elseif rule.kind == 'number' then
        if type(v) ~= 'number' or v ~= v then return err('%s : nombre attendu (%s trouvé)', path, typeName(v)) end
        if rule.int and math.type(v) ~= 'integer' and v ~= math.floor(v) then return err('%s : entier attendu (%s)', path, v) end
        if v < rule.min or v > rule.max then return err('%s : %s hors de [%s, %s]', path, v, rule.min, rule.max) end
    elseif rule.kind == 'boolean' then
        if type(v) ~= 'boolean' then return err('%s : true ou false attendu (%s trouvé)', path, typeName(v)) end
    elseif rule.kind == 'string' then
        if type(v) ~= 'string' then return err('%s : texte attendu (%s trouvé)', path, typeName(v)) end
        if rule.pattern and not v:match(rule.pattern) then return err('%s : « %s » invalide (%s)', path, v, rule.hint or rule.pattern) end
    elseif rule.kind == 'enum' then
        for i = 1, #rule.values do if v == rule.values[i] then return end end
        return err('%s : « %s » invalide (valeurs permises : %s)', path, tostring(v), table.concat(rule.values, ', '))
    elseif rule.kind == 'custom' then
        rule.fn(v, path, err, function(r, value, p) checkValue(r, value, p, err) end)
    end
end

--- Cohérences entre réglages (seulement si les valeurs ont le bon type).
local function crossChecks(c, err)
    local st, ch = c.Streaming, c.Chunks
    local function n(v) return type(v) == 'number' end
    if n(st.spawnRadius) and n(st.despawnRadius) and st.despawnRadius < st.spawnRadius + 20 then
        err('Streaming.despawnRadius (%s) doit dépasser spawnRadius (%s) d\'au moins 20 m (hystérésis)', st.despawnRadius, st.spawnRadius)
    end
    if n(ch.size) and n(st.despawnRadius) and ch.size < st.despawnRadius then
        err('Chunks.size (%s) doit être >= Streaming.despawnRadius (%s)', ch.size, st.despawnRadius)
    end
    if n(ch.size) and n(ch.cellSize) and ch.cellSize > ch.size then
        err('Chunks.cellSize (%s) doit être <= Chunks.size (%s)', ch.cellSize, ch.size)
    end
    if n(st.maxPerPlayer) and n(st.maxSpawned) and st.maxPerPlayer > st.maxSpawned then
        err('Streaming.maxPerPlayer (%s) doit être <= maxSpawned (%s)', st.maxPerPlayer, st.maxSpawned)
    end
    if n(st.applyTimeout) and n(st.tickInterval) and st.applyTimeout < st.tickInterval then
        err('Streaming.applyTimeout (%s) doit être >= tickInterval (%s)', st.applyTimeout, st.tickInterval)
    end
    local sv = c.Save
    if n(sv.fullIngestBacklog) and n(sv.fullIngestPerSecond) and sv.fullIngestBacklog < sv.fullIngestPerSecond then
        err('Save.fullIngestBacklog (%s) doit être >= fullIngestPerSecond (%s)', sv.fullIngestBacklog, sv.fullIngestPerSecond)
    end
    -- valeurs d'état garage distinctes
    local states, seen = c.Garage.states, {}
    if type(states) == 'table' then
        for name, value in pairs(states) do
            if seen[value] then err('Garage.states : %s et %s ont la même valeur (%s)', seen[value], name, tostring(value)) end
            seen[value] = name
        end
    end
    -- noms de commandes distincts
    local names = {}
    for key, name in pairs(c.Commands) do
        if key ~= 'myVehiclesKey' and type(name) == 'string' then
            if names[name] then err('Commands.%s et Commands.%s utilisent le même nom « %s »', names[name], key, name) end
            names[name] = key
        end
    end
    local d = c.Deformation
    if type(d.grid) == 'table' and n(d.grid.x) and n(d.grid.y) and n(d.grid.z) and n(d.maxChars) then
        -- pire cas : chaque point de surface déformé, ≈ 22 caractères par point
        local gx, gy, gz = d.grid.x, d.grid.y, d.grid.z
        local surface = gx * gy * gz - math.max(gx - 2, 0) * math.max(gy - 2, 0) * math.max(gz - 2, 0)
        if surface * 22 > d.maxChars * 2 then
            err('Deformation.maxChars (%s) trop petit pour une grille de %d points de surface', d.maxChars, surface)
        end
    end
end

function ConfigCheck.run(config)
    local errors = {}
    local function err(fmt, ...)
        local ok, msg = pcall(string.format, fmt, ...)
        errors[#errors + 1] = ok and msg or fmt
    end
    if type(config) ~= 'table' then
        err('configuration absente')
        return errors
    end
    for k in pairs(config) do
        if SCHEMA[k] == nil then err('section inconnue « %s » (faute de frappe ?)', tostring(k)) end
    end
    for k, rule in pairs(SCHEMA) do
        if config[k] == nil then
            err('section ou réglage manquant : %s', k)
        else
            checkValue(rule, config[k], k, err)
        end
    end
    if #errors == 0 then crossChecks(config, err) end
    table.sort(errors)
    return errors
end

return ConfigCheck
