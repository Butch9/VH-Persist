--[[
    Streamer (version noyau, phase 2) : spawn/despawn naïf par distance.
    Remplacé en phase 3 par le streaming par chunks.
]]
local config = require 'config'
local U = require 'shared.utils'
local Store = require 'server.store'
local Spawner = require 'server.spawner'

local cfg = config.Streaming
local Streamer = {}

local function playerPositions()
    local list = {}
    for _, id in ipairs(GetPlayers()) do
        local src = tonumber(id)
        local ped = GetPlayerPed(src)
        if ped and ped ~= 0 then
            local c = GetEntityCoords(ped)
            list[#list + 1] = { src = src, x = c.x, y = c.y, bucket = GetPlayerRoutingBucket(src) }
        end
    end
    return list
end

local function minDist2(players, rec)
    local best = math.huge
    for i = 1, #players do
        local p = players[i]
        if p.bucket == rec.bucket then
            local d = U.dist2(p.x, p.y, rec.x, rec.y)
            if d < best then best = d end
        end
    end
    return best
end

function Streamer.start()
    local spawnR2, despawnR2 = cfg.spawnRadius ^ 2, cfg.despawnRadius ^ 2
    CreateThread(function()
        while true do
            Wait(cfg.tickInterval)
            local players = playerPositions()
            local now = GetGameTimer()
            local budget = cfg.spawnBudget
            for _, rec in pairs(Store.records) do
                if rec.spawnState == 'data' and budget > 0 and (not rec.retryAt or rec.retryAt <= now)
                    and Store.liveCount < cfg.maxSpawned and minDist2(players, rec) <= spawnR2 then
                    budget = budget - 1
                    rec.spawnState = 'queued'
                    CreateThread(function() Spawner.spawn(rec) end)
                elseif rec.spawnState == 'live' and rec.entity then
                    local c = GetEntityCoords(rec.entity)
                    Store.setPosition(rec, c.x, c.y, c.z, GetEntityHeading(rec.entity), rec.bucket)
                    if minDist2(players, rec) > despawnR2 then
                        rec.spawnState = 'despawning'
                        CreateThread(function() Spawner.despawn(rec) end)
                    end
                end
            end
        end
    end)
end

return Streamer
