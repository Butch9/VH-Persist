--[[
    Tests de scénario CÔTÉ CLIENT sur runtime simulé : lua5.4 tools/client_test.lua
    Exerce client/*.lua : application des props, déformation, validation de
    position, snapshots (sortie, moteur, dégâts, demande serveur), auto-persistance,
    menus ox_lib, overlay de debug ; et la compatibilité du format de déformation
    client avec le validateur serveur.
    Ce n'est pas GTA : les natifs sont simulés de façon simple et déterministe.
    luacheck: ignore
]]
local R = require 'tools.sim.client_runtime'
local ME, ped, setCache = R.ME, R.ped, R.setCache
local lastServerEvent, countServerEvents = R.lastServerEvent, R.countServerEvents

local config = require 'config.shared'
config.Debug = false

local passed, failed = 0, 0
local function check(name, cond, extra)
    if cond then passed = passed + 1
    else failed = failed + 1 print('ÉCHEC : ' .. name .. (extra and (' — ' .. tostring(extra)) or '')) end
end


-------------------------------------------------------------------------------
require 'client.main'
local L = require 'shared.locale'
local Deform = require 'client.deformation'
local Security = require 'server.security' -- validateur serveur (compatibilité de format)

check('chargement : modules client sans erreur', R.clientNet['bluff-persist:client:apply'] ~= nil)
check('locales : FR chargé', L('my_vehicles_title') == 'Mes véhicules', L('my_vehicles_title'))
-- Config envoyée aux clients : aucun réglage serveur (seuils de sécurité, exclusions, SQL…)
-- (fichier relu à part : ce processus charge aussi la config serveur pour d'autres tests)
local sharedFile = dofile('config/shared.lua')
for _, section in ipairs({ 'Security', 'Exclusions', 'Policies', 'Garage', 'Database', 'Permissions', 'AntiDupe', 'Logs', 'LoadTest' }) do
    check('config client sans section serveur ' .. section, sharedFile[section] == nil)
end
check('config client sans commandes staff', sharedFile.Commands.persist == nil and sharedFile.Commands.admin == nil)
check('config client sans seuils de streaming', sharedFile.Streaming.spawnRadius == nil and sharedFile.Save.flushInterval == nil)
local manifest = io.open('fxmanifest.lua'):read('a')
check('fxmanifest : config partagée envoyée, config serveur non', manifest:find("'config/shared.lua'", 1, true)
    and not manifest:find("'config/server.lua'", 1, true) and not manifest:find("'config/*", 1, true))
check('commande joueur enregistrée', R.commands[config.Commands.myVehicles] ~= nil)
check('export client IsPersistent', R.myExports.IsPersistent ~= nil)

local newVehicle = R.newVehicle

-------------------------------------------------------------------------------
-- 1. Application des props (+ carburant + ack)
-------------------------------------------------------------------------------
local veh, e = newVehicle('APPLY001')
e.state.persistentId = 11
local U = require 'shared.utils'
local stored = U.canonicalJson({ p = { plate = 'APPLY001', model = e.model, color1 = 7, fuelLevel = 42.5 }, x = { mileage = 10 } })
R.serverSends('bluff-persist:client:apply', e.netId, 1234, stored, nil, 0)
R.advance(500)
check('apply : setVehicleProperties appelé avec les props', #R.setProps == 1 and R.setProps[1].props.color1 == 7)
check('apply : carburant appliqué', e.fuel == 42.5, e.fuel)
local ack = lastServerEvent('bluff-persist:server:applied')
check('apply : acquittement avec le jeton', ack and ack.args[1] == e.netId and ack.args[2] == 1234 and ack.args[3] == nil)
check('apply : posé au sol', e.grounded == true)

-- non propriétaire : ignore
local acks = countServerEvents('bluff-persist:server:applied')
local veh2, e2 = newVehicle('APPLY002')
e2.clientOwner = 2
R.serverSends('bluff-persist:client:apply', e2.netId, 99, stored, nil, 0)
R.advance(500)
check('apply : ignoré si non propriétaire réseau', countServerEvents('bluff-persist:server:applied') == acks)

-- props corrompues : pas de plantage, ack quand même (véhicule utilisable)
R.serverSends('bluff-persist:client:apply', e.netId, 55, '{corrompu', nil, 0)
R.advance(500)
check('apply : JSON corrompu toléré', lastServerEvent('bluff-persist:server:applied').args[2] == 55)

-------------------------------------------------------------------------------
-- 2. Validation de position
-------------------------------------------------------------------------------
local veh3, e3 = newVehicle('UNDER001', 100.0, 100.0, -60.0)
R.groundAt = function(x, y, z) if z > 0 then return true, 30.0 end return false, 0.0 end
R.serverSends('bluff-persist:client:apply', e3.netId, 7, stored, nil, 0)
R.advance(500)
local corr = lastServerEvent('bluff-persist:server:applied').args[3]
check('position : sous la map → correction vers la route', corr and math.abs(corr.x - 115.0) < 0.01 and corr.z > 0, corr and corr.x)

local veh4, e4 = newVehicle('WATER001', 200.0, 200.0, 0.0)
R.groundAt = function() return true, -20.0 end
R.waterAt = function() return true, 2.0 end
R.serverSends('bluff-persist:client:apply', e4.netId, 8, stored, nil, 0)
R.advance(500)
corr = lastServerEvent('bluff-persist:server:applied').args[3]
check('position : dans l\'eau → correction', corr ~= nil)

local veh5, e5 = newVehicle('BRIDGE01', 300.0, 300.0, 80.0)
R.groundAt = function() return true, 10.0 end -- sol 70 m plus bas : pont / étage
R.waterAt = function() return false, 0.0 end
R.serverSends('bluff-persist:client:apply', e5.netId, 9, stored, nil, 0)
R.advance(500)
check('position : pont / étage conservé', lastServerEvent('bluff-persist:server:applied').args[3] == nil)
R.groundAt = function() return true, 30.0 end

-------------------------------------------------------------------------------
-- 3. Déformation : échantillonnage, compatibilité serveur, réapplication
-------------------------------------------------------------------------------
local vd, ed = newVehicle('DEFORM01')
check('déformation : carrosserie intacte → false', Deform.sample(vd) == false)
ed.body = 700.0
ed.deform = {}
-- enfonce l'avant : quelques points de la grille
local pts = {}
do
    local g = config.Deformation.grid
    local sampleKeys = {}
    local min, max = GetModelDimensions()
    -- on réutilise l'échantillonneur pour connaître les clés de points : 1er passage à vide
    local orig = GetVehicleDeformationAtPos
    GetVehicleDeformationAtPos = function(h, x, y, z)
        sampleKeys[#sampleKeys + 1] = ('%.3f:%.3f:%.3f'):format(x, y, z)
        return vector3(0, 0, 0)
    end
    Deform.sample(vd)
    GetVehicleDeformationAtPos = orig
    pts = sampleKeys
end
check('déformation : nombre de points = surface de la grille', #pts == 90, #pts)
ed.deform[pts[5]] = 0.31
ed.deform[pts[40]] = 0.12
ed.deform[pts[41]] = 0.01 -- sous le seuil : ignoré
local sampled = Deform.sample(vd)
check('déformation : format compact', sampled == '5,7,3|5:0.31:0:0;40:0.12:0:0', sampled)
check('déformation : acceptée par le validateur serveur', Security.sanitizeDeform(sampled) == sampled)

local vr, er = newVehicle('DEFORM02')
-- véhicule gelé par le serveur jusqu'à l'acquittement, choc pris en compte depuis l'extérieur
er.frozen = true
R.damageScale = config.Deformation.positionScale
local damageBefore = #R.damageCalls
local stored2 = U.canonicalJson({ p = { plate = 'DEFORM02', model = er.model, bodyHealth = 650.0, engineHealth = 900.0 } })
R.serverSends('bluff-persist:client:apply', er.netId, 10, stored2, sampled, 0)
R.advance(2000)
check('déformation : SetVehicleDamage appelé', #R.damageCalls > damageBefore)
check('déformation : cible atteinte (≥ tolérance)', (er.deform[pts[5]] or 0) >= 0.31 * config.Deformation.tolerance
    and (er.deform[pts[40]] or 0) >= 0.12 * config.Deformation.tolerance, er.deform[pts[5]])
check('déformation : passes bornées', #R.damageCalls - damageBefore <= 2 * config.Deformation.maxPasses)
check('déformation : véhicule dégelé après application (pas de gel staff)', er.frozen == false)
local last = R.setProps[#R.setProps].props
check('déformation : santés ré-appliquées après', last.bodyHealth == 650.0 and last.engineHealth == 900.0)

-- choc à grand rayon : il enfonce aussi les autres points (comme en jeu) → peu de chocs, pas un par point
do
    local vw, ew = newVehicle('DEFORM03')
    local origDmg = SetVehicleDamage
    local hits = 0
    SetVehicleDamage = function(h, x, y, z, dmg)
        hits = hits + 1
        local ent = R.entities[h]
        ent.deform = ent.deform or {}
        for _, k in ipairs({ pts[5], pts[40] }) do ent.deform[k] = (ent.deform[k] or 0.0) + dmg / 400.0 end
    end
    R.serverSends('bluff-persist:client:apply', ew.netId, 11,
        U.canonicalJson({ p = { plate = 'DEFORM03', model = ew.model } }), sampled, 0)
    R.advance(3000)
    SetVehicleDamage = origDmg
    check('déformation : un choc à la fois, pas un par point', hits >= 1 and hits <= 3, hits)
    check('déformation : pas d\'écrasement (point 40 ≤ 3 × sa cible)', (ew.deform[pts[40]] or 0) <= 0.12 * 3, ew.deform[pts[40]])
end

-- moteur restauré après dégel, maintenu allumé ; gel staff conservé
do
    local vm, em = newVehicle('ENGINE01')
    em.frozen = true
    R.serverSends('bluff-persist:client:apply', em.netId, 20,
        U.canonicalJson({ p = { plate = 'ENGINE01', model = em.model } }), nil, U.FLAGS.ENGINE)
    R.advance(300)
    check('moteur : rallumé au respawn (flag ENGINE)', em.engineOn == true)
    check('moteur : maintenu allumé sans conducteur', em.keepEngine == true)
    check('gel : véhicule dégelé après application', em.frozen == false)
    em.engineOn = false -- coupé par le jeu juste après l'apparition
    R.advance(600)
    check('moteur : rallumé s\'il est coupé juste après', em.engineOn == true)
    em.engineOn = false
    em.driver = 1 -- un conducteur prend le volant : il décide
    R.advance(1000)
    check('moteur : plus touché une fois un conducteur au volant', em.engineOn == false)
    em.driver = nil

    local vf, ef = newVehicle('FROZEN01')
    ef.frozen = true
    ef.state['qbxp:frozen'] = true
    R.serverSends('bluff-persist:client:apply', ef.netId, 21,
        U.canonicalJson({ p = { plate = 'FROZEN01', model = ef.model } }), sampled, 0)
    R.advance(2000)
    check('gel staff : véhicule toujours gelé après application', ef.frozen == true)
end

-------------------------------------------------------------------------------
-- 4. Snapshots : sortie, moteur coupé, dégâts, demande serveur
-------------------------------------------------------------------------------
local vs, es = newVehicle('SNAP0001')
es.state.persistentId = 21
es.engineOn = true
setCache('vehicle', vs)
setCache('seat', -1)
R.advance(1500)
es.engineOn = false
R.advance(1500)
local snap = lastServerEvent('bluff-persist:server:snapshot')
check('snapshot : moteur coupé', snap and snap.args[2] == 'engine' and snap.args[1] == es.netId)
check('snapshot : contenu (props, extra, déformation)', snap and snap.args[3].props.plate == 'SNAP0001'
    and snap.args[3].extra.engineOn == false and snap.args[3].deform == false)
setCache('seat', false)
setCache('vehicle', false)
R.advance(200)
snap = lastServerEvent('bluff-persist:server:snapshot')
check('snapshot : sortie du conducteur', snap and snap.args[2] == 'exit')
local engineSnaps = countServerEvents('bluff-persist:server:snapshot')
es.engineOn = true
R.advance(3000)
es.engineOn = false
R.advance(3000)
check('snapshot : plus de surveillance moteur hors du véhicule', countServerEvents('bluff-persist:server:snapshot') == engineSnaps)

-- passager : pas de snapshot à la sortie
setCache('vehicle', vs)
setCache('seat', 0)
setCache('seat', false)
setCache('vehicle', false)
R.advance(200)
check('snapshot : rien pour un passager', countServerEvents('bluff-persist:server:snapshot') == engineSnaps)

-- dégâts : rafale → un seul snapshot
local before = countServerEvents('bluff-persist:server:snapshot')
for _ = 1, 6 do TriggerEvent('gameEventTriggered', 'CEventNetworkEntityDamage', { vs, ped.handle }) end
R.advance(config.Save.damageDebounce + 500)
check('dégâts : anti-rebond (1 snapshot)', countServerEvents('bluff-persist:server:snapshot') == before + 1)
check('dégâts : raison damage', lastServerEvent('bluff-persist:server:snapshot').args[2] == 'damage')
-- autre événement de jeu ignoré
TriggerEvent('gameEventTriggered', 'CEventNetworkPlayerEnteredVehicle', { vs })
R.advance(config.Save.damageDebounce + 500)
check('dégâts : autres événements ignorés', countServerEvents('bluff-persist:server:snapshot') == before + 1)

-- dégâts pendant la réapplication de la déformation : ignorés
local vq, eq = newVehicle('SUPPR001')
eq.state.persistentId = 31
local origDamage = SetVehicleDamage
SetVehicleDamage = function(h, ...)
    origDamage(h, ...)
    TriggerEvent('gameEventTriggered', 'CEventNetworkEntityDamage', { h, 0 })
end
local b2 = countServerEvents('bluff-persist:server:snapshot')
R.serverSends('bluff-persist:client:apply', eq.netId, 12, U.canonicalJson({ p = { plate = 'SUPPR001' } }), sampled, 0)
R.advance(config.Save.damageDebounce + 1500)
SetVehicleDamage = origDamage
check('dégâts : ignorés pendant/juste après la réapplication', countServerEvents('bluff-persist:server:snapshot') == b2)

-- demande serveur
R.serverSends('bluff-persist:client:requestSnapshot', es.netId, 777)
R.advance(200)
snap = lastServerEvent('bluff-persist:server:snapshot')
check('snapshot : réponse à une demande (reqId)', snap.args[2] == 'request' and snap.args[4] == 777)
es.clientOwner = 2
local b3 = countServerEvents('bluff-persist:server:snapshot')
R.serverSends('bluff-persist:client:requestSnapshot', es.netId, 778)
R.advance(200)
check('snapshot : demande ignorée si non propriétaire', countServerEvents('bluff-persist:server:snapshot') == b3)

-- véhicule non persistant : candidat à l'auto-persistance
local vc, ec = newVehicle('CAND0001')
setCache('vehicle', vc)
setCache('seat', -1)
setCache('seat', false)
setCache('vehicle', false)
R.advance(200)
local cand = lastServerEvent('bluff-persist:server:candidate')
check('auto-persistance : candidat envoyé', cand and cand.args[1] == ec.netId)

-------------------------------------------------------------------------------
-- 5. Invincibilité (statebag)
-------------------------------------------------------------------------------
R.stateHandlers['qbxp:inv'](('entity:%d'):format(vs), 'qbxp:inv', true)
R.advance(100)
check('statebag qbxp:inv appliquée', es.invincible == true)

-------------------------------------------------------------------------------
-- 6. Menus
-------------------------------------------------------------------------------
R.cbResponses['bluff-persist:server:getMyVehicles'] = function()
    return {
        { id = 1, plate = 'FAR00001', model = 'sultan', x = 500.0, y = 0.0, z = 30.0, state = 'data' },
        { id = 2, plate = 'NEAR0001', model = 'sultan', x = 10.0, y = 0.0, z = 30.0, state = 'live', destroyed = false },
    }
end
R.commands[config.Commands.myVehicles]()
R.advance(100)
local ctx = R.contexts.qbxp_my_vehicles
check('menu joueur : affiché', R.shown == 'qbxp_my_vehicles' and ctx and #ctx.options == 2)
check('menu joueur : trié par distance', ctx.options[1].title:find('NEAR0001', 1, true) ~= nil)
check('menu joueur : libellé du modèle', ctx.options[1].title:find('Sultan RS', 1, true) ~= nil)
ctx.options[2].onSelect()
check('menu joueur : point GPS', R.waypoints[#R.waypoints][1] == 500.0)
R.cbResponses['bluff-persist:server:getMyVehicles'] = function() return {} end
R.commands[config.Commands.myVehicles]()
R.advance(100)
check('menu joueur : liste vide → notification', R.notifs[#R.notifs].description == L('my_vehicles_empty'))

-- panneau staff
local actionsCalled = {}
R.cbResponses['bluff-persist:server:admin:list'] = function(ring)
    return { chunkX = 0, chunkY = 0, bucket = 0, total = 1, vehicles = {
        { id = 5, plate = 'ADM00001', model = 'sultan', x = 1.0, y = 1.0, z = 30.0, state = 'live', dist = 3.0, frozen = false, locked = true, staff = true },
    } }
end
R.cbResponses['bluff-persist:server:admin:action'] = function(id, action) actionsCalled[#actionsCalled + 1] = action return true end
R.serverSends('bluff-persist:client:openAdmin')
R.advance(100)
local adm = R.contexts.qbxp_admin
check('panneau : liste affichée', R.shown == 'qbxp_admin' and #adm.options == 3)
adm.options[3].onSelect()
local vm = R.contexts.qbxp_admin_vehicle
check('panneau : sous-menu véhicule', R.shown == 'qbxp_admin_vehicle' and #vm.options == 8)
for _, opt in ipairs(vm.options) do if opt.onSelect then opt.onSelect() end end
R.advance(100)
local joined = table.concat(actionsCalled, ',')
check('panneau : toutes les actions appelées', joined == 'tp,freeze,lock,impound,unpersist,delete', joined)

-- spawn staff
local spawnReq
R.cbResponses['bluff-persist:server:admin:spawn'] = function(opts) spawnReq = opts return true, 42, 9 end
R.nextInput = { 'Buzzard', 'auto', true, false, true, false }
R.serverSends('bluff-persist:client:openSpawn')
R.advance(100)
check('spawn : type détecté (hélico) et options', spawnReq and spawnReq.model == 'buzzard' and spawnReq.vtype == 'heli'
    and spawnReq.persistent == true and spawnReq.frozen == true and spawnReq.locked == false)
spawnReq = nil
R.nextInput = { 'nimportequoi', 'auto', true, false, false, false }
R.serverSends('bluff-persist:client:openSpawn')
R.advance(100)
check('spawn : modèle inconnu bloqué côté client', spawnReq == nil and R.notifs[#R.notifs].type == 'error')
R.nextInput = nil
R.serverSends('bluff-persist:client:openSpawn')
R.advance(100)
check('spawn : dialogue annulé', spawnReq == nil)

-------------------------------------------------------------------------------
-- 7. Overlay de debug
-------------------------------------------------------------------------------
R.serverSends('bluff-persist:client:debugToggle', true)
R.serverSends('bluff-persist:client:debugData', { chunkX = 0, chunkY = 0, bucket = 0, chunkCount = 3, records = 3,
    live = 1, queue = 0, dirty = 0, vehicles = { { 1, 5.0, 5.0, 30.0, 'live', 'ABC', 0, 0 }, { 2, 900.0, 900.0, 30.0, 'data', 'FAR', 0, 0 } } })
R.advance(100)
local drawsOn = R.draws
check('overlay : dessine quand actif', drawsOn > 0)
R.serverSends('bluff-persist:client:debugToggle', false)
R.advance(100)
local drawsOff = R.draws
R.advance(500)
check('overlay : plus rien quand désactivé (pas de boucle Wait(0))', R.draws == drawsOff)

-- profiling
R.serverSends('bluff-persist:client:profile', { 'ligne 1', 'ligne 2' })
R.advance(100)
check('profiling : notification staff', R.notifs[#R.notifs].description == 'ligne 1\nligne 2')

-- notifications : bandeau bluff-ui quand la ressource tourne (format converti), sinon ox_lib
do
    local Bridge = require 'bridge.client'
    local received
    R.exports['bluff-ui'] = { notifier = function(data) received = data end }
    R.resourceStates['bluff-ui'] = 'started'
    local notifsBefore = #R.notifs
    Bridge.notify.send({ title = 'Titre', description = 'Message', type = 'error', duration = 7000 })
    check('notify bluff-ui : export notifier appelé', received ~= nil)
    check('notify bluff-ui : format converti', received and received.type == 'erreur' and received.titre == 'Titre'
        and received.message == 'Message' and received.duree == 7000)
    check('notify bluff-ui : pas de notification ox_lib', #R.notifs == notifsBefore)
    Bridge.notify.send({ description = 'x', type = 'inconnu' })
    check('notify bluff-ui : type inconnu → info', received.type == 'info')
    R.resourceStates['bluff-ui'] = nil
    R.exports['bluff-ui'] = nil
    Bridge.notify.send({ description = 'repli', type = 'success' })
    check('notify bluff-ui arrêtée : repli ox_lib', R.notifs[#R.notifs].description == 'repli')
end

-------------------------------------------------------------------------------
-- 8. Aucun thread client permanent au repos
-------------------------------------------------------------------------------
setCache('vehicle', false)
setCache('seat', false)
R.advance(5000)
check('repos : aucun thread client actif', #R.threads == 0, #R.threads)

-------------------------------------------------------------------------------
-- 9. Environnement client réel : pas de bibliothèque `os`
--    (le Lua client de FiveM ne la fournit pas ; un accès plantait au chargement)
-------------------------------------------------------------------------------
do
    local savedOs = os
    local reloaded = {}
    for name in pairs(package.loaded) do
        if name:match('^shared%.') or name:match('^client%.') or name:match('^bridge%.')
            or name == 'config.shared' then
            reloaded[#reloaded + 1] = name
        end
    end
    for _, name in ipairs(reloaded) do package.loaded[name] = nil end
    os = nil
    local ok, err = pcall(require, 'client.main')
    local U2 = ok and require 'shared.utils'
    local okNow, now = false, nil
    if U2 then okNow, now = pcall(U2.nowMs) end
    os = savedOs
    check('client sans os : chargement des modules', ok, err)
    check('client sans os : U.nowMs repli sur GetGameTimer', okNow and now == GetGameTimer(), now)
end

print(('%d tests client OK, %d échec(s)'):format(passed, failed))
os.exit(failed == 0 and 0 or 1)
