--[[
    Contrôles statiques complémentaires (lancés par tools/check.sh) :
      1. chaque clé de config lue par le code existe ; le code CLIENT ne lit que
         config/shared.lua (une clé serveur y serait nil en jeu) ;
      2. chaque event réseau serveur vérifie Store.ready et passe par un rate limit
         (ou une demande en attente) avant tout travail ;
      3. motifs interdits (code dynamique, shell, diffusion à tous les clients, options retirées).
    Usage : lua5.4 tools/static_check.lua (depuis la racine)
]]
local failures = 0
local function fail(fmt, ...)
    failures = failures + 1
    print('ÉCHEC : ' .. fmt:format(...))
end

local function read(path)
    local f = assert(io.open(path, 'r'))
    local s = f:read('a')
    f:close()
    return s
end

local function list(cmd)
    local out = {}
    local p = io.popen(cmd)
    for line in p:lines() do out[#out + 1] = line end
    p:close()
    return out
end

-- Le code sans les commentaires (une clé citée dans un commentaire n'est pas une lecture)
local function stripComments(src)
    src = src:gsub('%-%-%[(=*)%[.-%]%1%]', '')
    src = src:gsub('%-%-[^\n]*', '')
    return src
end

-------------------------------------------------------------------------------
-- 1. Clés de config
-------------------------------------------------------------------------------
local sharedCfg = dofile('config/shared.lua')
package.loaded['config.shared'] = nil
local serverCfg = (function()
    package.path = './?.lua;' .. package.path
    return require('config.server')
end)()

local function isClientFile(path)
    return path:match('^%./client/') or path:match('client%.lua$') or path:match('^%./shared/')
end

local checkedKeys = 0
for _, path in ipairs(list("find ./server ./client ./bridge ./shared -name '*.lua' | sort")) do
    local src = stripComments(read(path))
    local cfg = isClientFile(path) and sharedCfg or serverCfg
    local label = isClientFile(path) and 'config/shared.lua' or 'config/server.lua'
    local function checkKey(section, key, line)
        checkedKeys = checkedKeys + 1
        local t = cfg[section]
        if t == nil then
            fail('%s : config.%s introuvable dans %s (%s)', path, section, label, line)
        elseif key and type(t) ~= 'table' then
            fail('%s : config.%s n\'est pas une section', path, section)
        elseif key and t[key] == nil then
            fail('%s : config.%s.%s introuvable dans %s', path, section, key, label)
        end
    end
    -- accès directs config.Section.cle
    for section, key in src:gmatch('config%.(%u[%w_]*)%.([%a_][%w_]*)') do checkKey(section, key) end
    -- accès à une section seule : config.Section (sans clé)
    for section in src:gmatch('config%.(%u[%w_]*)[^%.%w_]') do checkKey(section, nil, 'section') end
    -- alias : local cfg = config.Section → cfg.cle
    for alias, section in src:gmatch('local%s+([%a_][%w_]*)%s*=%s*config%.(%u[%w_]*)%s') do
        for key in src:gmatch('[^%w_%.]' .. alias .. '%.([%a_][%w_]*)') do checkKey(section, key) end
    end
end
if checkedKeys < 100 then fail('trop peu de clés de config trouvées (%d) : motif cassé ?', checkedKeys) end

-------------------------------------------------------------------------------
-- 2. Events réseau serveur : garde ready + limite avant tout travail
-------------------------------------------------------------------------------
local events = 0
for _, path in ipairs(list("find ./server -name '*.lua' | sort")) do
    local src = read(path)
    for name, body in src:gmatch("RegisterNetEvent%('(qbx_persistence:server:[%w:]+)',%s*function%b()(.-)\nend%)") do
        events = events + 1
        local head = body:sub(1, 900)
        if not head:find('Store%.ready') then fail('%s : %s sans garde Store.ready', path, name) end
        if not (head:find('Security%.allow') or head:find('pendingFor')) then
            fail('%s : %s sans rate limit (Security.allow)', path, name)
        end
        local readyAt = head:find('Store%.ready')
        local workAt = head:find('Security%.resolve') or head:find('Persist%.') or head:find('Snapshots%.submit')
        if readyAt and workAt and workAt < readyAt then fail('%s : %s travaille avant la garde ready', path, name) end
    end
end
if events ~= 3 then fail('3 events réseau serveur attendus, %d trouvés (nouvel event ? l\'ajouter ici)', events) end

-------------------------------------------------------------------------------
-- 3. Motifs interdits dans le code de la ressource
-------------------------------------------------------------------------------
local forbidden = {
    { 'loadstring%s*%(', 'code dynamique' },
    { '[^%w_%.:]load%s*%(%s*[^l%)]', 'code dynamique (load)' },
    { 'os%.execute', 'shell' },
    { 'io%.popen', 'shell' },
    { 'io%.open', 'fichier local (utiliser LoadResourceFile)' },
    { 'TriggerClientEvent%([^,]+,%s*%-1', 'diffusion à TOUS les clients' },
    { 'TriggerLatentClientEvent%([^,]+,%s*%-1', 'diffusion à TOUS les clients' },
    { 'preferNew', 'option retirée (remplacement d\'un véhicule en jeu)' },
    { 'ExecuteCommand', 'commande console' },
}
for _, path in ipairs(list("find ./server ./client ./bridge ./shared ./config -name '*.lua' | sort")) do
    local src = stripComments(read(path))
    for _, rule in ipairs(forbidden) do
        if src:find(rule[1]) then fail('%s : motif interdit — %s', path, rule[2]) end
    end
end

print(('%d clés de config vérifiées, %d events réseau contrôlés'):format(checkedKeys, events))
if failures > 0 then
    print(('%d échec(s)'):format(failures))
    os.exit(1)
end
print('contrôles statiques OK')
