--[[
    Adaptateur garage : qbx_garages / qbx_vehicles (table player_vehicles).
    On lit/écrit directement la table, avec des noms de table/colonnes issus
    de Config.Garage (validés ci-dessous) : signatures d'exports variables
    d'une version à l'autre, le SQL est plus prévisible. À VÉRIFIER à l'installation.

    Interface :
      lookupByPlate(plate)          -> { vehicleId, citizenid, state, model } | false
      getState(vehicleId)           -> state|nil (nil = véhicule supprimé), citizenid
      getStatesForPersisted()       -> { [vehicleId] = { state, citizenid } }
      setState(vehicleId, state, opts)  opts = { garage = string?, depotPrice = number? }
      plateExists(plate)            -> boolean
      originOf(entity)              -> vehicleId|nil : id posé par le garage sur l'entité qu'il a créée
    state ∈ 'out' | 'garaged' | 'impounded' | 'unknown'
]]
local config = require 'config.server'

local g = config.Garage
local c = g.columns

local function ident(name)
    assert(type(name) == 'string' and name:match('^[%w_]+$'), ('identifiant SQL invalide dans Config.Garage : %s'):format(tostring(name)))
    return '`' .. name .. '`'
end

local T = ident(g.table)
local C = {}
for k, v in pairs(c) do C[k] = ident(v) end

local Q = {
    byPlate = ('SELECT %s AS id, %s AS citizenid, %s AS state, %s AS model FROM %s WHERE %s = ? LIMIT 1')
        :format(C.id, C.citizenid, C.state, C.model, T, C.plate),
    byId = ('SELECT %s AS state, %s AS citizenid FROM %s WHERE %s = ? LIMIT 1')
        :format(C.state, C.citizenid, T, C.id),
    statesForPersisted = ('SELECT pv.%s AS id, pv.%s AS state, pv.%s AS citizenid FROM %s pv INNER JOIN persist_vehicles p ON p.vehicle_id = pv.%s')
        :format(C.id, C.state, C.citizenid, T, C.id),
    setState = ('UPDATE %s SET %s = ? WHERE %s = ?'):format(T, C.state, C.id),
    setStateGarage = ('UPDATE %s SET %s = ?, %s = ?, %s = ? WHERE %s = ?')
        :format(T, C.state, C.garage, C.depotPrice, C.id),
    plateExists = ('SELECT 1 AS found FROM %s WHERE %s = ? LIMIT 1'):format(T, C.plate),
}

local stateNames = {}
for name, value in pairs(g.states) do stateNames[value] = name end

local function stateName(value)
    return stateNames[tonumber(value)] or 'unknown'
end

local M = {}

function M.lookupByPlate(plate)
    local row = MySQL.single.await(Q.byPlate, { plate })
    if not row then return false end
    return {
        vehicleId = row.id,
        citizenid = row.citizenid,
        state = stateName(row.state),
        model = row.model,
    }
end

function M.getState(vehicleId)
    local row = MySQL.single.await(Q.byId, { vehicleId })
    if not row then return nil end
    return stateName(row.state), row.citizenid
end

function M.getStatesForPersisted()
    local rows = MySQL.query.await(Q.statesForPersisted) or {}
    local out = {}
    for i = 1, #rows do
        local r = rows[i]
        out[r.id] = { state = stateName(r.state), citizenid = r.citizenid }
    end
    return out
end

function M.setState(vehicleId, state, opts)
    local value = g.states[state]
    if value == nil then return false end
    if opts and (opts.garage or opts.depotPrice) then
        return MySQL.update.await(Q.setStateGarage, {
            value, opts.garage or g.impoundGarage, opts.depotPrice or 0, vehicleId,
        }) ~= nil
    end
    return MySQL.update.await(Q.setState, { value, vehicleId }) ~= nil
end

--- Preuve d'origine : qbx_garages crée le véhicule côté serveur et pose la statebag
--- NON répliquée `vehicleid` (invisible pour les clients). Un clone créé par un client
--- ne la porte pas. À VÉRIFIER si qbx_garages est mis à jour (server/spawn-vehicle.lua).
function M.originOf(entity)
    local id = Entity(entity).state.vehicleid
    return math.tointeger(id)
end

function M.plateExists(plate)
    return MySQL.single.await(Q.plateExists, { plate }) ~= nil
end

M.enabled = true

return M
