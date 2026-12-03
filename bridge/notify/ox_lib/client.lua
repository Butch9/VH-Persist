--[[
    Adaptateur notifications : ox_lib.
    Interface client :
      send({ title?, description, type?, duration? })   (format de lib.notify)
]]
local M = {}

function M.send(data)
    lib.notify(data)
end

return M
