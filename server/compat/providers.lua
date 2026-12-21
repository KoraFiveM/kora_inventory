-- Provider identity router. Cfx exposes aliases through __cfx_export events;
-- this is intentionally separate from kora_inventory's native export table so
-- qb-inventory:GetInventory and ox_inventory:GetInventory can retain their
-- incompatible upstream return shapes.
local inventory = assert(KoraInventory, 'kora_inventory authority missing')
local qb = assert(inventory.compat and inventory.compat.qb, 'qb compatibility missing')
local ox = assert(inventory.compat and inventory.compat.ox, 'ox compatibility missing')

-- GetResourceState('qb-inventory') resolves `provide 'qb-inventory'` back to
-- THIS resource once kora_inventory has started. Looking it up directly therefore
-- falsely reports a conflict with our own alias. Enumerate real resources by
-- their physical manifest names instead; provided identities are not entries
-- in that list, while a separately ensured qb-inventory/ox_inventory folder is.
local function conflicting(name)
    if
        type(GetNumResources) ~= 'function'
        or type(GetResourceByFindIndex) ~= 'function'
        or type(GetResourceState) ~= 'function'
    then
        return false
    end

    for index = 0, GetNumResources() - 1 do
        local resource = GetResourceByFindIndex(index)
        if resource == name then
            local state = GetResourceState(resource)
            return state == 'started' or state == 'starting'
        end
    end

    return false
end

for _, name in ipairs({ 'qb-inventory', 'ox_inventory', 'qb-weapons' }) do
    if conflicting(name) then
        error(('kora_inventory provider conflict: %s is running; stop it before starting kora_inventory'):format(name))
    end
end

-- Item-creating exports record WHO called them for the audit log: the invoking
-- resource is captured here, at the export boundary (server/audit_log.lua).
local auditLog = inventory.auditLog
-- Value = argument position of the caller name kora_lib's bridge appends.
local audited = { AddItem = 8, RemoveItem = 7, SetInventory = true }

local function register(identity, surface)
    for name, fn in pairs(surface) do
        if type(fn) == 'function' then
            if audited[name] and auditLog and auditLog.wrapExport then
                fn = auditLog.wrapExport(fn, type(audited[name]) == 'number' and audited[name] or nil)
            end
            Kora.compat.provideExport(identity, name, fn)
        end
    end
end

register('qb-inventory', qb)
register('ox_inventory', ox)
