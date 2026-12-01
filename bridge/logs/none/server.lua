-- Logs dans la console uniquement.
local M = {}
function M.log(src, event, message)
    print(('^5[qbx_persistence]^7 [%s] %s : %s'):format(event, tostring(src or 0), message))
end
return M
