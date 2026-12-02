--[[
    Adaptateur logs : lib.logger (ox_lib) + webhook Discord optionnel.
    Interface : log(src, event, message)
    Le webhook est lu depuis une convar serveur (jamais envoyée aux clients).
    Les messages Discord sont regroupés et envoyés au plus toutes les 2 s
    pour respecter les limites de débit de Discord.

    Les messages peuvent contenir du texte venant d'un client (nom du joueur,
    clé de props) : il est nettoyé (contrôles, longueur), les mentions Discord
    sont désactivées (allowed_mentions) et la file est plafonnée.
]]
local config = require 'config.server'
local U = require 'shared.utils'

local webhook = GetConvar(config.Logs.webhookConvar, '')
local MAX_QUEUE = 200 -- au-delà, les messages les plus récents sont comptés puis ignorés
local queue, head, dropped = {}, 1, 0

local M = {}

local function playerLabel(src)
    if not src or src == 0 then return 'console' end
    return ('%s (%s)'):format(U.cleanText(GetPlayerName(src) or '?', 40), src)
end

--- Neutralise la mise en forme Discord (mentions, blocs de code, liens masqués).
local function discordSafe(text)
    return (text:gsub('@', '@\u{200B}'):gsub('`', "'"):gsub('[%[%]]', ''))
end

function M.log(src, event, message)
    message = U.cleanText(message, 500)
    lib.logger(src or 0, event, message)
    if config.Logs.console then
        print(('^5[qbx_persistence]^7 [%s] %s : %s'):format(event, playerLabel(src), message))
    end
    if webhook ~= '' then
        if #queue - head + 1 >= MAX_QUEUE then
            dropped = dropped + 1
            return
        end
        queue[#queue + 1] = discordSafe(('**%s** — %s — %s'):format(event, playerLabel(src), message))
    end
end

if webhook ~= '' then
    U.every('webhook Discord', 2000, function()
        if head > #queue and dropped == 0 then return end
        local lines = {}
        while head <= #queue and #lines < 10 do
            lines[#lines + 1] = queue[head]
            queue[head] = nil
            head = head + 1
        end
        if head > #queue then queue, head = {}, 1 end
        if dropped > 0 then
            lines[#lines + 1] = ('… %d message(s) ignoré(s) (file pleine)'):format(dropped)
            dropped = 0
        end
        local content = table.concat(lines, '\n')
        if #content > 1900 then content = content:sub(1, 1900) .. '…' end
        -- allowed_mentions écrit à la main : un tableau vide doit partir en [] (jamais en {})
        -- → aucun @everyone / @here / rôle ne peut pinger
        local body = json.encode({ username = 'qbx_persistence', content = content })
        body = body:sub(1, -2) .. ',"allowed_mentions":{"parse":[]}}'
        PerformHttpRequest(webhook, function() end, 'POST', body, { ['Content-Type'] = 'application/json' })
    end)
end

-- Tests : état de la file (taille, ignorés)
function M.queueState() return #queue - head + 1, dropped end

return M
