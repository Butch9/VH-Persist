--[[
    Adaptateur logs : lib.logger (ox_lib) + webhook Discord optionnel.
    Interface : log(src, event, message)
    Le webhook est lu depuis une convar serveur (jamais envoyée aux clients).
    Les messages Discord sont regroupés et envoyés au plus toutes les 2 s
    pour respecter les limites de débit de Discord.
]]
local config = require 'config'

local webhook = GetConvar(config.Logs.webhookConvar, '')
local queue = {}

local M = {}

local function playerLabel(src)
    if not src or src == 0 then return 'console' end
    return ('%s (%s)'):format(GetPlayerName(src) or '?', src)
end

function M.log(src, event, message)
    lib.logger(src or 0, event, message)
    if config.Logs.console then
        print(('^5[qbx_persistence]^7 [%s] %s : %s'):format(event, playerLabel(src), message))
    end
    if webhook ~= '' then
        queue[#queue + 1] = ('**%s** — %s — %s'):format(event, playerLabel(src), message)
    end
end

if webhook ~= '' then
    CreateThread(function()
        while true do
            Wait(2000)
            if #queue > 0 then
                local lines = {}
                local n = math.min(#queue, 10)
                for i = 1, n do lines[i] = queue[i] end
                for _ = 1, n do table.remove(queue, 1) end
                local content = table.concat(lines, '\n')
                if #content > 1900 then content = content:sub(1, 1900) .. '…' end
                PerformHttpRequest(webhook, function() end, 'POST',
                    json.encode({ username = 'qbx_persistence', content = content }),
                    { ['Content-Type'] = 'application/json' })
            end
        end
    end)
end

return M
