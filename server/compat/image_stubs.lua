-- Log sink for server/compat/image_links.js, the Node helper that links
-- kora_inventory's item artwork into the optional image-path stub resources
-- (see docs/compatibility.md, "Legacy image paths"). The filesystem work is
-- JavaScript because Lua cannot create links; its diagnostics still go through
-- Kora.logging, so they are reported here. Loaded before the helper so the
-- handler exists when the helper runs during resource start.
--
-- Only this resource may report: the event is local (never a net event) and
-- other server resources are refused by their invoking resource name.
local RESOURCE = GetCurrentResourceName()
local LEVELS = { info = true, warn = true, error = true }

AddEventHandler('kora_inventory:internal:imageLinks', function(level, code, message, fields)
    local invoker = GetInvokingResource()
    if invoker ~= nil and invoker ~= RESOURCE then
        return
    end
    if not LEVELS[level] or type(code) ~= 'string' or type(message) ~= 'string' then
        return
    end
    Kora.logging[level]('image_links.' .. code, message, type(fields) == 'table' and fields or nil)
end)
