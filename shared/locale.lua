--[[
    Chargeur de locales (fichiers JSON de locales/).
    On n'utilise pas la directive `ox_lib 'locale'` car elle suit la convar
    globale ox:locale (EN par défaut) : ici Config.Locale permet d'imposer FR
    à cette ressource seule. Repli automatique sur l'anglais puis sur la clé.
]]
local config = require 'config.shared'

local resource = GetCurrentResourceName()

local function loadLang(lang)
    local raw = LoadResourceFile(resource, ('locales/%s.json'):format(lang))
    if not raw then return nil end
    local ok, data = pcall(json.decode, raw)
    return ok and data or nil
end

local lang = config.Locale
if lang == 'auto' then lang = GetConvar('ox:locale', 'fr') end

local strings = loadLang(lang) or {}
local fallback = (lang ~= 'en' and loadLang('en')) or {}

--- Traduit une clé ; les arguments supplémentaires sont passés à string.format.
local function L(key, ...)
    local s = strings[key] or fallback[key] or key
    if select('#', ...) > 0 then
        local ok, res = pcall(string.format, s, ...)
        if ok then return res end
    end
    return s
end

return L
