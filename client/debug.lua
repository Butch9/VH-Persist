--[[
    Overlay de debug staff (/pdebug) : bordures du chunk courant, véhicules
    persistés avec leur état (en jeu / en données / file…), compteurs globaux.
    Boucle Wait(0) UNIQUEMENT quand l'overlay est activé.
]]
local config = require 'config.shared'
local U = require 'shared.utils'
local L = require 'shared.locale'
local Bridge = require 'bridge.client'

local enabled = false
local data = nil
local chunkSize = config.Chunks.size
local drawDist2 = config.Admin.debugDrawDistance ^ 2

local stateColors = {
    live = { 74, 222, 128 }, applying = { 250, 204, 21 }, spawning = { 250, 204, 21 },
    queued = { 96, 165, 250 }, despawning = { 248, 113, 113 }, hold = { 248, 113, 113 },
    data = { 160, 160, 160 },
}

local function drawText2D(x, y, text, scale)
    SetTextFont(4)
    SetTextScale(scale or 0.35, scale or 0.35)
    SetTextColour(255, 255, 255, 230)
    SetTextOutline()
    BeginTextCommandDisplayText('STRING')
    AddTextComponentSubstringPlayerName(text)
    EndTextCommandDisplayText(x, y)
end

local function drawText3D(x, y, z, text, rgb)
    local onScreen, sx, sy = World3dToScreen2d(x, y, z)
    if not onScreen then return end
    SetTextFont(4)
    SetTextScale(0.28, 0.28)
    SetTextColour(rgb[1], rgb[2], rgb[3], 230)
    SetTextCentre(true)
    SetTextOutline()
    BeginTextCommandDisplayText('STRING')
    AddTextComponentSubstringPlayerName(text)
    EndTextCommandDisplayText(sx, sy)
end

local function drawChunkBorders(px, py, pz)
    local cx, cy = U.chunkOf(px, py)
    local x0, y0 = cx * chunkSize, cy * chunkSize
    local x1, y1 = x0 + chunkSize, y0 + chunkSize
    local z0, z1 = pz - 5.0, pz + 25.0
    local r, g, b, a = 96, 165, 250, 200
    -- arêtes verticales aux 4 coins
    DrawLine(x0, y0, z0, x0, y0, z1, r, g, b, a)
    DrawLine(x1, y0, z0, x1, y0, z1, r, g, b, a)
    DrawLine(x0, y1, z0, x0, y1, z1, r, g, b, a)
    DrawLine(x1, y1, z0, x1, y1, z1, r, g, b, a)
    -- contour au niveau du joueur
    DrawLine(x0, y0, pz, x1, y0, pz, r, g, b, a)
    DrawLine(x1, y0, pz, x1, y1, pz, r, g, b, a)
    DrawLine(x1, y1, pz, x0, y1, pz, r, g, b, a)
    DrawLine(x0, y1, pz, x0, y0, pz, r, g, b, a)
end

local function loop()
    while enabled do
        local p = GetEntityCoords(cache.ped)
        drawChunkBorders(p.x, p.y, p.z)
        if data then
            drawText2D(0.015, 0.30, L('debug_hud', data.chunkX, data.chunkY, data.bucket, data.chunkCount,
                data.records, data.live, data.queue, data.dirty))
            local list = data.vehicles
            for i = 1, #list do
                local v = list[i]
                if U.dist2(p.x, p.y, v[2], v[3]) <= drawDist2 then
                    local state = v[5]
                    drawText3D(v[2], v[3], v[4] + 1.2, ('#%d %s [%s]'):format(v[1], v[6], state), stateColors[state] or stateColors.data)
                end
            end
        end
        Wait(0)
    end
end

RegisterNetEvent('bluff-persist:client:debugToggle', function(on)
    enabled = on == true
    data = nil
    Bridge.notify.send({ title = 'bluff-persist', description = enabled and L('debug_on') or L('debug_off'), type = 'inform' })
    if enabled then CreateThread(loop) end
end)

RegisterNetEvent('bluff-persist:client:debugData', function(payload)
    if enabled and type(payload) == 'table' then data = payload end
end)

return true
