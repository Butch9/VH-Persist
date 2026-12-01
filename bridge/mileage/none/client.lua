--[[
    Kilométrage : adaptateur vide.
    Pour brancher une ressource de kilométrage, créer bridge/mileage/<nom>/client.lua
    avec la même interface puis mettre Config.Bridge.mileage = '<nom>' :
      get(vehicle) -> number|nil   (lu au moment du snapshot)
      set(vehicle, value)          (appelé au respawn)
]]
local M = {}
function M.get() return nil end
function M.set() end
return M
