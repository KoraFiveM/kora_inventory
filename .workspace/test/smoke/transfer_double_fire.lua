-- A repeated request that carries an out-of-date inventory revision is refused.
local H = dofile('.workspace/test/harness.lua')

Config = { kora_inventory = {} }
dofile('config.lua')
dofile('config/shops/ammunation.lua')
dofile('shared.lua')

local callbacks = {}
Kora = {
    util = { deepClone = function(value)
        local seen = {}
        local function clone(v)
            if type(v) ~= "table" then return v end
            if seen[v] then return seen[v] end
            local copy = {}
            seen[v] = copy
            for k, vv in pairs(v) do copy[clone(k)] = clone(vv) end
            return copy
        end
        return clone(value)
    end },
    resources = { serverRegistry = function() return { track = function() end, untrack = function() end } end },
    callback = { register = function(name, fn) callbacks[name] = fn end },
    sql = {},
}
GetCurrentResourceName = function() return 'kora_inventory' end
GetInvokingResource = function() return nil end
CreateThread = function() end
RegisterCommand = function() end
AddEventHandler = function() end
RegisterNetEvent = function() end
TriggerClientEvent = function() end
TriggerEvent = function() end
GetGameTimer = function() return 12345 end

local ITEMS = {
    radio = { name = 'radio', label = 'Radio', weight = 500, type = 'item', unique = false },
}

local registered = {}
exports = setmetatable({}, {
    __call = function(_, name, fn) registered[name] = fn end,
    __index = function(_, resourceName)
        return setmetatable({}, {
            __index = function(_, exportName)
                return function(_, ...)
                    if resourceName == 'kora_core' then
                        if exportName == 'allShared' then return {} end
                        if exportName == 'getShared' then
                            local registry, itemName = ...
                            return registry == 'items' and ITEMS[itemName] or nil
                        end
                    end
                    local fn = registered[exportName]
                    if fn then return fn(...) end
                    return nil
                end
            end,
        })
    end,
})

dofile('server/persistence.lua')
dofile('server.lua')

local internal = KoraInventory.internal
internal.createSecondary('stash', 'race-test', { label = 'Stash', slots = 10, maxWeight = 1000000 })
local stashKey = internal.key('stash', 'race-test')
local src = 1
local opened, session = internal.open(src, stashKey)
H.ok(opened, 'sanity: a session on the stash opened')
H.ok(internal.addTo(stashKey, 'radio', 10, 1, {}, 'seed'), 'seeded ten radios')

local transfer = callbacks['kora_inventory:server:transfer']
local function total()
    local sum = 0
    for _, item in pairs(internal.getInventory(stashKey).items) do sum = sum + item.amount end
    return sum
end

local revision = internal.getRevision(stashKey)
local fromSlot = 1
local function request(toSlot, amount)
    return { token = session.token, fromInventory = stashKey, toInventory = stashKey, fromSlot = fromSlot, toSlot = toSlot,
        amount = amount, fromRevision = revision, toRevision = revision }
end

local first = transfer(src, request(2, 10))
local second = transfer(src, request(3, 10))
H.equal(first, true, 'the first request is applied')
H.equal(second, false, 'a second request with the same revisions is refused as stale')
H.equal(total(), 10, 'the stack count is unchanged by the double fire')

revision = internal.getRevision(stashKey)
fromSlot = 2
local splitA = transfer(src, request(4, 4))
local splitB = transfer(src, request(5, 4))
H.equal(splitA, true, 'a split is applied')
H.equal(splitB, false, 'the same split fired again with the old revision is refused')
H.equal(total(), 10, 'splitting never creates items')

-- The request channels share one per-player limit (Config.kora_inventory.requestRateLimit).
local used, violations = 0, 0
Kora.guard = {
    rate = function(_, _, max) used = used + 1; return used <= max end,
    violation = function() violations = violations + 1 end,
}
Config.kora_inventory.requestRateLimit = { max = 2, window = 10000 }
local limited
for _ = 1, 4 do limited = { transfer(src, request(6, 1)) } end
H.equal(limited[1], false, 'requests past the limit are refused')
H.equal(limited[2], 'too many requests', 'with a reason')
H.ok(violations >= 1, 'and reported as violations')
Config.kora_inventory.requestRateLimit = { max = 0, window = 10000 }
used = 0
H.equal(type(transfer(src, request(6, 1))), 'boolean', 'max = 0 turns the limit off')

H.finish()
