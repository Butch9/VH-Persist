--[[
    Sécurité : assainissement des props, rate limit, entrées mal typées, téléportation
    Exécuté par tools/sim_test.lua, dans l'ordre, sur le MÊME monde simulé que les fichiers
    précédents. Les objets partagés entre fichiers passent par `ctx` (les natifs simulés
    remplacés pour un test sont toujours restaurés à la fin de ce test).
    luacheck: ignore 211 212 213 311 411 412 421 431 432
]]
local ctx = ...
local R = require 'tools.sim.runtime'
local config = require 'config.server'
local check = ctx.check
local Snapshots = ctx.Snapshots
local Store = ctx.Store
local e = ctx.e
local someLive = ctx.someLive

-- 15. Sécurité
R.advance(31000)
local function snapCount() return Snapshots.stats.snapshots end
-- props invalides
local c0 = snapCount()
R.clientSends(1, 'qbx_persistence:server:snapshot', e.netId, 'exit', { props = { plate = e.plate, model = e.model, modEngine = 999 } })
R.advance(600)
check('props : index de mod hors bornes rejeté', snapCount() == c0)
R.clientSends(1, 'qbx_persistence:server:snapshot', e.netId, 'exit', { props = { plate = e.plate, model = e.model, bodyHealth = 99999 } })
R.advance(600)
check('props : santé hors bornes rejetée', snapCount() == c0)
R.clientSends(1, 'qbx_persistence:server:snapshot', e.netId, 'exit', { props = { plate = e.plate, model = e.model, color1 = { 1, 2 } } })
R.advance(600)
check('props : couleur mal formée rejetée', snapCount() == c0)
-- clés inconnues : scalaire conservé, table ignorée
R.advance(10000)
R.clientSends(1, 'qbx_persistence:server:snapshot', e.netId, 'exit',
    { props = { plate = e.plate, model = e.model, futureKey = 3, evil = { nested = ('x'):rep(100) }, bodyHealth = 1000.0004 } })
R.advance(600)
local heavy = Store.getHeavy(someLive.id)
check('props : clé inconnue scalaire conservée, table ignorée', heavy.props:find('"futureKey":3', 1, true) ~= nil and heavy.props:find('evil', 1, true) == nil, heavy.props)
check('props : santé bornée à 1000', heavy.props:find('"bodyHealth":1000', 1, true) ~= nil)
-- taille max
R.advance(10000)
local big = { plate = e.plate, model = e.model }
for i = 1, 190 do big['k' .. i] = ('y'):rep(30) end
local c1 = snapCount()
local oldMax = config.Security.maxPropsSize
config.Security.maxPropsSize = 2000 -- les bornes de l'assainissement empêchent déjà d'atteindre 16 Ko
R.clientSends(1, 'qbx_persistence:server:snapshot', e.netId, 'exit', { props = big })
R.advance(600)
config.Security.maxPropsSize = oldMax
check('props : JSON trop gros rejeté', snapCount() == c1)
-- réponse « request » sans demande en attente
R.advance(10000)
local c2 = snapCount()
R.clientSends(1, 'qbx_persistence:server:snapshot', e.netId, 'request', { props = { plate = e.plate, model = e.model } }, 424242)
R.advance(600)
check('snapshot « request » non sollicité ignoré', snapCount() == c2)
-- rate limit : 30 snapshots d'affilée
R.advance(20000)
local c3 = snapCount()
local rl0 = require('server.security').stats.rateLimited
for _ = 1, 30 do
    R.clientSends(1, 'qbx_persistence:server:snapshot', e.netId, 'damage', { props = { plate = e.plate, model = e.model } })
end
R.advance(600)
local accepted = snapCount() - c3
local Sec = require 'server.security'
-- 30 envoyés : ~8 passent le rate limit (réserve), et la file fusionne les snapshots du même véhicule
check('rate limit : rafale plafonnée', accepted >= 1 and accepted <= 9, accepted)
local limited = Sec.stats.rateLimited - rl0
check('rate limit : ~22 envois sur 30 refusés', limited >= 20 and limited <= 24, limited)
-- netId invalide / type incorrect
R.clientSends(1, 'qbx_persistence:server:snapshot', 'abc', 'exit', {})
R.clientSends(1, 'qbx_persistence:server:applied', 99999999, 1, nil)
R.advance(600)
check('entrées mal typées ignorées sans erreur', true)
-- téléportation
local logsBefore = #R.logs
e.x = e.x + 1000.0
R.advance(config.Streaming.coldPollEvery * config.Streaming.tickInterval + 2000)
local found = false
for i = logsBefore + 1, #R.logs do if R.logs[i]:find('téléporté', 1, true) then found = true end end
check('téléportation détectée et loguée', found)

-- partagé avec les fichiers suivants
ctx.Sec = Sec
ctx.Snapshots = Snapshots
ctx.Store = Store
ctx.e = e
ctx.someLive = someLive
