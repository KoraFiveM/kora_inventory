-- kora_inventory server authority. Player item writes intentionally go through
-- kora_core:setPath, preserving its dirty-column persistence and delta replication.

local config = Config.kora_inventory
local inventory = KoraInventory
local grid = inventory.grid
local resourceName = GetCurrentResourceName()

local inventories = {}
local secondaryGenerations = {}
local sessions = {}
local dropViewers = {}
local hooks = {}
local runHooks, finishHooks
local locks = {}
local ownPlayerWrites = {}
local inspectionHooks = {}
-- `owner = true` registrations are templates, not one globally shared stash.
-- The actual secondary record is created lazily per citizen when they open it.
local ownedStashTemplates = {}
local persistenceHydrated, persistenceRestoreError = false, nil

local hookCounters = {}
local nextDropId = 1
local nextInspectionHookId = 1

-- stashSet is declared before the shared write funnel below. Forward-declare
-- it so the closure captures this local rather than resolving a nonexistent
-- global when a resource calls SetStashItems during startup.
local setInventoryItems
local canCarry
local hasUseable
local useItem
local dropCreate, canAddToInventory

local function now()
    return GetGameTimer()
end
local function key(kind, id)
    return ('%s:%s'):format(kind, tostring(id))
end
local function playerKey(src)
    return key('player', src)
end
local function itemDef(name)
    local item = type(name) == 'string' and name:lower() or name
    local def = exports.kora_core:getShared('items', item) or exports.kora_core:getShared('weapons', item)
    -- Throwables listed in config.stackableWeapons stack like ordinary items:
    -- the registry record stays untouched, only this view loses `unique`.
    local stackable = config.stackableWeapons
    if def and def.unique and type(item) == 'string' and type(stackable) == 'table' and stackable[item] == true then
        local view = {}
        for field, value in pairs(def) do
            view[field] = value
        end
        view.unique = false
        return view
    end
    return def
end
local function playerData(src)
    return exports.kora_core:getPlayerData(src)
end
---True when kora_ambulance has the player downed (last stand) or dead. Reads
---the kora_core metadata the server owns, so a client cannot spoof it.
---@param src integer
---@return boolean
local function isDowned(src)
    if config.blockWhenDowned == false then
        return false
    end
    local metadata = exports.kora_core:getPlayerData(src, { 'metadata' })
    return type(metadata) == 'table' and (metadata.isdead == true or metadata.inlaststand == true)
end
---True when the player is cuffed. Reads the kora_core metadata the server owns
---(kora_police writes `ishandcuffed`), so a client cannot clear it.
---@param src integer
---@return boolean
local function isCuffed(src)
    if config.blockWhenCuffed == false then
        return false
    end
    local metadata = exports.kora_core:getPlayerData(src, { 'metadata' })
    return type(metadata) == 'table' and metadata.ishandcuffed == true
end
-- Feature functions that need this file's locals (item audit, omnipack take)
-- live on one table: the main chunk is at Lua's 200-local limit.
local ext = {}
ext.openingBag = {}

-- Rate-limited "blocked" toast: one per `stamps[src]` cooldown window.
function ext.notifyBlocked(src, stamps, langKey)
    local now = GetGameTimer()
    local cooldown = tonumber(config.downedNotifyCooldown) or 3000
    if stamps[src] and now - stamps[src] < cooldown then
        return
    end
    stamps[src] = now
    Kora.bridge.sendNotify(src, { title = Kora.lang('inventory.title'), message = Kora.lang(langKey), type = 'error' })
end
local lastCuffedNotify = {}
local function notifyCuffedBlocked(src)
    ext.notifyBlocked(src, lastCuffedNotify, 'inventory.blocked_cuffed')
end
local lastDownedNotify = {}
local function notifyDownedBlocked(src)
    ext.notifyBlocked(src, lastDownedNotify, 'inventory.blocked_downed')
end
-- Slots whose useable handler is still running, per source. A handler such as
-- kora_consumables blocks on a client progress bar and only removes the item at
-- the end, so without this the item could be dropped/given/moved mid-use and be
-- kept together with its effect.
local busySlots = {}
local lastBusyNotify = {}
---@param src integer
---@param slot integer|nil
---@return boolean
local function isSlotBusy(src, slot)
    if config.blockWhileBusy == false then
        return false
    end
    local slots = busySlots[src]
    local entry = slots and slot and slots[slot]
    if not entry then
        return false
    end
    if GetGameTimer() - entry > (tonumber(config.busyTimeout) or 30000) then
        slots[slot] = nil
        return false
    end
    return true
end
local function notifyBusyBlocked(src)
    ext.notifyBlocked(src, lastBusyNotify, 'inventory.blocked_busy')
end
local BUSY_ERROR = 'item is currently being used'
local function downedItemAllowed(name)
    for _, allowed in ipairs(config.downedAllowedItems or {}) do
        if type(allowed) == 'string' and type(name) == 'string' and allowed:lower() == name:lower() then
            return true
        end
    end
    return false
end
local function playerItems(src)
    return exports.kora_core:getPlayerData(src, { 'items' }) or {}
end

-- This policy is intentionally server-only. Cash item operations are never
-- exposed to a browser or trusted from a resource-provided item payload.
local cashItemsActive = false
local function cashPolicy()
    local policy = config.cash
    if type(policy) ~= 'table' or policy.asItem ~= true then
        return nil
    end
    local item = type(policy.item) == 'string' and policy.item:lower() or nil
    local account = type(policy.account) == 'string' and policy.account:lower() or nil
    if not item or item == '' or not account or account == '' then
        return nil
    end
    local def = itemDef(item)
    if not def or def.unique then
        return nil
    end
    return { item = item, account = account }
end
local function isCashItemName(name)
    local policy = cashPolicy()
    return policy and type(name) == 'string' and name:lower() == policy.item
end

-- kora_core emits its inventory-change event synchronously from setPath. Mark
-- kora_inventory-originated writes so the listener below does not produce partial
-- live patches or double-bump a transaction's revision.
local function playerSetPath(src, path, value)
    ownPlayerWrites[src] = (ownPlayerWrites[src] or 0) + 1
    local results = table.pack(exports.kora_core:setPath(src, path, value))
    ownPlayerWrites[src] = ownPlayerWrites[src] - 1
    if ownPlayerWrites[src] == 0 then
        ownPlayerWrites[src] = nil
    end
    return table.unpack(results, 1, results.n)
end

local function recordAudit(action, src, details)
    TriggerEvent('kora_inventory:server:audit', action, src, details)
end

---Item-creation audit (server/audit_log.lua). The ONE helper every creation
---path calls: `action` is 'add', 'purchase', 'craft', 'exchange', 'omnipack',
---'set' ... `src` is the player the items went to / were bought by (nil for a
---script filling a stash). The invoking resource is whatever the export
---boundary captured for this coroutine, else `resource`, else kora_inventory.
---Never raises and never waits on SQL: a failure here must not undo an add.
---@param action string
---@param src integer|nil
---@param inventoryKey string|nil
---@param name string
---@param amount integer
---@param reason string|nil
---@param resource string|nil
function ext.auditAdd(action, src, inventoryKey, name, amount, reason, resource)
    local log = inventory.auditLog
    if not log or not log.enabled() then
        return
    end
    local called, err = pcall(function()
        if not src and type(inventoryKey) == 'string' then
            src = tonumber(inventoryKey:match('^player:(%d+)$'))
        end
        local data = src and playerData(src) or nil
        log.record({
            action = action,
            source = src,
            citizenid = data and data.citizenid or nil,
            item = name,
            amount = amount,
            inventory = inventoryKey or (src and playerKey(src)) or nil,
            reason = reason,
            resource = log.invoker(resource),
        })
    end)
    if not called then
        Kora.logging.warn('audit.record_failed', 'Item audit entry failed', { error = tostring(err) })
    end
end

---Audit the items a wholesale replacement ADDED (per name: new total minus old
---total, when positive). Used only by the public SetInventory/SetStashItems
---paths, where a script can mint items without calling AddItem.
function ext.auditSetDiff(src, inventoryKey, before, after, reason)
    local log = inventory.auditLog
    if not log or not log.enabled() or type(after) ~= 'table' then
        return
    end
    local function totals(items)
        local sums = {}
        for _, item in pairs(items or {}) do
            if type(item) == 'table' and type(item.name) == 'string' then
                sums[item.name] = (sums[item.name] or 0) + (tonumber(item.amount or item.count) or 0)
            end
        end
        return sums
    end
    local old, new = totals(before), totals(after)
    for name, total in pairs(new) do
        local gained = total - (old[name] or 0)
        if gained > 0 then
            ext.auditAdd('set', src, inventoryKey, name, gained, reason)
        end
    end
end

local canonicalItemFields = {
    amount = true,
    count = true,
    image = true,
    imageUrl = true,
    info = true,
    label = true,
    metadata = true,
    name = true,
    preventClose = true,
    shouldClose = true,
    slot = true,
    type = true,
    unique = true,
    useable = true,
    useTime = true,
    weight = true,
}

local function copyItemExtensions(target, source)
    for field, value in pairs(source) do
        if not canonicalItemFields[field] then
            target[field] = inventory.copy(value)
        end
    end
end

-- Item decay (shared/decay.lua, runtime in server/decay.lua). One table, not one
-- local per helper: this file is close to Lua's 200-locals-per-function limit.
-- These helpers only stamp, merge and pause/resume; deciding that an item has
-- spoiled is the runtime's job. All of them are no-ops while
-- Config.kora_inventory.decay is off.
local decayHelpers = {}

---Stamp an item that has no stamp yet (createdAt / decayLifetime).
function decayHelpers.stamp(item, def)
    local decay = inventory.decay
    if not decay then return end
    local cfg = decay.config()
    if not decay.enabled(cfg) then return end
    local rule = decay.rule(item.name, def, cfg)
    if rule then
        decay.stampItem(item, rule, os.time(), false)
    end
end

---Pause or resume an item for the inventory type it is being placed into
---(nil = a player inventory, which never pauses). Stamped items only.
function decayHelpers.place(item, inventoryType)
    local decay = inventory.decay
    if not decay then return end
    local cfg = decay.config()
    if decay.enabled(cfg) then
        decay.placeItem(item, decay.paused(cfg, inventoryType), os.time())
    end
end

function decayHelpers.merge(target, incoming)
    local decay = inventory.decay
    if decay and decay.enabled(decay.config()) then
        decay.mergeItems(target, incoming, os.time(), decay.mergePolicy(decay.config()))
    end
end

---Purchases and shop stock never inherit a decay stamp: a bought item starts
---fresh (the add path stamps it) and shelf stock does not age.
function decayHelpers.strip(info)
    local decay = inventory.decay
    return decay and decay.strip(info) or info
end

local function buildItem(name, amount, slot, metadata)
    local def = itemDef(name)
    if not def then
        return nil, 'unknown item'
    end
    local built = {
        slot = slot,
        name = def.name or tostring(name):lower(),
        amount = amount,
        info = inventory.copy(metadata or {}),
        metadata = inventory.copy(metadata or {}),
        type = def.type or 'item',
        unique = def.unique or false,
        useable = def.type == 'weapon' or def.useable == true or hasUseable(def.name or name),
        container = def.container == true,
        image = def.image,
        imageUrl = def.imageUrl,
        label = def.label or name,
        weight = def.weight or 0,
        shouldClose = def.shouldClose,
        description = def.description,
        -- `preventClose` is kora_inventory's own native field (opposite polarity
        -- of legacy `shouldClose`, default false = "closes the panel after
        -- use"). `shouldClose` itself is left untouched above for qb-core
        -- compat parity -- but a legacy item that set `shouldClose = false`
        -- meant exactly "leave the inventory open", so honour that as an
        -- implicit preventClose when the item hasn't set the native field.
        preventClose = def.preventClose == true or def.shouldClose == false,
        -- Milliseconds run through kora_lib's progress bar (client.lua) before a
        -- use effect applies. 0/absent keeps today's immediate-use behaviour.
        useTime = math.max(0, math.floor(tonumber(def.useTime) or 0)),
        created = os.time(),
    }
    decayHelpers.stamp(built, def)
    return built
end

-- Resolve presentation from the committed instance and the current definition,
-- never from a client-provided ItemBox payload.
local function showItemBox(src, name, amount, action, item)
    local policy = config.itemBoxes
    if type(policy) ~= 'table' or policy.enabled ~= true then
        return
    end
    if action == 'add' and policy.showAdditions ~= true then
        return
    end
    if action == 'purchase' and policy.showPurchases ~= true then
        return
    end
    if action == 'remove' and policy.showRemovals ~= true then
        return
    end
    if action == 'use' and policy.showUses ~= true then
        return
    end

    local def = itemDef(name)
    if not def then
        return
    end
    local effective = inventory.effectiveItem(item, def)
    local payload = {
        name = def.name or tostring(name):lower(),
        label = effective.label or tostring(name),
        image = effective.image,
        imageUrl = effective.imageUrl,
        imageOverride = type(inventory.itemMetadata(item).image) == 'string',
        amount = amount,
        action = action,
        duration = math.max(750, math.floor(tonumber(policy.duration) or 2600)),
    }
    TriggerClientEvent('kora_inventory:client:itemBox', src, payload)
    -- The upstream name, for legacy client scripts. Argument order is
    -- upstream's (itemData, type, amount). `koraReceipt` tells kora_inventory's
    -- own client bridge not to render this copy a second time.
    local legacy = inventory.copy(payload)
    legacy.koraReceipt = true
    TriggerClientEvent('qb-inventory:client:ItemBox', src, legacy, action, amount)
end

local secondaryOptionFields = { 'label', 'coords', 'distance', 'bucket', 'groups', 'owner', 'prices', 'currency', 'policyOwner' }

local function applySecondaryOptions(inv, opts, supplied)
    if inv.policyOwner then return end
    for _, field in ipairs(secondaryOptionFields) do
        if supplied[field] then
            inv[field] = inventory.copy(opts[field])
        end
    end
    if supplied.slots then
        inv.slots = math.floor(tonumber(opts.slots) or inv.slots)
    end
    if supplied.maxWeight then
        inv.maxWeight = tonumber(opts.maxWeight or opts.maxweight) or inv.maxWeight
    end
    if supplied.access then
        inv.access = opts.access
        inv.accessRequired = not not opts.access
    end
end

local function secondary(kind, id, opts)
    local inventoryKey = key(kind, id)
    local inv = inventories[inventoryKey]
    -- The second return means "already exists", whether it came from this live
    -- registry or durable restoration. Callers such as RegisterShop must never
    -- reseed and wipe stock merely because a fixture refreshed its policy.
    if inv then
        return inv, true
    end
    local supplied
    if opts then
        supplied = {
            slots = opts.slots ~= nil or nil,
            maxWeight = (opts.maxWeight ~= nil or opts.maxweight ~= nil) or nil,
            access = opts.access ~= nil or nil,
        }
        for _, field in ipairs(secondaryOptionFields) do
            if opts[field] ~= nil then supplied[field] = true end
        end
    end
    opts = opts or {}
    -- Hydrate kora_inventory-owned storage only after the persistence bootstrap
    -- has completed. Player inventories are intentionally never read here.
    local persistence = inventory.persistence
    if persistence and persistence.getStatus and persistence.getStatus().ready then
        local generation = secondaryGenerations[inventoryKey] or 0
        local restored, restoreErr = persistence.load(kind, id)
        -- A legacy delete may commit while this SELECT is in flight. Never
        -- install that stale result over its blocked record or new generation.
        if (secondaryGenerations[inventoryKey] or 0) ~= generation then
            return secondary(kind, id, opts)
        end
        if inventories[inventoryKey] then return inventories[inventoryKey], true end
        if restored then
            restored.key = inventoryKey
            restored._suppliedOptions = supplied
            -- Registration-time policy (especially a non-serialisable access
            -- callback) is authoritative over persisted descriptive state.
            if supplied then applySecondaryOptions(restored, opts, supplied) end
            inventories[inventoryKey] = restored
            return restored, true
        elseif restoreErr then
            if opts._requirePersistence then return nil, false, restoreErr end
            Kora.logging.warn('inventory.restore_failed', 'Could not restore inventory', { inventoryKey = inventoryKey, error = tostring(restoreErr) })
        end
    end
    inv = {
        key = inventoryKey,
        id = id,
        type = kind,
        label = opts.label or tostring(id),
        slots = math.floor(tonumber(opts.slots) or config.defaultSlots),
        maxWeight = tonumber(opts.maxWeight or opts.maxweight) or config.defaultMaxWeight,
        items = inventory.copy(opts.items or {}),
        revision = 0,
        coords = opts.coords,
        distance = tonumber(opts.distance) or config.interactionDistance,
        bucket = opts.bucket,
        groups = opts.groups,
        owner = opts.owner,
        temporary = opts.temporary == true,
        stock = opts.stock,
        prices = opts.prices,
        currency = opts.currency or 'money',
        access = opts.access,
        accessRequired = not not opts.access,
        policyOwner = opts.policyOwner,
        _suppliedOptions = supplied,
    }
    if opts.items and grid and not grid.replacement({ type = kind, slots = inv.slots, items = {} }, inv.items, itemDef) then
        return nil, false, 'item footprints overlap or exceed inventory bounds'
    end
    inventories[inventoryKey] = inv
    if persistence and persistence.markDirty then
        persistence.markDirty(inv)
    end
    return inv
end

local function getInventory(inventoryKey)
    if type(inventoryKey) ~= 'string' then
        return nil
    end
    local src = tonumber(inventoryKey:match('^player:(%d+)$'))
    if src then
        local data = playerData(src)
        if not data then
            return nil
        end
        return {
            key = inventoryKey,
            id = src,
            type = 'player',
            label = data.name or ('Player %d'):format(src),
            slots = config.playerSlots,
            maxWeight = config.playerMaxWeight,
            items = playerItems(src),
            revision = (inventories[inventoryKey] and inventories[inventoryKey].revision) or 0,
            source = src,
        }
    end
    return inventories[inventoryKey]
end

local function revision(inventoryKey)
    local inv = inventories[inventoryKey]
    if not inv then
        inv = { key = inventoryKey, revision = 0 }
        inventories[inventoryKey] = inv
    end
    return inv.revision or 0
end

local function bump(inventoryKey)
    local inv = inventories[inventoryKey]
    if not inv then
        inv = { key = inventoryKey, revision = 0 }
        inventories[inventoryKey] = inv
    end
    inv.revision = (inv.revision or 0) + 1
    if inv.type and inv.type ~= 'player' and inventory.persistence and inventory.persistence.markDirty then
        inventory.persistence.markDirty(inv)
    end
    return inv.revision
end

local function groupAllowed(src, groups)
    if not groups then
        return true
    end
    local data = playerData(src)
    if not data then
        return false
    end
    local job, gang = data.job or {}, data.gang or {}
    for group, minimum in pairs(groups) do
        if group == job.name or group == gang.name then
            local grade = (job.name == group and job.grade or gang.grade) or {}
            local level = tonumber(grade.level) or 0
            if minimum == nil or level >= tonumber(minimum) then
                return true
            end
        end
    end
    return false
end

---One registered inventory may be reachable from several fixtures. Funnel the
---single-coordinate and coordinate-list forms through one fail-closed check so
---open and in-session revalidation always apply the same rule.
local function withinCoordinates(src, coords, distance)
    local points = inventory.coordinateList(coords)
    if points == nil then
        return true
    end
    for _, point in ipairs(points) do
        local ok, nearby = pcall(Kora.distance.player, src, point, tonumber(point.distance) or distance)
        if ok and nearby then
            return true
        end
    end
    return false
end

local function sameBucket(src, target)
    return not config.requireSameBucket or GetPlayerRoutingBucket(src) == GetPlayerRoutingBucket(target)
end

local function sameDropBucket(src, inv)
    if not inv then return false end
    return inv.type ~= 'drop' or not config.requireSameBucket or inv.bucket == nil
        or inv.bucket == GetPlayerRoutingBucket(src)
end

local function mayInspectPlayer(src, target)
    local policy = config.playerInspection or {}
    local allowed = false
    local function run(callback)
        local ok, result, reason = pcall(
            callback,
            src,
            target,
            inventory.copy(playerData(src) or {}),
            inventory.copy(playerData(target) or {})
        )
        if not ok then
            Kora.logging.warn('inventory.inspection_policy_failed', 'Player inspection policy failed', { error = tostring(result) })
            return false, 'player inspection policy failed'
        end
        if result == false then
            return false, reason or 'player inspection denied'
        end
        if result == true then
            allowed = true
        end
        return true
    end
    if inventory.isCallable(policy.access) then
        local ok, err = run(policy.access)
        if not ok then
            return false, err
        end
    end
    for _, hook in pairs(inspectionHooks) do
        local ok, err = run(hook.callback)
        if not ok then
            return false, err
        end
    end
    return allowed, allowed and nil or 'player inspection not authorised'
end

-- `opts` is only ever the raw client-supplied open request (never available
-- during in-session transfer revalidation, see validSession below) -- an
-- access callback that depends on it must treat a missing opts as "already
-- gated at open time", not as a reason to fail an otherwise-valid session.
local function canAccess(src, inv, opts, recovery)
    if not inv then
        return false, 'inventory not found'
    end
    if inv.type == 'confiscation' then
        return false, 'access denied'
    end
    if not sameDropBucket(src, inv) then
        return false, 'different routing bucket'
    end
    if inv.type == 'player' then
        if inv.source == src then
            return true
        end
        if not sameBucket(src, inv.source) then
            return false, 'different routing bucket'
        end
        if not Kora.distance.player(src, GetEntityCoords(GetPlayerPed(inv.source)), config.interactionDistance) then
            return false, 'too far away'
        end
        return mayInspectPlayer(src, inv.source)
    end
    if inv.blocked then return false, 'inventory is locked' end
    if inv.durablePending then return false, 'inventory recovery is being reconciled' end
    if (inv.accessRequired or inv.policyOwner) and not inv.access then
        return false, 'access policy unavailable'
    end
    if inv.owner then
        local data = playerData(src)
        if not data or (inv.owner ~= src and inv.owner ~= data.citizenid) then
            return false, 'not owner'
        end
    end
    if not groupAllowed(src, inv.groups) then
        return false, 'not authorised'
    end
    if inv.access then
        local ok, allowed = pcall(inv.access, src, inv, opts, recovery and { recovery = true } or nil)
        if not ok or not allowed then
            return false, 'access denied'
        end
    end
    if not withinCoordinates(src, inv.coords, inv.distance) then
        return false, 'too far away'
    end
    return true
end

local presentationFields = {
    label = true,
    weight = true,
    description = true,
    image = true,
    imageUrl = true,
    -- Shown as the red "Jammed" badge (view field `jammed`), not a raw row.
    jammed = true,
}

local function displayLabel(key)
    return tostring(key):gsub('(%l)(%u)', '%1 %2'):gsub('_', ' '):gsub('^%l', string.upper)
end

local function appendDisplayMetadata(displayed, metadata, topLevel)
    local keys = {}
    for key in pairs(metadata) do
        -- Decay stamps (createdAt, ...) are bookkeeping, never a metadata row.
        local decayKey = topLevel and inventory.decay and inventory.decay.KEYS[key]
        if key ~= 'show' and not (topLevel and presentationFields[key]) and not decayKey then
            keys[#keys + 1] = key
        end
    end
    table.sort(keys, function(left, right)
        return tostring(left) < tostring(right)
    end)
    for _, key in ipairs(keys) do
        local value = metadata[key]
        if type(value) ~= 'table' then
            displayed[#displayed + 1] = { key = key, label = displayLabel(key), value = value }
        elseif value.show == true then
            -- Visible tables are containers; only their children are metadata.
            appendDisplayMetadata(displayed, value)
        end
    end
end

-- Ammo info (view only). Everything here is derived server-side from kora_core's
-- definitions and the item's own metadata; no client value is ever read.
--
-- Item definitions themselves are never cached (they are resolved through
-- itemDef per use). The only retained structure is an ammotype -> sorted weapon
-- label index. It is a derived projection of the weapons registry, rebuilt from
-- scratch whenever kora_core reports a weapons/items change.
local ammoFitIndex
local ammoFitSubscribed = false
local AMMO_FIT_CAP = 12

local function invalidateAmmoFitIndex()
    ammoFitIndex = nil
end

local function buildAmmoFitIndex()
    if not ammoFitSubscribed then
        ammoFitSubscribed = true
        -- Guarded: a registry without change notifications just never invalidates
        -- early; it is still rebuilt on restart.
        pcall(function()
            exports.kora_core:onSharedChange('weapons', invalidateAmmoFitIndex)
            exports.kora_core:onSharedChange('items', invalidateAmmoFitIndex)
        end)
    end
    local index = {}
    local ok, defs = pcall(function() return exports.kora_core:allShared('weapons') end)
    for _, def in ipairs(ok and type(defs) == 'table' and defs or {}) do
        if type(def) == 'table' and type(def.ammotype) == 'string' and def.ammotype ~= '' then
            local list = index[def.ammotype] or {}
            index[def.ammotype] = list
            list[#list + 1] = tostring(def.label or def.name or def.ammotype)
        end
    end
    for _, list in pairs(index) do
        table.sort(list)
    end
    return index
end

local function ammoInfoConfig()
    local cfg = (config.weapons or {}).ammoInfo
    if type(cfg) ~= 'table' then
        cfg = {}
    end
    if cfg.enabled == false then
        return nil
    end
    local where = cfg.where
    if where ~= 'inspector' and where ~= 'menu' then
        where = 'both'
    end
    return {
        where = where,
        showLoaded = cfg.showLoaded ~= false,
        showCompatible = cfg.showCompatible ~= false,
    }
end

local function ammoFits(ammoType)
    ammoFitIndex = ammoFitIndex or buildAmmoFitIndex()
    local list = ammoFitIndex[ammoType]
    if not list then
        return nil
    end
    local out = {}
    for i = 1, math.min(#list, AMMO_FIT_CAP) do
        out[i] = list[i]
    end
    if #list > AMMO_FIT_CAP then
        out[#out + 1] = inventory.text('inventory.ammo_more', ('+%d more'):format(#list - AMMO_FIT_CAP),
            { count = #list - AMMO_FIT_CAP })
    end
    return out
end

local function loadedRounds(metadata)
    if type(metadata.loadedBullets) == 'table' and #metadata.loadedBullets > 0 then
        return #metadata.loadedBullets
    end
    return math.max(0, math.floor(tonumber(metadata.ammo) or 0))
end

local function applyAmmoInfo(item, def, metadata, settings)
    -- Never trust anything already on the record: these are view-only fields.
    item.ammo, item.ammoType, item.rounds, item.fits = nil, nil, nil, nil
    if not settings or type(def) ~= 'table' then
        return
    end
    local inspector = settings.where ~= 'menu'
    local function row(key, labelKey, fallback, value)
        item.displayMeta[#item.displayMeta + 1] = {
            key = key, label = inventory.text(labelKey, fallback), value = value,
        }
    end
    if type(def.ammotype) == 'string' and def.ammotype ~= '' then
        local ammoDef = type(def.ammoItem) == 'string' and itemDef(def.ammoItem) or nil
        local info = {
            type = def.ammotype,
            item = def.ammoItem,
            label = tostring(ammoDef and ammoDef.label or def.ammoItem or def.ammotype),
        }
        if settings.showLoaded then
            info.loaded = loadedRounds(metadata)
        end
        item.ammo = info
        if inspector then
            row('ammoTakes', 'inventory.ammo_takes', 'Takes', info.label)
            if info.loaded then
                row('ammoLoaded', 'inventory.ammo_loaded', 'Loaded', inventory.text('inventory.ammo_loaded_value',
                    ('%d rounds'):format(info.loaded), { count = info.loaded }))
            end
        end
    elseif type(def.ammoType) == 'string' and def.ammoType ~= '' and (tonumber(def.rounds) or 0) > 0 then
        item.ammoType = def.ammoType
        item.rounds = math.floor(tonumber(def.rounds))
        if inspector then
            row('ammoRounds', 'inventory.ammo_rounds', 'Rounds', item.rounds)
        end
        if settings.showCompatible then
            item.fits = ammoFits(def.ammoType)
            if item.fits and inspector then
                row('ammoFits', 'inventory.ammo_fits', 'Fits', table.concat(item.fits, ', '))
            end
        end
    end
end

-- Another player's pockets are being looked at (search / rob / police): their
-- portable containers are concealed in that view. The owner's own view and
-- every non-player inventory are never touched.
function ext.searchedBy(inv, viewer)
    return inv ~= nil and inv.type == 'player' and viewer ~= nil and inv.source ~= nil and inv.source ~= viewer
end

---View-only `decay` field + optional inspector row. Never persisted: it is
---set on the view copy only, after any value the record carried is cleared.
function decayHelpers.apply(item, def, metadata, settings)
    item.decay = nil
    if not settings then
        return
    end
    local decay = inventory.decay
    local rule = decay.rule(item.name, def, settings.cfg)
    local field = rule and decay.viewField(metadata, rule, settings.now)
    if not field then
        return
    end
    item.decay = field
    if settings.inspector then
        item.displayMeta[#item.displayMeta + 1] = {
            key = 'decayRemaining',
            label = inventory.text('inventory.decay_expires', 'Expires in'),
            value = field.remaining > 0 and decay.format(field.remaining)
                or inventory.text('inventory.decay_spoiled', 'Spoiled'),
        }
    end
end

function decayHelpers.settings()
    local decay = inventory.decay
    local cfg = decay and decay.config()
    if not decay or not decay.enabled(cfg) then
        return nil
    end
    local inspector, slot = cfg.showInInspector ~= false, cfg.showOnSlot ~= false
    if not inspector and not slot then
        return nil
    end
    return { cfg = cfg, now = os.time(), inspector = inspector }
end

local function viewItems(source, searched, shelf, shapes)
    local items = inventory.copy(source or {})
    -- Shelf stock (shops) never ages, so it carries no decay fields.
    local decayView = not shelf and decayHelpers.settings() or nil
    -- One registry lookup per distinct item name instead of one cross-resource
    -- export call per slot: a move builds several views, and every slot of a
    -- stack-heavy inventory used to cost its own getShared round trip.
    local definitions = {}
    local function cachedDef(name)
        if type(name) ~= 'string' then
            return itemDef(name)
        end
        local def = definitions[name]
        if def == nil then
            def = itemDef(name) or false
            definitions[name] = def
        end
        return def or nil
    end
    local ammoSettings = ammoInfoConfig()
    local gridEnabled = grid and grid.enabled()
    for slot, item in pairs(items) do
        -- Trusted server integrations may attach bookkeeping to durable stock.
        -- It is authority state, not item metadata, and must never reach NUI.
        item.serverData = nil
        -- View-only fields are always recomputed here, never trusted from a record.
        item.closedContainer, item.openable, item.waterDamaged = nil, nil, nil
        local concealed = searched and inventory.containers and inventory.containers.concealForSearch
            and inventory.containers.concealForSearch(item)
        -- Older player records may predate the definition image filename. Resolve
        -- it from the current core registry at render time without a migration.
        local def = cachedDef(item.name)
        local shape = shapes and shapes[slot]
        local rotated = item.gridRotated == true
        item.gridWidth, item.gridHeight, item.gridRotated = nil, nil, nil
        item.gridBaseWidth, item.gridBaseHeight = nil, nil
        if shape then
            item.gridWidth, item.gridHeight, item.gridRotated = shape[1], shape[2], rotated
        end
        if gridEnabled then
            item.gridBaseWidth, item.gridBaseHeight = grid.size(def)
            if rotated then item.gridRotated = true end
        end
        if def then
            item.image = def.image or item.image
            item.imageUrl = def.imageUrl or item.imageUrl
            item.container = def.container == true
        end
        local metadata = inventory.itemMetadata(item)
        local effective = inventory.effectiveItem(item, def)
        item.displayMeta = {}

        item.label = effective.label
        item.image = effective.image
        item.imageUrl = effective.imageUrl
        item.imageOverride = type(metadata.image) == 'string'
        item.weight = effective.weight
        item.description = effective.description

        appendDisplayMetadata(item.displayMeta, metadata, true)
        if inventory.waterDamage and inventory.waterDamage.decorate then
            inventory.waterDamage.decorate(item, metadata)
        end
        applyAmmoInfo(item, def, metadata, ammoSettings)
        -- View-only: a jammed weapon is flagged for the UI badge. Always
        -- recomputed from the stored metadata, never taken from a record.
        item.jammed = metadata.jammed == true or nil
        decayHelpers.apply(item, def, metadata, decayView)
        -- Player items can have been created by kora_core or loaded from an older
        -- persisted shape. Weapon type and the live handler table are
        -- authoritative so the UI does not hide their Use action.
        item.useable = (def and (def.type == 'weapon' or def.useable == true)) or hasUseable(item.name)
        if concealed and item.closedContainer then
            -- A closed bag has no Use action for the searcher; opening it is the
            -- separate openTargetContainer intent (item.openable).
            item.useable, item.container = false, false
        end
    end
    return items
end

local function view(inventoryKey, viewer)
    local inv = getInventory(inventoryKey)
    if not inv then
        return nil
    end
    -- Item decay is evaluated lazily whenever an inventory is viewed: stamp
    -- unseen items and spoil expired ones before the view is built. Returns
    -- true when it changed the inventory, so re-read it.
    local decayRuntime = inventory.decayRuntime
    if decayRuntime and decayRuntime.refresh(inventoryKey, inv) then
        inv = getInventory(inventoryKey) or inv
    end
    local columns = grid and grid.columns(inv)
    local _, shapes
    if columns then _, shapes = grid.layout(inv.items, inv.slots, columns) end
    local items = viewItems(inv.items, ext.searchedBy(inv, viewer), inv.type == 'shop', shapes)
    -- The omnipack's stock IS its items table: never send ~1000 rows twice.
    local stock
    if not inv.omnipack then
        stock = inv.stock and viewItems(inv.stock) or nil
    end
    return {
        id = inv.id,
        key = inv.key,
        type = inv.type,
        label = inv.label,
        slots = inv.slots,
        gridColumns = columns,
        maxWeight = inv.maxWeight,
        weight = inventory.totalWeight(inv.items),
        revision = revision(inventoryKey),
        items = items,
        stock = stock,
        omnipack = inv.omnipack == true or nil,
    }
end

function ext.placement(inv, item, slot, count, rotated, ignoreSlot)
    local columns = grid and grid.columns(inv)
    if not columns then
        if count == 1 then return { slot or inventory.firstFreeSlot(inv.items, inv.slots) } end
        return inventory.reserveFreeSlots(inv.items, inv.slots, count)
    end
    grid.shape(item, itemDef(item.name), rotated)
    return grid.reserve(inv.items, inv.slots, columns, item, slot, count, ignoreSlot)
end

function ext.capacity(inv, item, slot, rotated, exactSlot)
    if slot then
        slot = inventory.validSlot(slot, inv.slots)
        if not slot then return false end
    end
    if not item.unique and (slot and inventory.canStack(inv.items[slot], item)
        or not exactSlot and inventory.stackSlot(inv.items, item)) then return true end
    local count = item.unique and item.amount or 1
    return #ext.placement(inv, item, slot, count, rotated) == count
end

local function patchView(inventoryKey, viewer)
    return { key = inventoryKey, revision = revision(inventoryKey), inventory = view(inventoryKey, viewer) }
end

local function broadcast(inventoryKey)
    -- One patch per kind of viewer: the owner (and every non-player inventory)
    -- gets the full view, anyone searching a player's pockets the concealed one.
    local updates, current = {}, nil
    for src, session in pairs(sessions) do
        if session.primary == inventoryKey or session.secondary == inventoryKey then
            current = current or getInventory(inventoryKey)
        end
        if (session.primary == inventoryKey or session.secondary == inventoryKey)
            and sameDropBucket(src, current) then
            local variant = ext.searchedBy(current, src) and 'searched' or 'plain'
            updates[variant] = updates[variant] or patchView(inventoryKey, src)
            TriggerClientEvent('kora_inventory:client:sessionPatched', src, session.token, updates[variant])
            -- Legacy qb-inventory dependants listen for this to re-read their
            -- own PlayerData after a change. kora_inventory's own client bridge
            -- treats it as a refresh request, and third-party scripts that only
            -- know the upstream name now hear about committed changes at all --
            -- previously nothing outside kora_inventory was ever notified.
            TriggerClientEvent('qb-inventory:client:updateInventory', src)
        end
    end
end

local function lock(keys, transaction)
    table.sort(keys)
    local owner = coroutine.running() or 'main'
    for _, inventoryKey in ipairs(keys) do
        local held = locks[inventoryKey]
        if held and held.owner ~= owner then
            return false, 'inventory busy'
        end
    end
    for _, inventoryKey in ipairs(keys) do
        local held = locks[inventoryKey]
        if held then
            held.depth = held.depth + 1
        else
            locks[inventoryKey] = { owner = owner, depth = 1 }
        end
    end
    local result = table.pack(xpcall(transaction, debug.traceback))
    for _, inventoryKey in ipairs(keys) do
        local held = locks[inventoryKey]
        held.depth = held.depth - 1
        if held.depth == 0 then
            locks[inventoryKey] = nil
        end
    end
    if not result[1] then
        Kora.logging.error('inventory.transaction_failed', 'Inventory transaction failed', { error = tostring(result[2]) })
        return false, 'transaction failed'
    end
    return table.unpack(result, 2, result.n)
end

-- `exactSlot` is for moves between slots: it stops an empty target slot falling
-- back to "merge into any matching stack", which would put a split stack
-- straight back onto the stack it was split from.
local function addSecondary(inv, name, amount, slot, metadata, exactSlot, rotated)
    if inv.blocked then return false, 'inventory is locked' end
    if inv.durablePending then return false, 'inventory recovery is being reconciled' end
    if slot then
        slot = inventory.validSlot(slot, inv.slots)
        if not slot then return false, 'invalid slot' end
        if grid and grid.columns(inv) then exactSlot = true end
    else
        slot = nil
    end
    local item, err = buildItem(name, amount, slot, metadata)
    if not item then
        return false, err
    end
    decayHelpers.place(item, inv.type)
    local currentWeight = inventory.totalWeight(inv.items)
    if currentWeight + inventory.itemWeight(item) > inv.maxWeight then
        return false, 'over weight'
    end
    if item.unique and amount > 1 then
        local freeSlots = ext.placement(inv, item, slot, amount, rotated)
        if #freeSlots < amount then
            return false, 'no free slot'
        end
        for _, free in ipairs(freeSlots) do
            local one = inventory.copy(item)
            one.amount = 1
            one.slot = free
            inv.items[free] = one
        end
        return true, freeSlots[1]
    end
    local stack = slot and inventory.canStack(inv.items[slot], item) and slot
        or not exactSlot and inventory.stackSlot(inv.items, item)
    if stack then
        -- The merged stack spoils with its oldest member (decay.mergePolicy).
        decayHelpers.merge(inv.items[stack], item)
        inv.items[stack].amount = inv.items[stack].amount + amount
        return true, stack
    end
    slot = ext.placement(inv, item, slot, 1, rotated)[1]
    if not slot or inv.items[slot] then
        return false, 'no free slot'
    end
    item.slot = slot
    inv.items[slot] = item
    return true, slot
end

---Removes from a SECONDARY inventory (stash, drop, trunk, glovebox, container,
---evidence). Reached only through removeFrom, which dispatches here for
---anything that is not a player inventory.
---
---Returns `(ok, err, removed)` -- three values, matching removePlayer. The
---middle slot is the ERROR and stays nil on success; the item is third. This
---returned `(true, removed)` for a long time, one value short, so every call
---site's `local ok, err, removed = removeFrom(...)` bound the item to `err` and
---left `removed` nil -- and the next line crashed with "attempt to index a nil
---value (local 'removed')". That made a transfer OUT of any secondary
---inventory fail, which is most of what a stash is for.
---@param inv table
---@param slot integer
---@param amount integer|nil Defaults to the whole stack.
---@return boolean ok
---@return string|nil err
---@return table|nil removed
local function removeSecondary(inv, slot, amount)
    if inv.blocked then return false, 'inventory is locked' end
    if inv.durablePending then return false, 'inventory recovery is being reconciled' end
    local item = inv.items[slot]
    if not item then
        return false, 'empty slot'
    end
    amount = inventory.amount(amount, item.amount)
    if not amount or amount > item.amount then
        return false, 'not enough of item'
    end
    local removed = inventory.copy(item)
    removed.amount = amount
    if amount == item.amount then
        inv.items[slot] = nil
    else
        item.amount = item.amount - amount
    end
    return true, nil, removed
end

local function addPlayer(src, name, amount, slot, metadata, _, exactSlot, rotated)
    if slot then
        slot = inventory.validSlot(slot, config.playerSlots)
        if not slot then return false, 'invalid slot' end
    else
        slot = nil
    end
    local items = playerItems(src)
    -- Every weapon added through the public inventory surface receives the
    -- canonical server metadata, not only weapons crafted in crafting.lua.
    -- This covers shops, admin grants and compatibility callers alike.
    if
        inventory.weapons
        and inventory.weapons.isWeapon
        and inventory.weapons.prepareMetadata
        and inventory.weapons.isWeapon(name)
    then
        local prepared, prepareErr = inventory.weapons.prepareMetadata(name, metadata)
        if not prepared then
            return false, prepareErr
        end
        metadata = prepared
    end
    local item, err = buildItem(name, amount, slot, metadata)
    if not item then
        return false, err
    end
    decayHelpers.place(item, nil)
    local inv = { type = 'player', slots = config.playerSlots, items = items }
    if slot and grid and grid.columns(inv) then exactSlot = true end
    if inventory.totalWeight(items) + inventory.itemWeight(item) > config.playerMaxWeight then
        return false, 'over weight'
    end
    if item.unique and amount > 1 then
        local freeSlots = ext.placement(inv, item, slot, amount, rotated)
        if #freeSlots < amount then
            return false, 'no free slot'
        end
        local placed = {}
        for _, free in ipairs(freeSlots) do
            local one = inventory.copy(item)
            one.amount = 1
            one.slot = free
            -- A multi-item grant must never duplicate an instance serial.
            if
                item.unique
                and inventory.weapons
                and inventory.weapons.isWeapon
                and inventory.weapons.prepareMetadata
                and inventory.weapons.isWeapon(name)
            then
                local individual = inventory.copy(metadata or {})
                individual.serial = nil
                local prepared, prepareErr = inventory.weapons.prepareMetadata(name, individual)
                if not prepared then
                    return false, prepareErr
                end
                one.info, one.metadata = prepared, inventory.copy(prepared)
            end
            local ok, err = playerSetPath(src, { 'items', free }, one)
            if not ok then
                for _, used in ipairs(placed) do
                    playerSetPath(src, { 'items', used }, nil)
                end
                return false, err
            end
            items[free] = one
            placed[#placed + 1] = free
        end
        return true, nil, items[placed[1]]
    end
    local stack = slot and inventory.canStack(items[slot], item) and slot or not exactSlot and inventory.stackSlot(items, item)
    if stack then
        local nextItem = inventory.copy(items[stack])
        decayHelpers.merge(nextItem, item)
        nextItem.amount = nextItem.amount + amount
        local ok, err = playerSetPath(src, { 'items', stack }, nextItem)
        return ok, err, ok and nextItem or nil
    end
    slot = ext.placement(inv, item, slot, 1, rotated)[1]
    if not slot or items[slot] then
        return false, 'no free slot'
    end
    item.slot = slot
    local ok, err = playerSetPath(src, { 'items', slot }, item)
    return ok, err, ok and item or nil
end

local function removePlayer(src, slot, amount)
    local items = playerItems(src)
    local item = items[slot]
    if not item then
        return false, 'empty slot'
    end
    amount = inventory.amount(amount, item.amount)
    if not amount or amount > item.amount then
        return false, 'not enough of item'
    end
    local removed = inventory.copy(item)
    removed.amount = amount
    if amount == item.amount then
        local ok, err = playerSetPath(src, { 'items', slot }, nil)
        return ok, err, removed
    end
    local nextItem = inventory.copy(item)
    nextItem.amount = nextItem.amount - amount
    local ok, err = playerSetPath(src, { 'items', slot }, nextItem)
    return ok, err, removed
end

-- These functions are called only by kora_core's money module. They bypass the
-- public AddItem/RemoveItem compatibility layer deliberately: that layer
-- redirects physical cash back into kora_core, while these are the one audited
-- route that changes the actual cash stack.
local function requireCashAuthority(account)
    if GetInvokingResource() ~= 'kora_core' then
        return nil, 'physical cash is restricted to kora_core'
    end
    local policy = cashPolicy()
    if not policy or policy.account ~= account then
        return nil, 'physical cash is not configured for this account'
    end
    return policy
end

local function physicalCashCanImport(src, account, amount)
    local policy, err = requireCashAuthority(account)
    if not policy then
        return false, err
    end
    amount = math.floor(tonumber(amount) or -1)
    if amount < 0 then
        return false, 'invalid cash amount'
    end
    if amount == 0 then
        return true
    end
    return canCarry(src, policy.item, amount)
end

local function physicalCashBalance(src, policy, items)
    local total = 0
    for _, item in pairs(items or playerItems(src)) do
        if type(item.name) == 'string' and item.name:lower() == policy.item then
            total = total + (tonumber(item.amount) or 0)
        end
    end
    return total
end

local function physicalCashCredit(src, policy, account, amount, reason)
    local ok, addErr, added = addPlayer(src, policy.item, amount, nil, {}, 'kora_core-cash:' .. tostring(reason or 'add'))
    if not ok then
        return false, addErr
    end
    bump(playerKey(src))
    broadcast(playerKey(src))
    recordAudit('cash-add', src, { account = account, amount = amount, reason = reason })
    showItemBox(src, policy.item, amount, 'add', added)
    return true
end

local function physicalCashGet(src, account)
    local policy, err = requireCashAuthority(account)
    if not policy then
        return nil, err
    end
    return physicalCashBalance(src, policy)
end

local function physicalCashAdd(src, account, amount, reason)
    local policy, err = requireCashAuthority(account)
    amount = inventory.amount(amount, 0)
    if not policy then
        return false, err
    end
    if not amount then
        return false, 'invalid cash amount'
    end
    return lock({ playerKey(src) }, function()
        return physicalCashCredit(src, policy, account, amount, reason)
    end)
end

local function physicalCashDebit(src, policy, account, amount, reason)
    local items, remaining, planned = playerItems(src), amount, {}
    for slot = 1, config.playerSlots do
        local item = items[slot]
        if item and type(item.name) == 'string' and item.name:lower() == policy.item then
            local take = math.min(remaining, item.amount)
            planned[#planned + 1] = { slot = slot, amount = take }
            remaining = remaining - take
            if remaining == 0 then
                break
            end
        end
    end
    if remaining > 0 then
        return false, 'insufficient funds'
    end
    for _, part in ipairs(planned) do
        local ok, removeErr, removed = removePlayer(src, part.slot, part.amount)
        if not ok then
            return false, removeErr
        end
        part.item = removed
    end
    bump(playerKey(src))
    broadcast(playerKey(src))
    recordAudit('cash-remove', src, { account = account, amount = amount, reason = reason })
    for _, part in ipairs(planned) do
        showItemBox(src, policy.item, part.amount, 'remove', part.item)
    end
    return true
end

local function physicalCashRemove(src, account, amount, reason)
    local policy, err = requireCashAuthority(account)
    amount = inventory.amount(amount, 0)
    if not policy then
        return false, err
    end
    if not amount then
        return false, 'invalid cash amount'
    end
    return lock({ playerKey(src) }, function()
        return physicalCashDebit(src, policy, account, amount, reason)
    end)
end

local function physicalCashSet(src, account, amount, reason)
    local policy, err = requireCashAuthority(account)
    amount = math.floor(tonumber(amount) or -1)
    if not policy then
        return false, err
    end
    if amount < 0 then
        return false, 'invalid cash amount'
    end
    return lock({ playerKey(src) }, function()
        local lockedCurrent = physicalCashBalance(src, policy)
        if amount == lockedCurrent then
            return true
        end
        if amount > lockedCurrent then
            return physicalCashCredit(src, policy, account, amount - lockedCurrent, reason or 'set')
        end
        return physicalCashDebit(src, policy, account, lockedCurrent - amount, reason or 'set')
    end)
end

local function physicalCashTransfer(fromSrc, toSrc, account, amount, reason)
    local policy, err = requireCashAuthority(account)
    amount = inventory.amount(amount, 0)
    if not policy then
        return false, err
    end
    if not amount or fromSrc == toSrc then
        return false, 'invalid cash transfer'
    end
    if not playerData(fromSrc) or not playerData(toSrc) then
        return false, 'player unavailable'
    end
    return lock({ playerKey(fromSrc), playerKey(toSrc) }, function()
        local current = physicalCashBalance(fromSrc, policy)
        if current < amount then
            return false, 'insufficient funds'
        end
        local canReceive, carryErr = canCarry(toSrc, policy.item, amount)
        if not canReceive then
            return false, carryErr
        end
        local removed, removeErr = physicalCashDebit(fromSrc, policy, account, amount, reason or 'transfer')
        if not removed then
            return false, removeErr
        end
        local added, addErr = physicalCashCredit(toSrc, policy, account, amount, reason or 'transfer')
        if not added then
            local rolledBack, rollbackErr = physicalCashCredit(fromSrc, policy, account, amount, 'transfer-rollback')
            if not rolledBack then
                Kora.logging.error('cash.rollback_failed', 'Physical cash rollback failed', { error = tostring(rollbackErr) })
            end
            return false, addErr
        end
        recordAudit('cash-transfer', fromSrc, { to = toSrc, account = account, amount = amount, reason = reason })
        return true
    end)
end

local function physicalCashImport(src, account, amount)
    local policy, err = requireCashAuthority(account)
    amount = math.floor(tonumber(amount) or -1)
    if not policy then
        return false, err
    end
    if amount < 0 then
        return false, 'invalid legacy cash balance'
    end
    if amount == 0 then
        return true
    end
    local canImport, importErr = canCarry(src, policy.item, amount)
    if not canImport then
        return false, importErr
    end
    return lock({ playerKey(src) }, function()
        return physicalCashCredit(src, policy, account, amount, 'legacy-balance-migration')
    end)
end

-- Shop stock is only ever legitimately mutated by buyItem()'s direct
-- shop.stock manipulation (paid, price-checked) -- every OTHER write path
-- (generic transfer, the ox adapter, and anything added later) funnels
-- through addTo/removeFrom, so the read-only guard lives here once instead
-- of being re-asserted (and risking drifting error strings) at every caller.
local function addTo(inventoryKey, name, amount, slot, metadata, reason, exactSlot, rotated)
    local inv = getInventory(inventoryKey)
    if not inv then
        return false, 'inventory not found'
    end
    if inv.type == 'shop' then
        return false, 'shop inventory is read only'
    end
    if inv.type == 'player' then
        local ok, err = addPlayer(inv.source, name, amount, slot, metadata, reason, exactSlot, rotated)
        return ok, err
    end
    return addSecondary(inv, name, amount, slot, metadata, exactSlot, rotated)
end

function ext.restoreRemoved(inventoryKey, slot, removed)
    local inv = getInventory(inventoryKey)
    if not inv then return false, 'inventory not found' end
    local original = inventory.copy(removed)
    local remaining = inv.items[slot]
    original.slot = slot
    original.amount = original.amount + (remaining and remaining.amount or 0)
    if inv.type == 'player' then
        return playerSetPath(inv.source, { 'items', slot }, original)
    end
    inv.items[slot] = original
    return true
end

---Removes `amount` from `slot` of any inventory.
---
---`(ok, err, removed)` on BOTH branches -- callers read the removed item from
---the third slot, and a two-value branch here silently hands them an error
---message where the item should be.
---@param inventoryKey string Inventory key.
---@param slot integer
---@param amount integer|nil Defaults to the whole stack.
---@return boolean ok
---@return string|nil err
---@return table|nil removed
local function removeFrom(inventoryKey, slot, amount)
    local inv = getInventory(inventoryKey)
    if not inv then
        return false, 'inventory not found'
    end
    if inv.type == 'shop' then
        return false, 'shop items must be purchased'
    end
    if inv.type == 'player' then
        return removePlayer(inv.source, slot, amount)
    end
    return removeSecondary(inv, slot, amount)
end

-- Mirrors ox_inventory/modules/hooks/server.lua. Hooks are kept in registration
-- order per event; every payload carries `source` and uses ox shapes (slot
-- tables, ox inventory ids). Kora's own keys travel as extra fields
-- (`fromKey`, `toKey`, `inventoryKey`). First-party `kora_*` resources that
-- predate this engine keep receiving kora keys in the id fields unless they
-- pass `koraKeys = false`; anyone else can opt in with `koraKeys = true`.

---ox-format inventory id for a kora inventory record: the server id for a
---player, the bare id for stash/drop/shop/etc. (`trunk`/`glove` + plate, as ox).
---@param inv table|nil
---@param inventoryKey string|nil
---@return string|number|nil
local function oxInventoryId(inv, inventoryKey)
    if inv and inv.id ~= nil then
        if inv.type == 'player' then
            return tonumber(inv.source) or tonumber(inv.id) or inv.id
        elseif inv.type == 'trunk' then
            return 'trunk' .. tostring(inv.id)
        elseif inv.type == 'glovebox' then
            return 'glove' .. tostring(inv.id)
        end
        return inv.id
    end
    if type(inventoryKey) ~= 'string' then
        return inventoryKey
    end
    local kind, id = inventoryKey:match('^([^:]+):(.+)$')
    if kind == 'player' then
        return tonumber(id) or id
    elseif kind == 'trunk' then
        return 'trunk' .. id
    elseif kind == 'glovebox' then
        return 'glove' .. id
    end
    return id or inventoryKey
end

---ox-shaped slot table (`name`, `count`, `metadata`, `slot`, `weight`...) for a
---kora item record. Always a detached copy.
---@param item table|nil
---@param slot integer|nil
---@param count integer|nil overrides the stack count (a partial move)
---@return table|nil
local function oxSlot(item, slot, count)
    if type(item) ~= 'table' then
        return nil
    end
    local metadata = inventory.copy(item.info or item.metadata or {})
    local out = {
        name = item.name,
        label = item.label,
        count = count or item.amount or item.count,
        metadata = metadata,
        slot = slot or item.slot,
        stack = not item.unique,
    }
    local single = inventory.copy(item)
    single.amount = out.count
    out.weight = inventory.itemWeight(single)
    return out
end

local function hookLegacyKeys(hook)
    local flag = hook.options.koraKeys
    if flag ~= nil then
        return flag == true
    end
    return type(hook.owner) == 'string' and hook.owner:sub(1, 5) == 'kora_'
end

local function hookItemFilter(filter, item, secondItem)
    local name = type(item) == 'table' and item.name or item
    if not name or not filter[name] then
        if type(secondItem) ~= 'table' or not filter[secondItem.name] then
            return false
        end
    end
    return true
end

local function matchesPattern(value, pattern)
    if value == nil then
        return false
    end
    local ok, found = pcall(string.match, tostring(value), pattern)
    return ok and found ~= nil
end

local function hookInventoryFilter(filter, _, payload, fromInventory, toInventory)
    if #filter > 0 then
        for i = 1, #filter do
            if matchesPattern(fromInventory, filter[i]) or matchesPattern(toInventory, filter[i]) then
                return true
            end
        end
        return false
    end
    -- kora's map form: exact inventory key (or ox id) => true
    for _, candidate in ipairs({
        payload.fromKey or false,
        payload.toKey or false,
        payload.inventoryKey or false,
        fromInventory or false,
        toInventory or false,
    }) do
        if candidate ~= false and filter[candidate] then
            return true
        end
    end
    return false
end

local function hookTypeFilter(filter, hook, payload)
    local kind = payload.inventoryType or payload.shopType or payload.fromType
    if kind ~= nil and filter[kind] then
        return true
    end
    -- kora's old swapItems filter also matched the destination type.
    return hookLegacyKeys(hook) and payload.toType ~= nil and filter[payload.toType] or false
end

local function schedulePostEvents(handle, success, payload)
    local ids = handle and handle.ids
    if not ids or #ids == 0 or handle.finished then
        return
    end
    handle.finished = true
    local function fire()
        payload.hookId = nil
        for i = 1, #ids do
            TriggerEvent(ids[i], success, payload)
        end
    end
    if SetTimeout then
        SetTimeout(50, fire)
    else
        fire()
    end
end

---Settle the post-event of a hook run: `TriggerEvent(hookId, success, payload)`
---for each hook that ran, as ox does when the guarded action finishes.
---@param handle table|nil third return value of runHooks
---@param success boolean
function finishHooks(handle, success)
    if handle then
        schedulePostEvents(handle, success and true or false, handle.payload)
    end
end

---Run the `name` hooks. `src` is stamped onto `payload.source` and also passed
---as the callback's second argument. `false` cancels (a string cancels with
---that reason, kora's older convention, honoured only for hooks in kora-keys
---mode: kora_* owners or `koraKeys = true`; in ox only `false` cancels); only `createItem` takes a returned
---table, which replaces `payload.metadata`.
---@return boolean ok
---@return string|nil err
---@return table handle pass to finishHooks when the guarded action ends
function runHooks(name, src, payload)
    payload.source = payload.source or src
    local handle = { ids = {}, payload = payload }
    local list = hooks[name]
    if not list then
        return true, nil, handle
    end
    local fromInventory = payload.fromInventory ~= nil and tostring(payload.fromInventory)
        or payload.inventoryId ~= nil and tostring(payload.inventoryId)
        or payload.shopType ~= nil and tostring(payload.shopType)
        or nil
    local toInventory = payload.toInventory ~= nil and tostring(payload.toInventory) or nil
    -- Snapshot: a hook may register or remove hooks while it runs.
    local snapshot = {}
    for i = 1, #list do
        snapshot[i] = list[i]
    end
    for _, hook in ipairs(snapshot) do
        local filter = hook.options
        local match = true
        if filter.itemFilter then
            match = hookItemFilter(
                filter.itemFilter,
                payload.fromSlot or payload.item or payload.itemName or payload.recipe,
                payload.toSlot
            )
        end
        if match and filter.inventoryFilter then
            match = hookInventoryFilter(filter.inventoryFilter, hook, payload, fromInventory, toInventory)
        end
        if match and filter.typeFilter then
            match = hookTypeFilter(filter.typeFilter, hook, payload)
        end
        if match then
            payload.hookId = hook.id
            if filter.print then
                Kora.logging.info('hooks.triggering', 'Triggering event hook', { hookId = hook.id })
            end
            handle.ids[#handle.ids + 1] = hook.id
            if hook.callback then
                local view = payload
                if hookLegacyKeys(hook) then
                    view = {}
                    for k, v in pairs(payload) do
                        view[k] = v
                    end
                    if payload.fromKey ~= nil then view.fromInventory = payload.fromKey end
                    if payload.toKey ~= nil then view.toInventory = payload.toKey end
                    if payload.inventoryKey ~= nil then view.inventoryId = payload.inventoryKey end
                end
                local ok, result = pcall(hook.callback, view, src)
                if not ok then
                    Kora.logging.warn('hooks.callback_failed', 'Event hook callback failed', { hookId = hook.id, error = tostring(result) })
                elseif name == 'createItem' then
                    if type(result) == 'table' then
                        payload.metadata = result
                    end
                elseif result == false or (type(result) == 'string' and hookLegacyKeys(hook)) then
                    if filter.print then
                        Kora.logging.warn('hooks.rejected_action', 'Event hook rejected the action', { hookId = hook.id })
                    end
                    local reason = type(result) == 'string' and result or 'action denied by hook'
                    schedulePostEvents(handle, false, payload)
                    return false, reason, handle
                end
            end
        end
    end
    payload.hookId = nil
    return true, nil, handle
end

---ox `createItem` hook. Fires when an item is newly created in an inventory
---(public AddItem paths and shop purchases; never for moves, swaps, gives or
---rollbacks). Payload follows ox: { inventoryId, item (ox item definition),
---metadata, count, resource }. A returned table replaces the metadata; any
---other return (including `false`) leaves creation untouched, as in ox.
---@return boolean ok always true (kept for the existing call sites)
---@return table metadata
local function createItemHook(src, inventoryKey, name, amount, metadata)
    if not hooks.createItem or #hooks.createItem == 0 then
        return true, metadata
    end
    local def = itemDef(name)
    local inv = inventories[inventoryKey]
    local payload = {
        inventoryId = oxInventoryId(inv, inventoryKey),
        inventoryKey = inventoryKey,
        itemName = type(name) == 'string' and name:lower() or name,
        item = def and inventory.toOxItemDef(def, name) or { name = name },
        metadata = inventory.copy(metadata or {}),
        count = amount,
        resource = GetInvokingResource() or resourceName,
    }
    local _, _, handle = runHooks('createItem', src, payload)
    finishHooks(handle, true)
    return true, payload.metadata
end

local function shopAccount(shop)
    return shop.currency == 'money' and 'cash' or shop.currency
end

---Advisory affordability check made before the buyItem hook (ox runs the hook
---after it too). It never charges; removeMoney stays the authority.
---@return boolean affordable
---@return string|nil err
local function canAffordPurchase(src, shop, total)
    if total <= 0 then
        return true
    end
    local okCall, balance = pcall(function()
        return exports.kora_core:getMoney(src, shopAccount(shop))
    end)
    if okCall and type(balance) == 'number' and balance < total then
        return false, 'insufficient funds'
    end
    return true
end

---Give a charged purchase back in full (ignoreTax, so no tax is skimmed off the
---refund). A failed refund is logged loudly because money would be lost.
local function refundPurchase(src, shop, total)
    if total <= 0 then
        return true
    end
    local refunded = exports.kora_core:addMoney(src, shopAccount(shop), total, 'kora_inventory-refund', true)
    if not refunded then
        Kora.logging.error('shop.refund_failed', 'Purchase refund failed', { total = tonumber(total), playerId = src })
    end
    return refunded and true or false
end

---ox `buyItem` hook, run after the purchase is validated and affordable but
---BEFORE the payment is taken. Returns false + reason to cancel (nothing was
---charged); otherwise the caller charges and reports through finishHooks.
---@return boolean ok
---@return string|nil err
---@return table|nil handle
local function buyItemHook(src, shop, slot, item, count, price, metadata)
    local fromSlot = oxSlot(item, slot, item.amount)
    fromSlot.price = price
    fromSlot.currency = shop.currency or 'money'
    return runHooks('buyItem', src, {
        shopType = shop.id,
        shopId = shop.id,
        toInventory = src,
        fromSlot = fromSlot,
        itemName = item.name,
        metadata = inventory.copy(metadata or {}),
        count = count,
        price = price,
        totalPrice = price * count,
        currency = shop.currency or 'money',
        fromKey = shop.key,
        toKey = playerKey(src),
    })
end

local function close(src, reason)
    local session = sessions[src]
    if not session then
        return false
    end
    sessions[src] = nil
    TriggerClientEvent('kora_inventory:client:sessionClosed', src, session.token, reason or 'closed')
    TriggerEvent('kora_inventory:server:sessionClosed', src, session, reason or 'closed')
    return true
end

---Closes every open session whose secondary inventory is `invKey`, e.g. after
---a stash's policy or block state changes underneath whoever has it open.
local function closeSessionsFor(invKey, reason)
    for src, session in pairs(sessions) do
        if session.secondary == invKey then close(src, reason) end
    end
end

---Remove an exhausted ground drop and its client-side representation.
---
---Drops are temporary inventories, but their bag props live on every client.
---Keeping this in the mutation funnel (rather than only in `dropTake`) makes
---the ordinary two-panel transfer path clean up the prop as well.
---@param inv table
---@param src integer|nil
local function removeEmptyDrop(inv, src)
    if inv.type ~= 'drop' or next(inv.items) then
        return false
    end

    if inventory.persistence and inventory.persistence.delete then
        inventory.persistence.delete(inv.type, inv.id)
    end
    inventories[inv.key] = nil
    TriggerClientEvent('kora_inventory:client:dropRemoved', -1, inv.id)
    if src then
        close(src, 'drop empty')
    end
    return true
end

local function open(src, secondaryKey, opts)
    close(src, 'replaced')
    local primary = playerKey(src)
    local second = getInventory(secondaryKey)
    if not second then
        return false, 'inventory not found'
    end
    local ok, err = canAccess(src, second, opts)
    if not ok then
        return false, err
    end
    local hookOK, hookErr, hookHandle
    if second.type == 'shop' then
        -- ox fires openShop (not openInventory) for shops.
        local shopItems = {}
        for slot, item in pairs(second.stock or second.items or {}) do
            shopItems[slot] = oxSlot(item, slot)
            shopItems[slot].price = item.price
        end
        hookOK, hookErr, hookHandle = runHooks('openShop', src, {
            shopId = second.id,
            shopType = second.id,
            label = second.label,
            slots = second.slots,
            items = shopItems,
            groups = inventory.copy(second.groups),
            coords = inventory.copy(second.coords),
            distance = second.distance,
            inventoryKey = secondaryKey,
        })
    else
        hookOK, hookErr, hookHandle = runHooks('openInventory', src, {
            inventoryId = oxInventoryId(second, secondaryKey),
            inventoryKey = secondaryKey,
            inventoryType = second.type,
        })
    end
    if not hookOK then
        return false, hookErr
    end
    finishHooks(hookHandle, true)
    local token = ('%s:%d:%d'):format(src, now(), math.random(100000, 999999))
    sessions[src] = { token = token, primary = primary, secondary = secondaryKey, expires = now() + config.sessionTtl }
    local payload = {
        token = token,
        primary = view(primary, src),
        secondary = view(secondaryKey, src),
        expires = sessions[src].expires,
    }
    TriggerClientEvent('kora_inventory:client:sessionOpened', src, payload)
    TriggerEvent('kora_inventory:server:sessionOpened', src, payload)
    return true, payload
end

-- A player opening their own inventory is a one-panel session. Treating the
-- primary player view as its own secondary would render it twice and would
-- accidentally make self-transfers look like cross-inventory operations.
local function openSelf(src)
    close(src, 'replaced')
    local primary = playerKey(src)
    if not getInventory(primary) then
        return false, 'player inventory not found'
    end
    local token = ('%s:%d:%d'):format(src, now(), math.random(100000, 999999))
    sessions[src] = { token = token, primary = primary, secondary = nil, expires = now() + config.sessionTtl }
    local payload = { token = token, primary = view(primary, src), secondary = nil, expires = sessions[src].expires }
    TriggerClientEvent('kora_inventory:client:sessionOpened', src, payload)
    TriggerEvent('kora_inventory:server:sessionOpened', src, payload)
    return true, payload
end

local function validSession(src, token, fromKey, toKey, expectedFrom, expectedTo)
    -- Keep the inventory slots nil on failure; callers read the reason as the third value.
    local session = sessions[src]
    if not session or token ~= session.token then
        return nil, nil, 'invalid session'
    end
    -- Cuffed after the inventory was opened: nothing moves, drops or is used.
    if isCuffed(src) then
        close(src, 'cuffed')
        notifyCuffedBlocked(src)
        return nil, nil, 'you cannot use inventories while cuffed'
    end
    -- Downed after the inventory was opened: the client closes its panel, but
    -- a lost close (or a modified client) must not keep moving/dropping/giving.
    if isDowned(src) then
        close(src, 'downed')
        notifyDownedBlocked(src)
        return nil, nil, 'you cannot use inventories while downed'
    end
    if now() > session.expires then
        close(src, 'expired')
        return nil, nil, 'session expired'
    end
    -- The lease is an idle timeout, not a hard stop: every request that reaches
    -- validation (even one refused below) shows the player is still using it, so
    -- an inventory in use never expires under their hands mid-drag or mid-purchase.
    if config.sessionSliding ~= false then
        session.expires = now() + config.sessionTtl
    end
    if
        (fromKey ~= session.primary and fromKey ~= session.secondary)
        or (toKey ~= session.primary and toKey ~= session.secondary)
    then
        return nil, nil, 'inventory not in session'
    end
    local from, to = getInventory(fromKey), getInventory(toKey)
    local ok, err = canAccess(src, from)
    if not ok then
        close(src, err)
        return nil, nil, err
    end
    ok, err = canAccess(src, to)
    if not ok then
        close(src, err)
        return nil, nil, err
    end
    if expectedFrom ~= nil and tonumber(expectedFrom) ~= revision(fromKey) then
        return nil, nil, 'stale source inventory'
    end
    if expectedTo ~= nil and tonumber(expectedTo) ~= revision(toKey) then
        return nil, nil, 'stale target inventory'
    end
    return session, from, to
end

---Why `item` may not be placed into `inv` (a portable container into itself
---or into another container), or nil when it may.
local function containerRefusal(item, inv)
    local containerApi = KoraInventory.containers
    if
        not item
        or not inv
        or inv.type ~= 'container'
        or not containerApi
        or not containerApi.isPortableItem
        or not containerApi.isPortableItem(item)
    then
        return nil
    end
    local info = item.info or item.metadata or {}
    if info.containerId and tostring(info.containerId) == tostring(inv.id) then
        return 'a container cannot be stored inside itself'
    end
    if not containerApi.allowNested(item) then
        return 'portable containers cannot be stored in another container'
    end
    return nil
end

local function transfer(src, request)
    if type(request) ~= 'table' then
        return false, 'invalid request'
    end
    local fromKey, toKey = request.fromInventory, request.toInventory
    local _, from, to = validSession(src, request.token, fromKey, toKey, request.fromRevision, request.toRevision)
    if not from then
        return false, to
    end
    if from.type == 'shop' then
        return false, 'shop items must be purchased'
    end
    if to.type == 'shop' then
        return false, 'shop inventory is read only'
    end
    local fromSlot, toSlot = math.floor(tonumber(request.fromSlot) or 0), tonumber(request.toSlot)
    local rotated = request.rotated
    local toColumns = grid and grid.columns(to)
    local shapedMove = toColumns or grid and grid.columns(from)
    if shapedMove and (tonumber(request.fromRevision) == nil or tonumber(request.toRevision) == nil) then
        return false, 'missing inventory revision'
    end
    if rotated ~= nil and type(rotated) ~= 'boolean' then
        return false, 'invalid rotation'
    end
    local item = from.items[fromSlot]
    local amount = inventory.amount(request.amount, item and item.amount)
    if not item or not amount or amount > item.amount then
        return false, 'invalid item amount'
    end
    if toSlot then
        toSlot = math.floor(toSlot)
        if toSlot < 1 or toSlot > to.slots then
            return false, 'invalid target slot'
        end
    end
    -- Dropped back on its own slot: nothing to move. Answer ok at once, before
    -- hooks and locks, so a no-op can never hold the client's request open.
    local rotateInPlace = toColumns and fromKey == toKey and toSlot == fromSlot and rotated ~= nil
    if fromKey == toKey and toSlot == fromSlot and not rotateInPlace then
        return true, { fromRevision = revision(fromKey), toRevision = revision(toKey) }
    end
    if rotateInPlace and amount ~= item.amount then
        return false, 'cannot rotate part of a stack'
    end
    -- A spoiled item is converted/removed instead of moved; the committed
    -- change is broadcast, so the client re-syncs from the patch.
    local decayRuntime = inventory.decayRuntime
    if decayRuntime and (decayRuntime.guard(fromKey, fromSlot, src) or (toSlot and decayRuntime.guard(toKey, toSlot, src))) then
        return false, 'item has spoiled'
    end
    local ownKey = playerKey(src)
    if (fromKey == ownKey and isSlotBusy(src, fromSlot)) or (toKey == ownKey and isSlotBusy(src, toSlot)) then
        notifyBusyBlocked(src)
        return false, BUSY_ERROR
    end
    local nestRefusal = containerRefusal(item, to)
    if nestRefusal then
        return false, nestRefusal
    end
    -- Kora's own event payload (itemsMoved subscribers); the ox hook payload
    -- below is built separately.
    local payload = {
        action = 'swapItems',
        fromInventory = fromKey,
        toInventory = toKey,
        fromType = from.type,
        toType = to.type,
        fromSlot = fromSlot,
        toSlot = toSlot,
        itemName = item.name,
        count = amount,
        metadata = inventory.copy(item.info),
    }
    local hookTarget = not rotateInPlace and toSlot and to.items[toSlot] or nil
    local hookStacks = hookTarget
        and hookTarget.name == item.name
        and not hookTarget.unique
        and not item.unique
        and inventory.sameInfo(hookTarget.info, item.info)
    local hookOK, hookErr, hookHandle = runHooks('swapItems', src, {
        action = hookTarget and (hookStacks and 'stack' or 'swap') or 'move',
        fromInventory = oxInventoryId(from, fromKey),
        fromType = from.type,
        fromSlot = oxSlot(item, fromSlot),
        toInventory = oxInventoryId(to, toKey),
        toType = to.type,
        toSlot = hookTarget and oxSlot(hookTarget, toSlot) or toSlot,
        count = amount,
        itemName = item.name,
        fromKey = fromKey,
        toKey = toKey,
    })
    if not hookOK then
        recordAudit('transfer-rejected', src, { reason = hookErr, item = item.name })
        return false, hookErr
    end
    local committed, committedResult, committedExtra = lock({ fromKey, toKey }, function()
        -- Revalidate inside the critical section; every external request carries revisions.
        local session, currentFrom, currentTo =
            validSession(src, request.token, fromKey, toKey, request.fromRevision, request.toRevision)
        if not session then
            return false, 'stale session'
        end
        local currentItem = currentFrom.items[fromSlot]
        if not currentItem then
            return false, 'source item changed'
        end
        local function commitBoth()
            bump(fromKey)
            if toKey ~= fromKey then
                bump(toKey)
            end
            broadcast(fromKey)
            if toKey ~= fromKey then
                broadcast(toKey)
            end
        end
        if rotateInPlace then
            local turned = inventory.copy(currentItem)
            local free = ext.placement(currentFrom, turned, fromSlot, 1, rotated, fromSlot)
            if #free == 0 then return false, 'no free slot' end
            if currentFrom.type == 'player' then
                local ok, err = playerSetPath(currentFrom.source, { 'items', fromSlot }, turned)
                if not ok then return false, err end
            else
                currentFrom.items[fromSlot] = turned
            end
            commitBoth()
            return true, { fromRevision = revision(fromKey), toRevision = revision(toKey) }
        end
        local orientation = rotated
        if orientation == nil then orientation = currentItem.gridRotated end
        local target = toSlot and currentTo.items[toSlot] or nil
        local stacks = target
            and target.name == currentItem.name
            and not target.unique
            and not currentItem.unique
            and inventory.sameInfo(target.info, currentItem.info)

        -- An occupied non-stack target is a true slot swap. Partial amounts
        -- cannot replace an unrelated occupied slot, and each side must still
        -- respect its own weight cap after the exchange.
        if target and not stacks then
            if amount ~= currentItem.amount then
                return false, 'cannot partially swap occupied slots'
            end
            if shapedMove and (currentItem.unique and currentItem.amount > 1 or target.unique and target.amount > 1) then
                return false, 'cannot swap a legacy stack of unique items'
            end
            -- A swap also moves the target into the source inventory, so the
            -- portable-container rule applies to that direction too (e.g. a
            -- backpack swapped into its own open container).
            local swapRefusal = containerRefusal(currentItem, currentTo) or containerRefusal(target, currentFrom)
            if swapRefusal then
                return false, swapRefusal
            end
            if fromKey ~= toKey then
                local fromWeight = inventory.totalWeight(currentFrom.items)
                    - inventory.itemWeight(currentItem)
                    + inventory.itemWeight(target)
                local toWeight = inventory.totalWeight(currentTo.items)
                    - inventory.itemWeight(target)
                    + inventory.itemWeight(currentItem)
                if fromWeight > currentFrom.maxWeight or toWeight > currentTo.maxWeight then
                    return false, 'over weight'
                end
            end
            local sourceOK, sourceErr, sourceItem = removeFrom(fromKey, fromSlot, currentItem.amount)
            if not sourceOK then
                return false, sourceErr
            end
            local targetOK, targetErr, targetItem = removeFrom(toKey, toSlot, target.amount)
            if not targetOK then
                if grid and grid.enabled() then
                    ext.restoreRemoved(fromKey, fromSlot, sourceItem)
                else
                    addTo(fromKey, sourceItem.name, sourceItem.amount, fromSlot, sourceItem.info, 'swap-rollback')
                end
                return false, targetErr
            end
            local placeSource, placeSourceErr =
                addTo(toKey, sourceItem.name, sourceItem.amount, toSlot, sourceItem.info, 'swap', toColumns ~= nil, orientation)
            if not placeSource then
                if grid and grid.enabled() then
                    ext.restoreRemoved(toKey, toSlot, targetItem)
                    ext.restoreRemoved(fromKey, fromSlot, sourceItem)
                else
                    addTo(toKey, targetItem.name, targetItem.amount, toSlot, targetItem.info, 'swap-rollback')
                    addTo(fromKey, sourceItem.name, sourceItem.amount, fromSlot, sourceItem.info, 'swap-rollback')
                end
                return false, placeSourceErr
            end
            local placeTarget, placeTargetErr =
                addTo(fromKey, targetItem.name, targetItem.amount, fromSlot, targetItem.info, 'swap',
                    grid and grid.columns(currentFrom) ~= nil, targetItem.gridRotated)
            if not placeTarget then
                removeFrom(toKey, toSlot, sourceItem.amount)
                if grid and grid.enabled() then
                    ext.restoreRemoved(toKey, toSlot, targetItem)
                    ext.restoreRemoved(fromKey, fromSlot, sourceItem)
                else
                    addTo(toKey, targetItem.name, targetItem.amount, toSlot, targetItem.info, 'swap-rollback')
                    addTo(fromKey, sourceItem.name, sourceItem.amount, fromSlot, sourceItem.info, 'swap-rollback')
                end
                return false, placeTargetErr
            end
            commitBoth()
            recordAudit('swap', src, { from = fromKey, to = toKey, source = sourceItem.name, target = targetItem.name })
            TriggerEvent('kora_inventory:server:itemsMoved', src, payload)
            return true, { fromRevision = revision(fromKey), toRevision = revision(toKey) }
        end
        local removedOK, removedErr, removed = removeFrom(fromKey, fromSlot, amount)
        if not removedOK then
            return false, removedErr
        end
        local addedOK, addedErr = addTo(toKey, removed.name, amount, toSlot, removed.info, 'transfer', toSlot ~= nil, orientation)
        if not addedOK then
            if grid and grid.enabled() then
                ext.restoreRemoved(fromKey, fromSlot, removed)
            else
                addTo(fromKey, removed.name, amount, fromSlot, removed.info, 'transfer-rollback')
            end
            return false, addedErr
        end
        commitBoth()
        recordAudit('transfer', src, { from = fromKey, to = toKey, item = removed.name, amount = amount })
        TriggerEvent('kora_inventory:server:itemsMoved', src, payload)
        local result = { fromRevision = revision(fromKey), toRevision = revision(toKey) }
        removeEmptyDrop(currentFrom, src)
        return true, result
    end)
    finishHooks(hookHandle, committed == true)
    return committed, committedResult, committedExtra
end

-- UI actions are intentionally narrower than arbitrary exports. Each one
-- starts from the current server-issued session, derives every inventory key
-- from it, and checks the revision supplied by the client mirror.
local function intentUse(src, request)
    local session = sessions[src]
    if not session or type(request.payload) ~= 'table' then
        return false, 'invalid session action'
    end
    if request.payload.inventory and request.payload.inventory ~= session.primary then
        return false, 'items can only be used from your inventory'
    end
    local _, primary = validSession(
        src,
        request.token,
        session.primary,
        session.primary,
        request.primaryRevision,
        request.primaryRevision
    )
    if not primary then
        return false, 'stale inventory'
    end
    local slot = math.floor(tonumber(request.payload.slot) or 0)
    if slot < 1 or not primary.items[slot] then
        return false, 'invalid item slot'
    end
    -- Do not hold the session lock while a useable runs. Its handler commonly
    -- calls AddItem/RemoveItem through this resource's exports; FXServer may
    -- invoke that export in a distinct coroutine, where a held lock becomes
    -- a false "inventory busy" rejection.
    local currentSession, current = validSession(
        src,
        request.token,
        session.primary,
        session.primary,
        request.primaryRevision,
        request.primaryRevision
    )
    if not currentSession or not current then
        return false, 'stale inventory'
    end
    local item = current.items[slot]
    if not item then
        return false, 'invalid item slot'
    end
    -- Captured before useItem() runs: a successful use can consume the item
    -- (or the whole stack), so `current.items[slot]` may be gone afterwards.
    local itemName, preventClose = item.name, item.preventClose == true
    local ok, err = useItem(src, slot)
    if not ok then
        return false, err or 'item cannot be used'
    end
    recordAudit('use', src, { item = itemName, slot = slot })
    return true, { preventClose = preventClose }
end

---Next numeric drop id not already in use. With persistDrops on, restored
---drops keep ids from the previous run while the counter restarts at 1, and
---secondary() returns an existing record unchanged -- the new drop's items
---would be lost.
local function reserveDropId()
    local id = nextDropId
    while inventories[key('drop', id)] do
        id = id + 1
    end
    nextDropId = id + 1
    return id
end

---Nearest live ground drop within config.drops.mergeRadius of `coords` that
---can take `name` x `amount`, so several drops in one spot share one bag.
---Returns the inventory key, or nil when merging is off or nothing fits.
local function findMergeDrop(src, coords, name, amount, metadata)
    local radius = tonumber(config.drops and config.drops.mergeRadius) or 0
    if radius <= 0 then return nil end
    local bestKey, bestDistance
    for inventoryKey, inv in pairs(inventories) do
        if inv.type == 'drop' and inv.coords and not inv.blocked and sameDropBucket(src, inv) then
            local dx, dy, dz = coords.x - inv.coords.x, coords.y - inv.coords.y, coords.z - inv.coords.z
            local distance = math.sqrt(dx * dx + dy * dy + dz * dz)
            if distance <= radius and (not bestDistance or distance < bestDistance)
                and canAddToInventory(inventoryKey, name, amount, nil, metadata) then
                bestKey, bestDistance = inventoryKey, distance
            end
        end
    end
    return bestKey
end

local function intentDrop(src, request)
    local session = sessions[src]
    if not session or type(request.payload) ~= 'table' then
        return false, 'invalid session action'
    end
    if request.payload.inventory and request.payload.inventory ~= session.primary then
        return false, 'items can only be dropped from your inventory'
    end
    local _, primary = validSession(
        src,
        request.token,
        session.primary,
        session.primary,
        request.primaryRevision,
        request.primaryRevision
    )
    if not primary then
        return false, 'stale inventory'
    end
    local slot = math.floor(tonumber(request.payload.slot) or 0)
    local item = primary.items[slot]
    local amount = inventory.amount(request.payload.amount, item and item.amount)
    if not item or not amount or amount > item.amount then
        return false, 'invalid item amount'
    end
    if isSlotBusy(src, slot) then
        notifyBusyBlocked(src)
        return false, BUSY_ERROR
    end
    local ped = GetPlayerPed(src)
    if not ped or ped == 0 then
        return false, 'player entity unavailable'
    end

    local coords = GetEntityCoords(ped)
    local mergeKey = findMergeDrop(src, coords, item.name, amount, item.info)
    local lockKeys = { session.primary }
    if mergeKey then lockKeys[2] = mergeKey end

    return lock(lockKeys, function()
        local current = getInventory(session.primary)
        if not current or revision(session.primary) ~= tonumber(request.primaryRevision) then
            return false, 'stale inventory'
        end
        local target = mergeKey and getInventory(mergeKey)
        if target and (target.type ~= 'drop' or target.blocked
            or not canAddToInventory(mergeKey, item.name, amount, nil, item.info)) then
            target = nil
        end
        if target then
            -- Merge into the bag already on the ground instead of creating another one.
            local mergeOK, mergeErr, mergeHandle = runHooks('swapItems', src, {
                action = 'move',
                fromInventory = src,
                fromType = 'player',
                fromSlot = oxSlot(current.items[slot] or item, slot),
                toInventory = target.id,
                toType = 'drop',
                count = amount,
                itemName = item.name,
                fromKey = session.primary,
                toKey = mergeKey,
            })
            if not mergeOK then
                return false, mergeErr
            end
            local takenOK, takenErr, taken = removePlayer(src, slot, amount)
            if not takenOK then
                finishHooks(mergeHandle, false)
                return false, takenErr
            end
            local addedOK, addedErr = addSecondary(target, taken.name, taken.amount, nil, taken.info)
            if not addedOK then
                if grid and grid.enabled() then
                    ext.restoreRemoved(session.primary, slot, taken)
                else
                    addPlayer(src, taken.name, taken.amount, slot, taken.info, 'drop-rollback')
                end
                finishHooks(mergeHandle, false)
                return false, addedErr
            end
            finishHooks(mergeHandle, true)
            bump(mergeKey)
            broadcast(mergeKey)
            bump(session.primary)
            broadcast(session.primary)
            recordAudit('drop', src, { id = target.id, item = taken.name, amount = amount, merged = true })
            return true, target.id
        end
        -- ox: a new ground drop is a 'move' to 'newdrop' carrying the id the
        -- drop will get. The id is reserved here so the hook sees the real one.
        local dropId = reserveDropId()
        local dropOK, dropErr, dropHandle = runHooks('swapItems', src, {
            action = 'move',
            fromInventory = src,
            fromType = 'player',
            fromSlot = oxSlot(current.items[slot] or item, slot),
            toInventory = 'newdrop',
            toType = 'drop',
            toSlot = 1,
            count = amount,
            dropId = dropId,
            itemName = item.name,
            fromKey = session.primary,
            toKey = key('drop', dropId),
        })
        if not dropOK then
            return false, dropErr
        end
        local removedOK, removedErr, removed = removePlayer(src, slot, amount)
        if not removedOK then
            finishHooks(dropHandle, false)
            return false, removedErr
        end
        removed.slot = 1
        local id = dropCreate(coords, { [1] = removed }, GetPlayerRoutingBucket(src), dropId)
        finishHooks(dropHandle, true)
        bump(session.primary)
        broadcast(session.primary)
        recordAudit('drop', src, { id = id, item = removed.name, amount = amount })
        return true, id
    end)
end

-- Locale lookup that also substitutes %{...} placeholders itself, in case the
-- locale helper leaves them as-is.
function ext.langFormat(langKey, vars)
    return (tostring(Kora.lang(langKey, vars)):gsub('%%{(%w+)}', function(k) return tostring(vars[k] or '') end))
end

-- Toast both players after a committed give (Config.kora_inventory.giveNotify).
local function notifyGive(src, target, name, amount)
    if config.giveNotify == false or not Kora.notify or not Kora.lang then
        return
    end
    local def = itemDef(name)
    local vars = { amount = amount, item = def and def.label or tostring(name) }
    local title = Kora.lang('inventory.title')
    Kora.bridge.sendNotify(src, { title = title, message = ext.langFormat('inventory.gave_item', vars), type = 'success' })
    Kora.bridge.sendNotify(target, { title = title, message = ext.langFormat('inventory.received_item', vars), type = 'success' })
end

-- Toast the buyer after a committed shop purchase (Config.kora_inventory.purchaseNotify):
-- what they bought, how many, and what was charged to which account.
local function formatPrice(value)
    value = tonumber(value) or 0
    local text = value % 1 == 0 and ('%d'):format(value) or ('%.2f'):format(value)
    local int, rest = text:match('^(%d+)(.*)$')
    if not int then
        return text
    end
    return int:reverse():gsub('(%d%d%d)', '%1,'):reverse():gsub('^,', '') .. rest
end

local function notifyPurchase(src, shop, name, amount, total)
    if config.purchaseNotify == false or not Kora.notify or not Kora.lang then
        return
    end
    local def = itemDef(name)
    local account = shopAccount(shop)
    local accountLabel = Kora.lang('inventory.account_' .. tostring(account))
    if accountLabel == 'inventory.account_' .. tostring(account) then
        accountLabel = tostring(account)
    end
    local vars = {
        amount = amount,
        item = def and def.label or tostring(name),
        price = formatPrice(total),
        account = accountLabel,
    }
    local langKey = (tonumber(total) or 0) > 0 and 'inventory.purchased_item' or 'inventory.purchased_item_free'
    local message = ext.langFormat(langKey, vars)
    Kora.bridge.sendNotify(src, { title = Kora.lang('inventory.title'), message = message, type = 'success' })
end

-- Giving is deliberately a separate intent from an inventory transfer.  The
-- recipient is never made a browser-visible inventory: the client resolves a
-- nearby ped locally, then the server verifies that player again immediately
-- before committing a two-player transaction.
local function intentGive(src, request)
    local session = sessions[src]
    if not session or type(request.payload) ~= 'table' then
        return false, 'invalid session action'
    end
    if request.payload.inventory and request.payload.inventory ~= session.primary then
        return false, 'items can only be given from your inventory'
    end

    local target = math.floor(tonumber(request.payload.target) or 0)
    if target < 1 or target == src or not playerData(target) then
        return false, 'invalid give recipient'
    end
    if not sameBucket(src, target) then
        return false, 'different routing bucket'
    end
    local targetPed = GetPlayerPed(target)
    if
        not targetPed
        or targetPed == 0
        or not Kora.distance.player(src, GetEntityCoords(targetPed), config.interactionDistance)
    then
        return false, 'recipient is too far away'
    end

    local _, primary = validSession(
        src,
        request.token,
        session.primary,
        session.primary,
        request.primaryRevision,
        request.primaryRevision
    )
    if not primary then
        return false, 'stale inventory'
    end
    local slot = math.floor(tonumber(request.payload.slot) or 0)
    local item = primary.items[slot]
    -- inventory.amount floors fractions and falls back to the whole stack for
    -- anything non-numeric; a given amount must be a positive whole number.
    local requested = request.payload.amount
    if requested ~= nil and (type(requested) ~= 'number' or requested ~= math.floor(requested) or requested < 1) then
        return false, 'invalid item amount'
    end
    local amount = inventory.amount(requested, item and item.amount)
    if not item or not amount or amount > item.amount then
        return false, 'invalid item amount'
    end
    if isSlotBusy(src, slot) then
        notifyBusyBlocked(src)
        return false, BUSY_ERROR
    end

    local recipientKey = playerKey(target)
    local function recipientCanReceive(inv, sourceItem)
        local incoming = inventory.copy(sourceItem)
        incoming.amount = amount
        if inventory.totalWeight(inv.items) + inventory.itemWeight(incoming) > inv.maxWeight then
            return false, 'recipient is over weight'
        end
        if grid and grid.columns(inv) then
            if ext.capacity(inv, incoming, nil, sourceItem.gridRotated) then return true end
            return false, 'recipient has no free slot'
        end
        if incoming.unique then
            local free = 0
            for candidate = 1, inv.slots do
                if not inv.items[candidate] then
                    free = free + 1
                end
            end
            if free < amount then
                return false, 'recipient has no free slot'
            end
        elseif not inventory.stackSlot(inv.items, incoming) and not inventory.firstFreeSlot(inv.items, inv.slots) then
            return false, 'recipient has no free slot'
        end
        return true
    end
    return lock({ session.primary, recipientKey }, function()
        -- The session and source revision are checked a second time inside the
        -- lock.  The target's live bucket, entity and distance are likewise
        -- re-read so an old local target selection cannot transfer remotely.
        local _, current = validSession(
            src,
            request.token,
            session.primary,
            session.primary,
            request.primaryRevision,
            request.primaryRevision
        )
        if not current then
            return false, 'stale inventory'
        end
        if not playerData(target) or not sameBucket(src, target) then
            return false, 'recipient unavailable'
        end
        local currentTargetPed = GetPlayerPed(target)
        if
            not currentTargetPed
            or currentTargetPed == 0
            or not Kora.distance.player(src, GetEntityCoords(currentTargetPed), config.interactionDistance)
        then
            return false, 'recipient is too far away'
        end
        local currentItem = current.items[slot]
        if not currentItem or currentItem.name ~= item.name or currentItem.amount < amount then
            return false, 'source item changed'
        end
        local recipient = getInventory(recipientKey)
        if not recipient then
            return false, 'recipient unavailable'
        end
        local canReceive, receiveErr = recipientCanReceive(recipient, currentItem)
        if not canReceive then
            return false, receiveErr
        end

        -- ox fires swapItems with action 'give' once the give is validated and
        -- before anything moves; a hook may observe or cancel, never bypass.
        local giveOK, giveErr, giveHandle = runHooks('swapItems', src, {
            action = 'give',
            fromInventory = src,
            fromType = 'player',
            fromSlot = oxSlot(currentItem, slot),
            toInventory = target,
            toType = 'player',
            count = amount,
            itemName = currentItem.name,
            fromKey = session.primary,
            toKey = recipientKey,
        })
        if not giveOK then
            return false, giveErr
        end
        local removedOK, removedErr, removed = removePlayer(src, slot, amount)
        if not removedOK then
            finishHooks(giveHandle, false)
            return false, removedErr
        end
        local addedOK, addedErr, added = addPlayer(target, removed.name, amount, nil, removed.info, 'give',
            nil, removed.gridRotated)
        if not addedOK then
            finishHooks(giveHandle, false)
            local rollbackOK, rollbackErr
            if grid and grid.enabled() then
                rollbackOK, rollbackErr = ext.restoreRemoved(playerKey(src), slot, removed)
            else
                rollbackOK, rollbackErr = addPlayer(src, removed.name, amount, slot, removed.info, 'give-rollback')
            end
            if not rollbackOK then
                Kora.logging.error('give.rollback_failed', 'Give rollback failed', { inventoryKey = session.primary, error = tostring(rollbackErr) })
            end
            return false, addedErr
        end

        bump(session.primary)
        bump(recipientKey)
        broadcast(session.primary)
        broadcast(recipientKey)
        finishHooks(giveHandle, true)
        recordAudit('give', src, { to = target, item = removed.name, amount = amount, slot = slot })
        -- Same receipts AddItem/RemoveItem draw, plus a toast to each side.
        showItemBox(src, removed.name, amount, 'remove', removed)
        showItemBox(target, removed.name, amount, 'add', added or removed)
        notifyGive(src, target, removed.name, amount)
        TriggerEvent('kora_inventory:server:itemsMoved', src, {
            action = 'give',
            fromInventory = session.primary,
            toInventory = recipientKey,
            fromType = 'player',
            toType = 'player',
            fromSlot = slot,
            itemName = removed.name,
            count = amount,
            metadata = inventory.copy(removed.info),
        })
        return true, { fromRevision = revision(session.primary), toRevision = revision(recipientKey) }
    end)
end

---Admin omnipack take (a `buy` intent against the generated omnipack shop).
---Same validation as a purchase -- lease, both revisions, access (whose policy
---is the ACE), routing bucket, distance -- and the ACE is checked AGAIN here
---on every take, so a revoked permission stops the very next intent. The item
---name comes from the server's own catalogue slot, never from the browser; the
---browser only picks a slot and an amount (bounded by omnipack.maxAmount).
---Stock is infinite and free, so nothing is decremented or re-broadcast for the
---shop; only the admin's own inventory changes.
function ext.omnipackTake(src, request, session, shopKey)
    local omnipack = inventory.omnipack
    local allowed, denied = false, 'not authorised'
    if omnipack then
        allowed, denied = omnipack.allowed(src)
    end
    if not allowed then
        close(src, 'access denied')
        return false, denied or 'not authorised'
    end
    local slot = math.floor(tonumber(request.payload.slot) or 0)
    -- Strict: a whole number from 1 to omnipack.maxAmount. Unlike a shop buy,
    -- a missing or non-numeric amount is not silently read as 1.
    local requested = request.payload.amount
    if type(requested) ~= 'number' or requested ~= requested or requested % 1 ~= 0 then
        return false, 'invalid amount'
    end
    local count = requested >= 1 and requested <= omnipack.maxAmount() and requested or nil
    if not count then
        return false, 'invalid amount'
    end
    return lock({ session.primary }, function()
        local _, shop, player = validSession(
            src, request.token, shopKey, session.primary, request.secondaryRevision, request.primaryRevision
        )
        if not shop then
            return false, player
        end
        if shop.omnipack ~= true then
            return false, 'secondary inventory is not the omnipack'
        end
        local entry = (shop.stock or shop.items)[slot]
        if not entry or type(entry.name) ~= 'string' then
            return false, 'unknown item'
        end
        -- The registry is the authority at use time: an item removed since the
        -- catalogue was built, or one that is not registered at all, is refused.
        if not itemDef(entry.name) then
            return false, 'unknown item'
        end
        if cashItemsActive and isCashItemName(entry.name) then
            return false, 'cash cannot be taken from the omnipack'
        end
        local _, hookInfo = createItemHook(src, playerKey(src), entry.name, count, {})
        -- addPlayer gives every weapon a fresh serial (prepareMetadata) and a
        -- multi-take of a unique item one serial each.
        local added, addErr, addedItem = addPlayer(src, entry.name, count, nil, hookInfo, 'omnipack')
        if not added then
            return false, addErr
        end
        bump(session.primary)
        broadcast(session.primary)
        recordAudit('omnipack', src, { item = entry.name, amount = count })
        ext.auditAdd('omnipack', src, playerKey(src), entry.name, count, 'omnipack')
        showItemBox(src, entry.name, count, 'add', addedItem)
        return true
    end)
end

local function intentBuy(src, request)
    local session = sessions[src]
    if not session or type(request.payload) ~= 'table' then
        return false, 'invalid session action'
    end
    local shopKey = request.payload.inventory or request.payload.shopInventory or session.secondary
    if shopKey ~= session.secondary then
        return false, 'shop is not in this session'
    end
    local sessionShop = inventories[shopKey]
    if sessionShop and sessionShop.omnipack == true then
        return ext.omnipackTake(src, request, session, shopKey)
    end
    local _, shop, player =
        validSession(src, request.token, shopKey, session.primary, request.secondaryRevision, request.primaryRevision)
    if not shop then
        return false, player
    end
    if shop.type ~= 'shop' then
        return false, 'secondary inventory is not a shop'
    end
    local slot = math.floor(tonumber(request.payload.slot) or 0)
    local count = inventory.amount(request.payload.amount, 1)
    local item = (shop.stock or shop.items)[slot]
    if not item or not count or item.amount < count then
        return false, 'out of stock'
    end
    local price = tonumber(item.price or (shop.prices and shop.prices[item.name])) or 0

    return lock({ shopKey, session.primary }, function()
        local _, currentShop, currentPlayer = validSession(
            src,
            request.token,
            shopKey,
            session.primary,
            request.secondaryRevision,
            request.primaryRevision
        )
        if not currentShop then
            return false, currentPlayer
        end
        local currentItem = (currentShop.stock or currentShop.items)[slot]
        if not currentItem or currentItem.amount < count then
            return false, 'out of stock'
        end
        local purchaseInfo = decayHelpers.strip(inventory.copy(currentItem.info or {}))
        if
            inventory.weapons
            and inventory.weapons.isWeapon
            and inventory.weapons.prepareMetadata
            and inventory.weapons.isWeapon(currentItem.name)
        then
            local prepared, prepareErr = inventory.weapons.prepareMetadata(currentItem.name, purchaseInfo)
            if not prepared then
                return false, prepareErr
            end
            purchaseInfo = prepared
        end
        local total = price * count
        local affordable, affordErr = canAffordPurchase(src, currentShop, total)
        if not affordable then
            return false, affordErr
        end
        local buyOK, buyErr, buyHandle = buyItemHook(src, currentShop, slot, currentItem, count, price, purchaseInfo)
        if not buyOK then
            return false, buyErr
        end
        if price > 0 then
            local paid, payErr = exports.kora_core:removeMoney(src, shopAccount(currentShop), total, 'kora_inventory-shop')
            if not paid then
                finishHooks(buyHandle, false)
                return false, payErr
            end
        end
        local _, hookInfo = createItemHook(src, playerKey(src), currentItem.name, count, purchaseInfo)
        local added, addErr, addedItem = addPlayer(src, currentItem.name, count, nil, hookInfo, 'purchase')
        finishHooks(buyHandle, added == true)
        if not added then
            refundPurchase(src, currentShop, total)
            return false, addErr
        end
        currentItem.amount = currentItem.amount - count
        if currentItem.amount == 0 then
            currentShop.items[slot] = nil
            if currentShop.stock then
                currentShop.stock[slot] = nil
            end
        end
        bump(shopKey)
        bump(session.primary)
        broadcast(shopKey)
        broadcast(session.primary)
        recordAudit('purchase', src, {
            shop = currentShop.id,
            item = currentItem.name,
            amount = count,
            price = total,
            serverData = inventory.copy(currentItem.serverData),
        })
        ext.auditAdd('purchase', src, playerKey(src), currentItem.name, count, 'shop:' .. tostring(currentShop.id))
        showItemBox(src, currentItem.name, count, 'purchase', addedItem)
        notifyPurchase(src, currentShop, currentItem.name, count, total)
        TriggerEvent('kora_inventory:server:itemPurchased', src, {
            shopId = currentShop.id,
            itemName = currentItem.name,
            count = count,
            metadata = inventory.copy(purchaseInfo),
            price = total,
        })
        return true
    end)
end

-- Re-sends the session's inventories as authoritative patches to the asking
-- player only. The browser asks after a move that failed or went unanswered,
-- when it can no longer tell what the server did. Read-only; it never changes
-- an inventory, and a repeat inside the throttle window is a no-op success
-- because the state was just sent.
local function intentSync(src, request)
    local session = sessions[src]
    if not session then
        return false, 'invalid session'
    end
    local _, primary = validSession(src, request.token, session.primary, session.secondary or session.primary)
    if not primary then
        return false, 'stale inventory'
    end
    local stamp = now()
    if session.lastSync and stamp - session.lastSync < 200 then
        return true
    end
    session.lastSync = stamp
    TriggerClientEvent('kora_inventory:client:sessionPatched', src, session.token, patchView(session.primary, src))
    if session.secondary then
        TriggerClientEvent('kora_inventory:client:sessionPatched', src, session.token, patchView(session.secondary, src))
    end
    return true
end

-- Sort / Stack all. Wrapped in a block so its helpers add no file-level locals
-- (this file is close to Lua's limit of 200 locals per function).
do
local lastOrganize = {}

---True while any of the player's useables is still running (the mid-use lock).
---Organizing is refused for that whole time, not just for the slot in use.
---@param src integer
---@return boolean
local function isAnyUseBusy(src)
    if config.blockWhileBusy == false or not busySlots[src] then
        return false
    end
    for slot in pairs(busySlots[src]) do
        if isSlotBusy(src, slot) then
            return true
        end
    end
    return false
end

---Category of an item for Sort, read from the live item definition.
local function organizeCategory(item)
    local def = itemDef(item.name) or {}
    if def.type == 'weapon' or def.weapon == true or item.type == 'weapon' then
        return 'weapon'
    end
    if def.ammoType ~= nil or def.ammotype ~= nil or def.type == 'ammo' or item.type == 'ammo' then
        return 'ammo'
    end
    if item.useable == true or def.useable == true then
        return 'useable'
    end
    return 'other'
end

---Largest stack of an item, from an optional `maxStack` on its definition.
local function organizeMaxStack(item)
    local def = itemDef(item.name)
    return def and tonumber(def.maxStack) or nil
end

---Sort / Stack all for one panel of the session. Validated exactly like a
---move (lease, both revisions, access, routing bucket, distance through
---validSession), re-validated under the inventory lock, and committed through
---the same funnel moves use: a single kora_core setPath for the player
---inventory, an in-place replacement for a secondary one. The browser names
---only an inventory the session was granted and a mode; the plan is computed
---from server state, so no item, slot or amount ever comes from the client.
local function intentOrganize(src, request)
    local settings = config.organize
    local session = sessions[src]
    if type(settings) ~= 'table' or settings.enabled == false then
        return false, 'organizing is disabled'
    end
    if not session or type(request.payload) ~= 'table' then
        return false, 'invalid session action'
    end
    local mode = request.payload.mode
    if mode ~= 'sort' and mode ~= 'stack' then
        return false, 'invalid organize mode'
    end
    if settings[mode] == false then
        return false, 'organizing is disabled'
    end
    local targetKey = request.payload.inventory or session.primary
    if targetKey ~= session.primary and targetKey ~= session.secondary then
        return false, 'inventory not in session'
    end
    local expected = targetKey == session.primary and request.primaryRevision or request.secondaryRevision
    local _, target, targetErr = validSession(src, request.token, targetKey, targetKey, expected, expected)
    if not target then
        return false, targetErr or 'stale inventory'
    end
    -- Both revisions of the session, from the client bridge's envelope and from
    -- the browser's own payload, must still be current for every inventory
    -- named. The payload's `revision` is the player's, `secondaryRevision` the
    -- second panel's (the same shape a move carries).
    local function stale(inventoryKey, ...)
        if not inventoryKey then
            return false
        end
        local values = table.pack(...)
        for index = 1, values.n do
            local value = values[index]
            if value ~= nil and tonumber(value) ~= revision(inventoryKey) then
                return true
            end
        end
        return false
    end
    if stale(session.primary, request.primaryRevision, request.payload.revision)
        or stale(session.secondary, request.secondaryRevision, request.payload.secondaryRevision) then
        return false, 'stale inventory'
    end
    if target.type == 'shop' then
        return false, 'shop inventories cannot be organized'
    end
    -- A searched / robbed player's pockets are a secondary panel too. The
    -- commit below writes the plan into a player inventory, so organizing one
    -- is only ever allowed for the caller's own.
    if target.type == 'player' and target.source ~= src then
        return false, 'cannot organize another player\'s inventory'
    end
    if target.blocked or target.durablePending then
        return false, 'inventory is locked'
    end
    if isAnyUseBusy(target.type == 'player' and target.source or src) then
        notifyBusyBlocked(src)
        return false, BUSY_ERROR
    end
    local stamp = now()
    local cooldown = math.max(0, tonumber(settings.cooldownMs) or 1000)
    if lastOrganize[src] and stamp - lastOrganize[src] < cooldown then
        return false, 'organizing too quickly'
    end
    lastOrganize[src] = stamp

    return lock({ targetKey }, function()
        -- Revalidate inside the critical section.
        local _, current, currentErr = validSession(src, request.token, targetKey, targetKey, expected, expected)
        if not current then
            return false, currentErr or 'stale session'
        end
        if current.type == 'shop' or current.blocked or current.durablePending then
            return false, 'inventory is locked'
        end
        if current.type == 'player' and current.source ~= src then
            return false, 'cannot organize another player\'s inventory'
        end
        local keep = 0
        if current.type == 'player' and settings.keepHotbar ~= false then
            keep = math.max(0, math.min(current.slots, math.floor(tonumber(config.hotbarSlots) or 5)))
        end
        local organizeItems, place = current.items, nil
        local columns = grid and grid.columns(current)
        if columns and mode == 'sort' then
            organizeItems = inventory.copy(organizeItems)
            local _, shapes = grid.layout(current.items, current.slots, columns)
            for slot, shape in pairs(shapes) do
                local entry = organizeItems[slot]
                entry.gridWidth, entry.gridHeight, entry.gridRotated = shape[1], shape[2], shape[3] or nil
            end
            place = function(placed, item, firstSlot)
                return grid.reserve(placed, current.slots, columns, item, nil, 1, nil, firstSlot)[1]
            end
        end
        local plan, planErr = inventory.organize.plan(organizeItems, current.slots, mode, {
            keepSlots = keep,
            order = type(settings.sortOrder) == 'table' and settings.sortOrder or nil,
            classify = organizeCategory,
            maxStack = organizeMaxStack,
            merge = decayHelpers.merge,
            place = place,
        })
        if not plan then
            return false, planErr
        end
        if not plan.changed then
            -- Nothing to do. Re-send the (unchanged) panel anyway so a browser
            -- waiting for the confirming patch is never left hanging.
            broadcast(targetKey)
            return true, { changed = false, revision = revision(targetKey) }
        end
        -- Weight never changes; refuse rather than commit a plan that would.
        if math.abs(inventory.totalWeight(plan.items) - inventory.totalWeight(current.items)) > 1e-6 then
            return false, 'plan mismatch'
        end
        if current.type == 'player' then
            local ok, err = playerSetPath(current.source, { 'items' }, plan.items)
            if not ok then
                return false, err or 'inventory write failed'
            end
        else
            -- Same table, new contents: other code may hold the reference.
            for slot in pairs(current.items) do
                current.items[slot] = nil
            end
            for slot, item in pairs(plan.items) do
                current.items[slot] = item
            end
        end
        bump(targetKey)
        broadcast(targetKey)
        recordAudit('organize', src, { inventory = targetKey, mode = mode })
        return true, { changed = true, revision = revision(targetKey) }
    end)
end

inventory._organize = {
    intent = intentOrganize,
    forget = function(src) lastOrganize[src] = nil end,
}
end

-- Searcher opens a bag in the inventory of the player they are searching.
-- The payload carries ONLY `{ inventory, slot }`: the inventory must be the
-- secondary granted to this session, and everything else (the target player,
-- the real item in that slot, that it is a configured portable container
-- bound to that player, range, bucket and search policy) is resolved here and
-- in containers.openForSearcher. A container id, owner, target or item record
-- in the payload is refused, never read.
function ext.intentOpenTargetContainer(src, request)
    local session, payload = sessions[src], request.payload
    if not session or type(payload) ~= 'table' then
        return false, 'invalid session action'
    end
    for field in pairs(payload) do
        if field ~= 'inventory' and field ~= 'slot' then
            return false, 'invalid request'
        end
    end
    local containerApi = inventory.containers
    if not containerApi or not containerApi.openForSearcher then
        return false, 'containers unavailable'
    end
    if type(config.search) ~= 'table' or config.search.openContainers ~= true then
        return false, 'opening containers is disabled'
    end
    if not session.secondary or payload.inventory ~= session.secondary then
        return false, 'inventory not in session'
    end
    -- Exactly the checks a move out of this inventory gets: lease, cuffed /
    -- downed, access, both revisions.
    local _, target, primary = validSession(
        src, request.token, session.secondary, session.primary, request.secondaryRevision, request.primaryRevision
    )
    if not target then
        return false, primary
    end
    if target.type ~= 'player' or not target.source or target.source == src then
        return false, 'not a searched player inventory'
    end
    local slot = math.floor(tonumber(payload.slot) or 0)
    if slot < 1 or slot > target.slots or not target.items[slot] then
        return false, 'invalid item slot'
    end
    local itemName, targetSrc = target.items[slot].name, target.source
    -- The opening delay is enforced HERE, not by the browser or client: the bar
    -- runs on the searcher's client through a server callback, and an answer
    -- that comes back sooner than the bar can run is a refusal (same rule as
    -- combine and the weapon upkeep bars). The wait yields, so everything is
    -- re-validated and the slot re-resolved before anything opens.
    local openTime = math.min(20000, math.max(0, math.floor(tonumber(config.search.openTime) or 0)))
    if openTime > 0 then
        if ext.openingBag[src] then
            return false, 'already opening a container'
        end
        ext.openingBag[src] = true
        local token, secondaryKey = session.token, session.secondary
        local ran, passed, reason = pcall(function()
            local startedAt = GetGameTimer()
            local called, finished = pcall(Kora.callback.trigger, src, 'kora_inventory:client:combineProgress', {
                time = openTime,
                label = Kora.lang('inventory.opening_bag'),
            })
            if not called or finished ~= true then
                return false, 'cancelled'
            end
            if GetGameTimer() - startedAt < openTime - 500 then
                return false, 'cancelled'
            end
            local after = sessions[src]
            if not after or after.token ~= token or after.secondary ~= secondaryKey then
                return false, 'stale session'
            end
            local _, fresh, freshErr = validSession(src, token, secondaryKey, after.primary, nil, nil)
            if not fresh then
                return false, freshErr or 'stale session'
            end
            if fresh.type ~= 'player' or fresh.source ~= targetSrc or not fresh.items[slot]
                or fresh.items[slot].name ~= itemName then
                return false, 'invalid item slot'
            end
            return true
        end)
        ext.openingBag[src] = nil
        if not ran then
            return false, 'open failed'
        end
        if not passed then
            return false, reason
        end
    end
    local ok, result = containerApi.openForSearcher(src, targetSrc, slot)
    if not ok then
        return false, result
    end
    recordAudit('search-open-container', src, { target = targetSrc, item = itemName, slot = slot })
    TriggerEvent('kora_inventory:server:searchedContainer', src, targetSrc, itemName)
    return true, { preventClose = true }
end

local function handleIntent(src, request)
    if type(request) ~= 'table' or type(request.action) ~= 'string' or type(request.token) ~= 'string' then
        return false, 'invalid request'
    end
    if request.action == 'use' then
        return intentUse(src, request)
    end
    if request.action == 'drop' then
        return intentDrop(src, request)
    end
    if request.action == 'give' then
        return intentGive(src, request)
    end
    if request.action == 'buy' then
        return intentBuy(src, request)
    end
    if request.action == 'sync' then
        return intentSync(src, request)
    end
    if request.action == 'organize' then
        return inventory._organize.intent(src, request)
    end
    if request.action == 'combine' then
        -- Implemented in server/combine.lua (loaded after this file); resolved
        -- per call so the module stays optional.
        local combine = inventory.combine
        if not combine or not combine.intent then
            return false, 'unsupported intent'
        end
        return combine.intent(src, request)
    end
    if request.action == 'openTargetContainer' then
        return ext.intentOpenTargetContainer(src, request)
    end
    -- Two-player trade (server/trade.lua). Same envelope and session lease as
    -- the intents above; the trade module re-validates the token with
    -- validSession and never accepts an item record.
    if request.action == 'trade' and inventory.trade and inventory.trade.intent then
        return inventory.trade.intent(src, request)
    end
    return false, 'unsupported intent'
end

---@param src integer
---@return number currentWeight
---@return number maxWeight
local function getWeight(src)
    local inv = getInventory(playerKey(src))
    return inv and inventory.totalWeight(inv.items) or 0, config.playerMaxWeight
end
---@param src integer
---@param name string
---@param amount number|nil
---@return boolean canCarryItem
---@return string|nil reason
canCarry = function(src, name, amount)
    local def = itemDef(name)
    amount = inventory.amount(amount, 1)
    if not def or not amount then
        return false, 'unknown item'
    end
    local inv = getInventory(playerKey(src))
    if not inv then
        return false, 'no such player'
    end
    local item = buildItem(name, amount, nil, {})
    if inventory.totalWeight(inv.items) + inventory.itemWeight(item) > inv.maxWeight then
        return false, 'over weight'
    end
    if grid and grid.columns(inv) then
        if ext.capacity(inv, item) then return true end
        return false, 'no free slot'
    end
    if def.unique then
        local free = 0
        for slot = 1, inv.slots do
            if not inv.items[slot] then
                free = free + 1
            end
        end
        if free < amount then
            return false, 'no free slot'
        end
    elseif not inventory.stackSlot(inv.items, item) then
        if not inventory.firstFreeSlot(inv.items, inv.slots) then
            return false, 'no free slot'
        end
    end
    return true
end
---@param src integer
---@param name string
---@param amount number|nil
---@param slot integer|nil
---@param info table|nil
---@param reason string|nil
---@return boolean added
---@return string|nil reason
local function addItem(src, name, amount, slot, info, reason)
    amount = inventory.amount(amount, 1)
    -- inventory.amount answers nil for zero or negative amounts; adding one used
    -- to store a stack without an amount, which broke every later add of it.
    if not amount then
        return false, 'invalid amount'
    end
    if cashItemsActive and isCashItemName(name) then
        -- Compatibility still works, but monetary accounting and events stay
        -- in kora_core. Never let an arbitrary resource mutate the cash stack.
        return exports.kora_core:addMoney(src, cashPolicy().account, amount, reason or 'kora_inventory-add-cash')
    end
    return lock({ playerKey(src) }, function()
        local ok, err = canCarry(src, name, amount)
        if not ok then
            return false, err
        end
        local hookOK, hookInfo = createItemHook(src, playerKey(src), name, amount, info)
        if not hookOK then
            return false, hookInfo
        end
        local done, why, added = addPlayer(src, name, amount, slot, hookInfo, reason)
        if done then
            bump(playerKey(src))
            broadcast(playerKey(src))
            recordAudit('add', src, { item = name, amount = amount, reason = reason })
            ext.auditAdd('add', src, playerKey(src), name, amount, reason)
            showItemBox(src, name, amount, 'add', added)
        end
        return done, why
    end)
end
---@param src integer
---@param name string
---@param amount number|nil
---@param slot integer|nil
---@param reason string|nil
---@return boolean removed
---@return string|nil reason
local function removeItem(src, name, amount, slot, reason)
    amount = inventory.amount(amount, 1)
    if not amount then
        return false, 'invalid amount'
    end
    if cashItemsActive and isCashItemName(name) then
        return exports.kora_core:removeMoney(src, cashPolicy().account, amount, reason or 'kora_inventory-remove-cash')
    end
    return lock({ playerKey(src) }, function()
        local items = playerItems(src)
        if slot then
            if not items[slot] or items[slot].name ~= name then
                return false, 'item not in slot'
            end
            local ok, err, removed = removePlayer(src, slot, amount)
            if ok then
                bump(playerKey(src))
                broadcast(playerKey(src))
                recordAudit('remove', src, { item = name, amount = amount, slot = slot, reason = reason })
                ext.auditAdd('remove', src, playerKey(src), name, amount, reason)
                showItemBox(src, name, amount, 'remove', removed)
            end
            return ok, err
        end
        local remaining, planned = amount, {}
        for sourceSlot = 1, config.playerSlots do
            local item = items[sourceSlot]
            if item and item.name == name then
                planned[#planned + 1] = { slot = sourceSlot, amount = math.min(remaining, item.amount) }
                remaining = remaining - item.amount
                if remaining <= 0 then
                    break
                end
            end
        end
        if remaining > 0 then
            return false, 'not enough of item'
        end
        for _, part in ipairs(planned) do
            local _, _, removed = removePlayer(src, part.slot, part.amount)
            part.item = removed
        end
        bump(playerKey(src))
        broadcast(playerKey(src))
        recordAudit('remove', src, { item = name, amount = amount, reason = reason })
        ext.auditAdd('remove', src, playerKey(src), name, amount, reason)
        for _, part in ipairs(planned) do
            showItemBox(src, name, part.amount, 'remove', part.item)
        end
        return true
    end)
end
function ext.itemNameKey(name)
    return type(name) == 'string' and name:lower() or nil
end

---@param src integer
---@param name string
---@return table|nil item
local function getItemByName(src, name)
    local wanted = ext.itemNameKey(name)
    if not wanted then
        return nil
    end
    for _, item in pairs(playerItems(src)) do
        if ext.itemNameKey(item.name) == wanted then
            return item
        end
    end
end
---@param src integer
---@param name string
---@return table[] items
local function getItemsByName(src, name)
    local wanted, out = ext.itemNameKey(name), {}
    if not wanted then
        return out
    end
    for _, item in pairs(playerItems(src)) do
        if ext.itemNameKey(item.name) == wanted then
            out[#out + 1] = item
        end
    end
    return out
end
---@param src integer
---@param slot integer
---@return table|nil item
local function getItemBySlot(src, slot)
    return playerItems(src)[slot]
end
---@param src integer
---@param names string|string[]
---@return number count
local function getItemCount(src, names)
    local wanted, total = {}, 0
    if type(names) == 'string' then
        wanted[ext.itemNameKey(names)] = true
    elseif type(names) == 'table' then
        for _, name in pairs(names) do
            local nameKey = ext.itemNameKey(name)
            if nameKey then
                wanted[nameKey] = true
            end
        end
    else
        return 0
    end
    for _, item in pairs(playerItems(src)) do
        if wanted[ext.itemNameKey(item.name)] then
            total = total + (tonumber(item.amount) or 0)
        end
    end
    return total
end
---@param src integer
---@param names string|string[]|table<string, number>
---@param amount number|nil
---@return boolean hasItems
local function hasItem(src, names, amount)
    if type(names) ~= 'table' then
        return getItemCount(src, names) >= (tonumber(amount) or 1)
    end
    local counts = {}
    for _, item in pairs(playerItems(src)) do
        local name = ext.itemNameKey(item.name)
        counts[name] = (counts[name] or 0) + (tonumber(item.amount) or 0)
    end
    local isArray = #names > 0
    for key, value in pairs(names) do
        local name = ext.itemNameKey(isArray and value or key)
        local required = isArray and (tonumber(amount) or 1) or (tonumber(value) or 1)
        if not name or (counts[name] or 0) < required then
            return false
        end
    end
    return true
end
---@param src integer
---@return integer|nil slot
local function getFreeSlot(src)
    local items = playerItems(src)
    if grid and grid.enabled() then
        return ext.placement({ type = 'player', items = items, slots = config.playerSlots }, {}, nil, 1)[1]
    end
    return inventory.firstFreeSlot(items, config.playerSlots)
end
---@param src integer
---@param fromSlot integer
---@param toSlot integer
---@param amount number|nil
---@return boolean moved
---@return string|nil reason
local function moveItem(src, fromSlot, toSlot, amount, rotated)
    local from = getItemBySlot(src, fromSlot)
    if not from then
        return false, 'empty source slot'
    end
    toSlot = math.floor(tonumber(toSlot) or 0)
    amount = inventory.amount(amount, from.amount)
    if toSlot < 1 or toSlot > config.playerSlots or not amount or amount > from.amount then
        return false, 'invalid move'
    end
    local inv = getInventory(playerKey(src))
    if rotated ~= nil and type(rotated) ~= 'boolean' then return false, 'invalid rotation' end
    local turn = grid and inv and grid.columns(inv) and fromSlot == toSlot and rotated ~= nil
    if fromSlot == toSlot and not turn then return true end
    if turn and amount ~= from.amount then return false, 'cannot rotate part of a stack' end
    local target = getItemBySlot(src, toSlot)
    if
        not turn and target
        and (target.name ~= from.name or target.unique or from.unique or not inventory.sameInfo(target.info, from.info))
    then
        return false, 'destination occupied'
    end
    return lock({ playerKey(src) }, function()
        if rotated == nil then rotated = from.gridRotated end
        local removed, removeErr, moved = removePlayer(src, fromSlot, amount)
        if not removed then
            return false, removeErr
        end
        local added, addErr = addPlayer(src, moved.name, amount, toSlot, moved.info, 'move', true, rotated)
        if not added then
            if grid and grid.enabled() then
                ext.restoreRemoved(playerKey(src), fromSlot, moved)
            else
                addPlayer(src, moved.name, amount, fromSlot, moved.info, 'move-rollback')
            end
            return false, addErr
        end
        bump(playerKey(src))
        broadcast(playerKey(src))
        recordAudit('move', src, { fromSlot = fromSlot, toSlot = toSlot, amount = amount })
        return true
    end)
end
---@param src integer
---@param keep string|string[]|table<string, boolean>|nil
---@return boolean cleared
---@return string|nil reason
local function clearInventory(src, keep)
    local keeps = {}
    if type(keep) == 'string' then
        keeps[ext.itemNameKey(keep)] = true
    elseif type(keep) == 'table' then
        for key, value in pairs(keep) do
            keeps[ext.itemNameKey(type(key) == 'number' and value or key)] = true
        end
    end
    if cashItemsActive then
        keeps[cashPolicy().item] = true
    end
    return lock({ playerKey(src) }, function()
        for slot, item in pairs(playerItems(src)) do
            if not keeps[ext.itemNameKey(item.name)] then
                local ok, err = playerSetPath(src, { 'items', slot }, nil)
                if not ok then
                    return false, err
                end
            end
        end
        bump(playerKey(src))
        broadcast(playerKey(src))
        return true
    end)
end

-- Weapon state writes rebuild only their slot instead of every inventory item.
local function setPlayerItemInfo(src, slot, info)
    src, slot = tonumber(src), tonumber(slot)
    if not src or src < 1 or src % 1 ~= 0 or not slot or slot < 1 or slot % 1 ~= 0 or slot > config.playerSlots then
        return false, 'invalid item slot'
    end
    if type(info) ~= 'table' then
        return false, 'invalid item metadata'
    end
    return lock({ playerKey(src) }, function()
        local item = exports.kora_core:getPlayerData(src, { 'items', slot })
        if type(item) ~= 'table' or not itemDef(item.name) or not inventory.amount(item.amount, 1) then
            return false, 'invalid item table'
        end
        local updated, err = buildItem(item.name, inventory.amount(item.amount, 1), slot, info)
        if not updated then
            return false, err
        end
        copyItemExtensions(updated, item)
        local items = playerItems(src)
        items[slot] = updated
        if inventory.totalWeight(items) > config.playerMaxWeight then
            return false, 'over weight'
        end
        if cashItemsActive then
            local policy = cashPolicy()
            if not policy then
                return false, 'physical cash cannot be changed by an inventory replacement'
            end
            local previousCash = item.name:lower() == policy.item and (tonumber(item.amount) or 0) or 0
            local updatedCash = updated.name:lower() == policy.item and updated.amount or 0
            if previousCash ~= updatedCash then
                return false, 'physical cash cannot be changed by an inventory replacement'
            end
        end
        local ok, err = playerSetPath(src, { 'items', slot }, updated)
        if not ok then
            return false, err
        end
        bump(playerKey(src))
        broadcast(playerKey(src))
        return true
    end)
end

---@param src integer
---@param newItems table<integer, table>
---@return boolean replaced
---@return string|nil reason
local function replacePlayerItems(src, newItems, restoring)
    if type(newItems) ~= 'table' then
        return false, 'items must be a table'
    end
    local checked = {}
    for slot, item in pairs(newItems) do
        slot = tonumber(slot)
        local amount = item and inventory.amount(item.amount, 1)
        if not slot or slot < 1 or slot > config.playerSlots or not item or not itemDef(item.name) or not amount then
            return false, 'invalid item table'
        end
        local built = buildItem(item.name, amount, slot, item.info or item.metadata)
        -- Server integrations legitimately attach qb-compatible fields such
        -- as `quality`, `description` and weapon serials.  Preserve those on
        -- a validated replacement; never copy slot/name/count aliases over
        -- the canonical values derived above.
        copyItemExtensions(built, item)
        checked[slot] = built
    end
    if inventory.totalWeight(checked) > config.playerMaxWeight then
        return false, 'over weight'
    end
    return lock({ playerKey(src) }, function()
        local inv = getInventory(playerKey(src))
        if inv and grid and not grid.replacement(inv, checked, itemDef, restoring) then
            return false, 'item footprints overlap or exceed inventory bounds'
        end
        if cashItemsActive then
            local policy = cashPolicy()
            -- Trusted item mutations may rebuild slots, but only the cash
            -- bridge may change the balance read from the locked player state.
            if not policy or physicalCashBalance(src, policy, checked) ~= physicalCashBalance(src, policy) then
                return false, 'physical cash cannot be changed by an inventory replacement'
            end
        end
        local ok, err = playerSetPath(src, { 'items' }, checked)
        if not ok then
            return false, err
        end
        bump(playerKey(src))
        broadcast(playerKey(src))
        return true
    end)
end

local function setItems(src, newItems)
    if type(newItems) ~= 'table' then
        return false, 'items must be a table'
    end
    -- Public wholesale replacements stay disabled while cash is an item.
    if cashItemsActive then
        return false, 'SetInventory is unavailable while cash is an item'
    end
    local before = inventory.auditLog and inventory.auditLog.enabled() and inventory.copy(playerItems(src)) or nil
    local ok, err = replacePlayerItems(src, newItems)
    if ok and before then
        ext.auditSetDiff(src, playerKey(src), before, newItems, 'SetInventory')
    end
    return ok, err
end

local useables, builtInUseables = {}, {}
local useableResources = {}
local builtInUseableKinds = {}

-- Declared on its own line first: a `local x = ... function() x end` would
-- close over the *global* x, since the local is not in scope until after its
-- own statement -- and the cleanup only runs on resource stop, so the nil
-- index would not surface until then.
local useableOwners = Kora.resources.serverRegistry(function(name)
    useables[name] = nil
    useableResources[name] = nil
end)

---@param name string
---@param handler function|table
local function createUseable(name, handler, originalResource)
    assert(type(name) == 'string' and inventory.isCallable(handler), 'name and handler are required')
    local owner = GetInvokingResource() or resourceName
    -- Only the trusted core gateway may preserve a caller across its export hop.
    if owner == 'kora_core' and type(originalResource) == 'string' and originalResource ~= '' then
        owner = originalResource
    end
    useables[name] = handler
    useableResources[name] = owner
    useableOwners.track(owner, name)
end

local function getUseable(name)
    local handler = useables[name] or builtInUseables[name]
    if handler then return { func = handler, resource = useableResources[name] or resourceName } end
end
-- Internal, registry-driven handlers (weapons/ammunition) live below explicit
-- resource registrations so a gameplay resource can intentionally override
-- them. Passing nil removes only the built-in handler.
---@param name string
---@param handler function|table|nil
---@param kind string|nil Optional owner kind for composable built-in handlers.
local function setBuiltInUseable(name, handler, kind)
    assert(
        type(name) == 'string' and (handler == nil or inventory.isCallable(handler)),
        'name and callable handler are required'
    )

    if kind then
        builtInUseableKinds[name] = builtInUseableKinds[name] or {}
        builtInUseableKinds[name][kind] = handler
        local handlers = builtInUseableKinds[name]
        builtInUseables[name] = handlers.weapon or handlers.ammo or handlers.upkeep
        if not builtInUseables[name] then
            builtInUseableKinds[name] = nil
        end
        return
    end

    builtInUseables[name] = handler
end
-- Whether clicking Use on this item would do something even without a
-- registered handler: either a portable-container definition (useItem's own
-- container bypass, above/below), or a dynamically createUseable-registered
-- handler. buildItem() ORs this with the item/weapon definition's own static
-- `useable` flag -- a static true (e.g. phone/id_card/lockpick) still shows
-- the Use button and falls back to the legacy QBCore:Server:UseItem event
-- for whichever resource handles it (useItem's own fallback, below), same as
-- real qb-core. These are forward-declared locals because buildItem is defined
-- earlier but is only called after this file has initialized the handlers.
---@param name string
---@return boolean hasHandler
hasUseable = function(name)
    if useables[name] or builtInUseables[name] then
        return true
    end
    local containers = KoraInventory.containers
    return containers and containers.isPortableItem and containers.isPortableItem({ name = name }) or false
end
---ox `consume` for a usingItem hook: how much of the stack a use consumes.
---@param name string
---@return number
local function useConsume(name)
    local def = itemDef(name)
    local ox = def and inventory.toOxItemDef(def, name)
    return ox and ox.consume or 0
end
---@param src integer
---@param slotOrName integer|string
---@return boolean used
---@return any result
useItem = function(src, slotOrName)
    local item = type(slotOrName) == 'number' and getItemBySlot(src, slotOrName) or getItemByName(src, slotOrName)
    if not item then
        return false, 'item not found'
    end
    -- A spoiled item cannot be used: it is converted/removed instead.
    local decayRuntime = inventory.decayRuntime
    if decayRuntime and decayRuntime.guard(playerKey(src), item.slot, src) then
        return false, 'item has spoiled'
    end
    if isDowned(src) and not downedItemAllowed(item.name) then
        notifyDownedBlocked(src)
        return false, 'you cannot use items while downed'
    end
    if isCuffed(src) then
        notifyCuffedBlocked(src)
        return false, 'you cannot use items while cuffed'
    end
    -- Water damaged electronics stay unusable until repaired (waterDamage config).
    if inventory.waterDamage and inventory.waterDamage.blocksUse(src, item) then
        return false, 'this item is water damaged'
    end
    local allowed, err, useHandle = runHooks('usingItem', src, {
        itemName = item.name,
        item = oxSlot(item, type(slotOrName) == 'number' and slotOrName or item.slot),
        inventoryId = src,
        inventoryKey = playerKey(src),
        inventoryType = 'player',
        -- ox: the amount the item will consume on use (0 for non-consumables).
        consume = useConsume(item.name),
    })
    if not allowed then
        return false, err
    end
    finishHooks(useHandle, true)
    local containers = KoraInventory.containers
    if
        type(slotOrName) == 'number'
        and containers
        and containers.isPortableItem
        and containers.isPortableItem(item)
    then
        local ok, result = containers.openConfiguredItem(src, slotOrName)
        if ok then
            TriggerEvent('kora_inventory:server:openedContainer', src, item.name, item)
            return true
        end
        return false, result
    end
    -- The repair item clears a water damaged item instead of running its own
    -- handler, but only while something is actually damaged; otherwise it falls
    -- through and behaves as it always did.
    if inventory.waterDamage and inventory.waterDamage.tryRepair(src, item) then
        TriggerEvent('kora_inventory:server:usedItem', src, item.name, item)
        return true
    end
    local handler = useables[item.name] or builtInUseables[item.name]
    if handler then
        local busySlot = type(slotOrName) == 'number' and slotOrName or item.slot
        if isSlotBusy(src, busySlot) then
            notifyBusyBlocked(src)
            return false, BUSY_ERROR
        end
        local track = config.blockWhileBusy ~= false and busySlot
        if track then
            busySlots[src] = busySlots[src] or {}
            busySlots[src][track] = GetGameTimer()
        end
        local ok, result = pcall(handler, src, inventory.copy(item))
        if track and busySlots[src] then
            busySlots[src][track] = nil
        end
        if not ok then
            return false, result
        end
        if result == false then
            return false, 'item use was rejected'
        end
        TriggerEvent('kora_inventory:server:usedItem', src, item.name, item)
        -- Opening a portable container above is deliberately excluded: it
        -- consumes nothing and returns before this point.
        showItemBox(src, item.name, 1, 'use', item)
        return true
    end
    TriggerEvent('QBCore:Server:UseItem', src, item)
    return false, 'no useable registered'
end

local function ownedStash(src, identifier, opts)
    local data = playerData(src)
    if not data or type(data.citizenid) ~= 'string' or data.citizenid == '' then
        return nil, 'owner identity unavailable'
    end
    opts = inventory.copy(opts or {})
    opts.owner = data.citizenid
    -- Namespace durable private storage; never trust a client-chosen owner.
    return secondary('stash', ('%s:%s'):format(tostring(identifier), data.citizenid), opts)
end

---@param identifier string|number
---@return table items
local function stashGet(identifier)
    local inv = secondary('stash', identifier)
    return inventory.copy(inv.items)
end
---@param identifier string|number
---@param items table<integer, table>|nil
---@return boolean updated
---@return string|nil reason
local function stashSet(identifier, items)
    local inv = secondary('stash', identifier)
    return lock({ inv.key }, function()
        local before = inventory.auditLog and inventory.auditLog.enabled() and inventory.copy(inv.items) or nil
        local ok, err = setInventoryItems(inv.key, inventory.copy(items or {}))
        if ok and before then
            ext.auditSetDiff(nil, inv.key, before, items, 'SetStashItems')
        end
        return ok, err
    end)
end
-- Shop stock accessors. A shop is registered with its opening stock, but until
-- now nothing could change that stock afterwards: registerShop only seeds a
-- shop that was NOT restored from durable storage, and the generic transfer
-- path deliberately refuses shop inventories ("shop items must be purchased").
-- A restocking/business resource therefore had no way to put goods on a shelf
-- or reprice one. These are the shop equivalents of stashGet/stashSet and go
-- through the same locked setInventoryItems funnel, so stock, revision,
-- viewers and persistence all stay consistent. Unlike the stash pair they
-- refuse an unknown id rather than lazily creating one -- a shop is a
-- deliberate registration with prices and an access policy, never something a
-- restock call should conjure into existence.
---@param identifier string|number
---@return table|false items false (not nil) for an unknown shop: an export's
--- `nil, reason` loses the reason crossing the msgpack boundary.
---@return string|nil reason
local function shopGet(identifier)
    local inv = getInventory(key('shop', identifier))
    if not inv then
        return false, 'shop not found'
    end
    return inventory.copy(inv.stock or inv.items or {})
end
---@param identifier string|number
---@param items table<integer, table>
---@return boolean updated
---@return string|nil reason
local function shopSet(identifier, items)
    local inv = getInventory(key('shop', identifier))
    if not inv then
        return false, 'shop not found'
    end
    if type(items) ~= 'table' then
        return false, 'items must be a table'
    end
    return lock({ inv.key }, function()
        return setInventoryItems(inv.key, inventory.copy(items))
    end)
end
---@param src integer
---@param identifier string|number
---@param opts table|nil
---@return boolean opened
---@return table|string result
local function stashOpen(src, identifier, opts)
    local template = ownedStashTemplates[tostring(identifier)]
    local inv, err
    if template or (type(opts) == 'table' and opts.owner == true) then
        inv, err = ownedStash(src, identifier, template or opts)
        if not inv then
            return false, err
        end
    else
        inv = secondary('stash', identifier, opts)
    end
    return open(src, inv.key, opts)
end
---@param coords vector3|table
---@param items table<integer, table>
---@param bucket integer|nil Trusted bucket; omitted retains global server-created drops.
---@return integer id
dropCreate = function(coords, items, bucket, reservedId)
    bucket = bucket or nil
    local id = reservedId
    if not id then
        id = reserveDropId()
    end
    -- Items put on the ground start their decay pause when pauseIn.drop is on.
    for _, dropped in pairs(items or {}) do
        decayHelpers.place(dropped, 'drop')
    end
    local inv = secondary('drop', id, {
        label = 'Ground drop',
        coords = coords,
        bucket = bucket,
        distance = config.dropDistance,
        slots = config.defaultSlots,
        items = items,
        temporary = true,
    })
    if bucket == nil or not config.requireSameBucket then
        TriggerClientEvent('kora_inventory:client:dropCreated', -1, id, coords)
    else
        for _, player in ipairs(GetPlayers()) do
            local src = tonumber(player)
            if sameDropBucket(src, inv) then
                if dropViewers[src] ~= nil and dropViewers[src] ~= bucket then
                    -- Retain a pending refresh even if the player returns before cleanup.
                    dropViewers[src] = false
                else
                    dropViewers[src] = bucket
                end
                TriggerClientEvent('kora_inventory:client:dropCreated', src, id, coords)
            end
        end
    end
    return id
end

---Live ground drops in the caller's bucket, as { { id, coords }, ... }.
---
---Exists so client/drops.lua can render the props for drops that already
---existed when a player connected -- `dropCreated` is a one-shot broadcast, so
---without this a bag is visible only to whoever was online when it landed.
---
---IDs and coordinates only; contents remain behind open's access checks.
---@return table[]
function ext.dropList(src)
    local out = {}
    for _, inv in pairs(inventories) do
        if inv.type == 'drop' and inv.coords and sameDropBucket(src, inv) then
            out[#out + 1] = { id = inv.id, coords = inv.coords }
        end
    end
    return out
end

Kora.callback.register('kora_inventory:server:drops', function(src)
    local bucket = GetPlayerRoutingBucket(src)
    local list = ext.dropList(src)
    if dropViewers[src] ~= nil and dropViewers[src] ~= bucket then
        TriggerClientEvent('kora_inventory:client:dropsUpdated', src, list)
    end
    dropViewers[src] = bucket
    return list
end)
---@param src integer
---@param id integer|string
---@param slot integer
---@param amount number|nil
---@return boolean taken
---@return any result
local function dropTake(src, id, slot, amount)
    local inv = getInventory(key('drop', id))
    if not inv then
        return false, 'no such drop'
    end
    local ok, payload = open(src, inv.key)
    if not ok then
        return false, payload
    end
    local session = sessions[src]
    local result, err = transfer(src, {
        token = session.token,
        fromInventory = inv.key,
        toInventory = playerKey(src),
        fromSlot = slot,
        amount = amount,
        fromRevision = revision(inv.key),
        toRevision = revision(playerKey(src)),
    })
    return result, err
end

-- Ox-style inventory constructors and shops.
function ext.refreshRegistration(inv, opts, skipDirty)
    inv.label = opts.label or inv.label
    inv.slots = math.floor(tonumber(opts.slots) or inv.slots)
    inv.maxWeight = tonumber(opts.maxWeight or opts.maxweight) or inv.maxWeight
    inv.coords = inventory.copy(opts.coords)
    inv.distance = tonumber(opts.distance) or config.interactionDistance
    inv.groups = inventory.copy(opts.groups)
    inv.owner = opts.owner
    inv.access = opts.access
    inv.accessRequired = not not opts.access
    inv.policyOwner = opts.policyOwner or inv.policyOwner
    inv._registered = true
    inv._suppliedOptions = nil
    if inv.type == 'shop' then
        inv.prices = opts.prices or inv.prices or {}
        inv.currency = opts.currency or 'money'
        -- Registration-time policy, never persisted: `weightLimit = false`
        -- lets SetShopItems/restocks exceed maxWeight (see setInventoryItems).
        inv.weightLimit = opts.weightLimit ~= false
    end
    if not skipDirty and inventory.persistence and inventory.persistence.markDirty then
        inventory.persistence.markDirty(inv)
    end
end

---@param id string|number
---@param label string|nil
---@param slots integer|nil
---@param maxWeight number|nil
---@param owner integer|string|boolean|nil
---@param groups table|nil
---@param coords vector3|table|nil
---@param distance number|nil
---@return string inventoryKey
local function registerStash(id, label, slots, maxWeight, owner, groups, coords, distance)
    local opts = {
        label = label,
        slots = slots,
        maxWeight = maxWeight,
        owner = owner,
        groups = groups,
        coords = coords,
        distance = distance,
    }
    if owner == true then
        ownedStashTemplates[tostring(id)] = opts
        return key('stash', id)
    end
    local inv = secondary('stash', id, opts)
    if inv.policyOwner then return inv.key end
    -- Re-registration retains contents but refreshes the live access boundary.
    -- This matters for resources whose fixtures can be edited at runtime.
    ext.refreshRegistration(inv, opts)
    return inv.key
end

local function registerStashPolicy(id, options, callback)
    if type(id) ~= 'string' or #id < 1 or #id > 128 or type(options) ~= 'table' or not inventory.isCallable(callback) then
        return false, 'stash id, options and callable policy are required'
    end
    local persistence = inventory.persistence
    if not persistence or not persistence.getStatus().ready or config.persistence.enabled == false then return false, 'inventory persistence unavailable' end
    local owner = GetInvokingResource() or resourceName
    if options.slots ~= nil and (type(options.slots) ~= 'number' or options.slots % 1 ~= 0 or options.slots < 1 or options.slots > 10000) then return false, 'invalid stash slots' end
    if options.maxWeight ~= nil and (type(options.maxWeight) ~= 'number' or options.maxWeight ~= options.maxWeight or options.maxWeight < 0 or options.maxWeight == math.huge) then return false, 'invalid stash weight' end
    if options.coords ~= nil then
        local points = inventory.coordinateList(options.coords)
        if #points == 0 then return false, 'invalid stash coordinates' end
        for _, point in ipairs(points) do
            for _, axis in ipairs({ 'x', 'y', 'z' }) do
                local value = point[axis]
                if type(value) ~= 'number' or value ~= value or math.abs(value) == math.huge then return false, 'invalid stash coordinates' end
            end
        end
    end
    if options.distance ~= nil and (type(options.distance) ~= 'number' or options.distance ~= options.distance or options.distance <= 0 or options.distance == math.huge) then return false, 'invalid stash distance' end
    return lock({ key('stash', id) }, function()
        local inv, _, restoreErr = secondary('stash', id, { _requirePersistence = true })
        if not inv then return false, restoreErr end
        if inv.id ~= id then return false, 'stash identifier collides with existing storage' end
        if inv.policyOwner and inv.policyOwner ~= owner then return false, 'stash policy belongs to another resource' end
        if inv.durablePending then return false, 'inventory recovery is being reconciled' end
        local prepared = inventory.copy(inv)
        ext.refreshRegistration(prepared, options, true)
        prepared.access, prepared.accessRequired, prepared.policyOwner = callback, true, owner
        inv.access, inv.accessRequired, inv.policyOwner = nil, true, owner
        local saved, err = persistence.save(prepared)
        if not saved then return false, err end
        prepared._policyPersisted = true
        inventories[inv.key] = prepared
        closeSessionsFor(inv.key, 'stash policy updated')
        return true, inv.key
    end)
end

local function rebindStashPolicy(id, callback)
    if type(id) ~= 'string' or not inventory.isCallable(callback) then return false, 'stash id and callable policy are required' end
    local inv, _, restoreErr = secondary('stash', id, { _requirePersistence = true })
    if not inv then return false, restoreErr end
    if inv.id ~= id or not inv._policyPersisted or inv.policyOwner ~= (GetInvokingResource() or resourceName) then return false, 'persisted stash policy is not owned by this resource' end
    -- Recovery may still own the durable source transition. Rebinding only the
    -- handler must never flush its pre-commit item snapshot over that result.
    inv.access, inv.accessRequired = callback, true
    closeSessionsFor(inv.key, 'stash policy rebound')
    return true, inv.key
end

local function unregisterStashPolicy(id)
    local inv = inventories[key('stash', id)]
    if not inv or inv.policyOwner ~= (GetInvokingResource() or resourceName) then return false, 'stash policy is not owned by this resource' end
    inv.access, inv.accessRequired = nil, true
    closeSessionsFor(inv.key, 'stash policy unavailable')
    return true
end

local function setStashBlocked(id, blocked)
    local inv = inventories[key('stash', id)]
    if type(blocked) ~= 'boolean' or not inv or inv.policyOwner ~= (GetInvokingResource() or resourceName) then return false, 'stash policy is not owned by this resource' end
    if inv.durablePending then return false, 'inventory recovery is being reconciled' end
    return lock({ inv.key }, function()
        local prepared = inventory.copy(inv)
        prepared.blocked = blocked
        local saved, err = inventory.persistence.save(prepared)
        if not saved then return false, err end
        inv.blocked = blocked
        closeSessionsFor(inv.key, 'stash state changed')
        return true
    end)
end
---@param properties table|nil
---@return string inventoryKey
local function createTemporaryStash(properties)
    properties = properties or {}
    properties.temporary = true
    local inv, _, err = secondary('temporary', properties.id or ('tmp-%d'):format(now()), properties)
    if not inv then return false, err end
    return inv.key
end

-- Shop configuration is trusted server data, but it still passes through the
-- same item-definition builder as every other inventory. That keeps the NUI
-- view (label, image, weight, unique/type) canonical and stops a misspelled
-- stock row becoming an unbuyable or misleading item at runtime.
local function normaliseShopStock(rows, slots)
    if rows == nil then
        return {}
    end
    if type(rows) ~= 'table' then
        return nil, 'shop inventory must be a table'
    end
    local entries = {}
    for rawSlot, row in pairs(rows) do
        if type(row) ~= 'table' then
            return nil, 'invalid shop item'
        end
        local slot = math.floor(tonumber(row.slot or rawSlot) or 0)
        if slot < 1 or slot > slots or entries[slot] then
            return nil, 'invalid or duplicate shop slot'
        end
        local amount = inventory.amount(row.amount or row.count, 1)
        local price = tonumber(row.price)
        if not amount or not price or price < 0 then
            return nil, 'invalid shop amount or price'
        end
        if cashItemsActive and isCashItemName(row.name) then
            return nil, 'physical cash cannot be shop stock'
        end
        local item, err = buildItem(row.name, amount, slot, row.info or row.metadata)
        if not item then
            return nil, ('invalid shop item in slot %d: %s'):format(slot, tostring(err))
        end
        -- Shelf stock never ages; a purchase is stamped by the player add path.
        if inventory.decay then inventory.decay.unstampItem(item) end
        item.price = price
        entries[slot] = item
    end
    return entries
end

---@param id string|number
---@param data table|nil
---@return string|nil inventoryKey
---@return string|nil reason
local function registerShop(id, data)
    data = data or {}
    local slots = math.floor(tonumber(data.slots) or config.defaultSlots)
    if slots < 1 then
        return nil, 'invalid shop slots'
    end
    local initial, stockErr = normaliseShopStock(data.inventory or data.items, slots)
    if not initial then
        return nil, stockErr
    end
    data.slots = slots
    local inv, restored = secondary('shop', id, data)
    ext.refreshRegistration(inv, data)
    if not restored then
        inv.stock = initial
    else
        inv.stock = inv.stock or inv.items
    end
    inv.items = inv.stock -- a shop is rendered as an inventory; stock is its authoritative slot table, never a stale copy.
    inv.prices = data.prices or inv.prices or {}
    if inventory.persistence and inventory.persistence.markDirty then
        inventory.persistence.markDirty(inv)
    end
    return inv.key
end
---@param src integer
---@param invType string
---@param data any
---@return boolean opened
---@return table|string result
local function openInventory(src, invType, data)
    if isDowned(src) then
        notifyDownedBlocked(src)
        return false, 'you cannot open inventories while downed'
    end
    if isCuffed(src) then
        notifyCuffedBlocked(src)
        return false, 'you cannot open inventories while cuffed'
    end
    local inventoryKey
    if invType == 'player' then
        local target = tonumber(data) or src
        if target == src then
            return openSelf(src)
        end
        inventoryKey = playerKey(target)
    elseif invType == 'trunk' or invType == 'glovebox' then
        -- Network id is the only client intent accepted for vehicle storage.
        -- The vehicle domain resolves plate, class, coordinates and access
        -- server-side before it creates or opens any inventory key.
        if not inventory.vehicles or type(inventory.vehicles.open) ~= 'function' then
            return false, 'vehicle storage unavailable'
        end
        return inventory.vehicles.open(src, invType, data)
    elseif invType == 'stash' and ownedStashTemplates[tostring(type(data) == 'table' and data.id or data)] then
        local identifier = type(data) == 'table' and data.id or data
        local inv, err = ownedStash(src, identifier, ownedStashTemplates[tostring(identifier)])
        if not inv then
            return false, err
        end
        inventoryKey = inv.key
    elseif type(data) == 'table' and data.key then
        inventoryKey = data.key
    else
        inventoryKey = key(invType, type(data) == 'table' and data.id or data)
    end
    return open(src, inventoryKey, type(data) == 'table' and data or nil)
end
---@param src integer
---@return boolean closed
local function closeInventory(src)
    return close(src, 'requested')
end
---@param src integer
---@param identifier string|number
---@param opts table|nil
---@return boolean opened
---@return table|string result
local function openQbInventory(src, identifier, opts)
    if type(opts) == 'table' and opts.type then
        return openInventory(src, opts.type, opts)
    end
    return stashOpen(src, identifier, opts)
end

---@param src integer
---@param shopId string|number
---@param slot integer
---@param count number|nil
---@return boolean purchased
---@return string|nil reason
local function buyItem(src, shopId, slot, count)
    local shop = getInventory(key('shop', shopId))
    if not shop then
        return false, 'shop not found'
    end
    -- The omnipack has its own validated take path (intentOmnipackTake).
    if shop.omnipack == true then
        return false, 'shop not found'
    end
    local ok, opened = open(src, shop.key)
    if not ok then
        return false, opened
    end
    local item = (shop.stock or shop.items)[slot]
    count = inventory.amount(count, 1)
    if not item or not count or item.amount < count then
        return false, 'out of stock'
    end
    local price
    return lock({ shop.key, playerKey(src) }, function()
        shop = getInventory(key('shop', shopId))
        item = shop and (shop.stock or shop.items)[slot] or nil
        if not item or item.amount < count then
            return false, 'out of stock'
        end
        price = tonumber(item.price or (shop.prices and shop.prices[item.name])) or 0
        local purchaseInfo = decayHelpers.strip(inventory.copy(item.info or {}))
        if
            inventory.weapons
            and inventory.weapons.isWeapon
            and inventory.weapons.prepareMetadata
            and inventory.weapons.isWeapon(item.name)
        then
            local prepared, prepareErr = inventory.weapons.prepareMetadata(item.name, purchaseInfo)
            if not prepared then
                return false, prepareErr
            end
            purchaseInfo = prepared
        end
        local total = price * count
        local affordable, affordErr = canAffordPurchase(src, shop, total)
        if not affordable then
            return false, affordErr
        end
        local buyOK, buyErr, buyHandle = buyItemHook(src, shop, slot, item, count, price, purchaseInfo)
        if not buyOK then
            return false, buyErr
        end
        if price > 0 then
            local paid, payErr = exports.kora_core:removeMoney(src, shopAccount(shop), total, 'kora_inventory-shop')
            if not paid then
                finishHooks(buyHandle, false)
                return false, payErr
            end
        end
        local _, hookInfo = createItemHook(src, playerKey(src), item.name, count, purchaseInfo)
        local added, addErr = addPlayer(src, item.name, count, nil, hookInfo)
        finishHooks(buyHandle, added == true)
        if not added then
            refundPurchase(src, shop, total)
            return false, addErr
        end
        item.amount = item.amount - count
        if item.amount == 0 then
            shop.stock[slot] = nil
        end
        bump(shop.key)
        bump(playerKey(src))
        broadcast(shop.key)
        broadcast(playerKey(src))
        recordAudit('purchase', src, {
            shop = shopId,
            item = item.name,
            amount = count,
            price = price * count,
            serverData = inventory.copy(item.serverData),
        })
        ext.auditAdd('purchase', src, playerKey(src), item.name, count, 'shop:' .. tostring(shopId))
        TriggerEvent('kora_inventory:server:itemPurchased', src, {
            shopId = shopId,
            itemName = item.name,
            count = count,
            metadata = inventory.copy(purchaseInfo),
            price = price * count,
        })
        return true
    end)
end

---kora-specific (not an ox API): register ox-format item definitions
---(`data/items.lua` entries, a name-keyed map or an array carrying `name`) into
---kora_core's item registry. Existing items -- including weapons -- are never
---replaced unless `opts.overwrite == true`. Invoked server-side only; the
---registry owner becomes the calling resource (kora_core's own ownership rule).
---@param definitions table
---@param opts table|nil { overwrite = boolean }
---@return integer registered
---@return table errors name -> reason
local function importOxItems(definitions, opts)
    local registered, errors = 0, {}
    if type(definitions) ~= 'table' then
        return 0, { ['*'] = 'invalid_definitions' }
    end
    local overwrite = type(opts) == 'table' and opts.overwrite == true
    for defKey, def in pairs(definitions) do
        local name = type(defKey) == 'string' and defKey or type(def) == 'table' and def.name or nil
        local record, err = inventory.fromOxItemDef(name, def)
        if not record then
            errors[tostring(name or defKey)] = err
        elseif not overwrite and itemDef(record.name) then
            errors[record.name] = 'already_registered'
        else
            local ok, regErr = exports.kora_core:registerShared('items', record.name, record)
            if ok then
                registered = registered + 1
            else
                errors[record.name] = regErr or 'register_failed'
            end
        end
    end
    return registered, errors
end

---ox `registerHook`. Returns the ox hook id (`resource:event:index`). `options`
---takes `itemFilter` (name map), `inventoryFilter` (array of Lua patterns; a
---kora exact-key map is also accepted), `typeFilter` (type map) and `print`.
---The callback may be omitted to subscribe to the post-event only.
---@param eventName string
---@param callback function|table|nil
---@param options table|nil
---@return string hookId
local function registerHook(eventName, callback, options)
    assert(type(eventName) == 'string', 'eventName and callback are required')
    -- ox: `registerHook(event, nil, options)` hooks only the post-event.
    if not (callback == nil and type(options) == 'table') then
        assert(inventory.isCallable(callback), 'eventName and callback are required')
    end
    local owner = GetInvokingResource() or resourceName
    hooks[eventName] = hooks[eventName] or {}
    local index = (hookCounters[eventName] or 0) + 1
    hookCounters[eventName] = index
    local id = ('%s:%s:%s'):format(owner, eventName, index)
    hooks[eventName][#hooks[eventName] + 1] =
        { id = id, callback = callback, options = options or {}, owner = owner }
    return id
end
function ext.removeHooksOwnedBy(owner, id)
    for _, list in pairs(hooks) do
        for i = #list, 1, -1 do
            if list[i].owner == owner and (id == nil or list[i].id == id) then
                table.remove(list, i)
            end
        end
    end
end

---Remove hooks registered by the calling resource: one by id, or all of them
---when no id is given. Hooks owned by another resource are never touched.
---@param id string|nil
local function removeHooks(id)
    ext.removeHooksOwnedBy(GetInvokingResource() or resourceName, id)
end

---Grant player inspection only through explicit trusted server policy. The
---callback receives source, target, and detached player data; it must return
---true to grant. Returning false rejects the request.
---@param callback function|table
---@return integer hookId
local function registerInspectionAccess(callback)
    assert(inventory.isCallable(callback), 'inspection callback is required')
    local id = nextInspectionHookId
    nextInspectionHookId = nextInspectionHookId + 1
    inspectionHooks[id] = { callback = callback, owner = GetInvokingResource() or resourceName }
    return id
end
---@param id integer
local function removeInspectionAccess(id)
    inspectionHooks[id] = nil
end

-- Trusted server-side extension seam. Compatibility/domain modules load after
-- this authority and may use these helpers, but no client event ever receives
-- this table. Player writes still route through kora_core; callers must acquire
-- deterministic locks and call bump/broadcast only after a committed change.
local function resolveInventoryRef(reference, preferredType)
    if type(reference) == 'number' then
        local inventoryKey = playerKey(reference)
        return inventoryKey, getInventory(inventoryKey)
    end
    if type(reference) == 'table' then
        if reference.key then
            return resolveInventoryRef(reference.key, preferredType)
        end
        if reference.type and reference.id ~= nil then
            return resolveInventoryRef(key(reference.type, reference.id))
        end
        return nil, nil
    end
    if type(reference) ~= 'string' or reference == '' then
        return nil, nil
    end
    local direct = getInventory(reference)
    if direct then
        return reference, direct
    end
    if preferredType then
        local typed = key(preferredType, reference)
        local inv = getInventory(typed)
        if inv then
            return typed, inv
        end
    end
    for _, kind in ipairs({ 'stash', 'trunk', 'glovebox', 'container', 'shop', 'temporary', 'drop', 'evidence' }) do
        local typed = key(kind, reference)
        local inv = getInventory(typed)
        if inv then
            return typed, inv
        end
    end
    return nil, nil
end

canAddToInventory = function(reference, name, amount, slot, metadata, rotated)
    local inventoryKey, inv = resolveInventoryRef(reference)
    local count = inventory.amount(amount, 1)
    local item, err
    if count then
        item, err = buildItem(name, count, slot, metadata)
    else
        err = 'invalid count'
    end
    if not inventoryKey or not inv then
        return false, 'inventory'
    end
    if not item then
        return false, err or 'item'
    end
    if inventory.totalWeight(inv.items) + inventory.itemWeight(item) > inv.maxWeight then
        return false, 'weight'
    end
    if grid and grid.columns(inv) then
        if ext.capacity(inv, item, slot, rotated, slot ~= nil) then return true end
        return false, 'slots'
    end
    if item.unique then
        local free = 0
        for candidate = 1, inv.slots do
            if not inv.items[candidate] then
                free = free + 1
            end
        end
        if free < item.amount then
            return false, 'slots'
        end
    elseif
        slot
        and inv.items[slot]
        and (inv.items[slot].name ~= item.name or not inventory.sameInfo(inv.items[slot].info, item.info))
    then
        return false, 'slots'
    elseif not inventory.stackSlot(inv.items, item) and not inventory.firstFreeSlot(inv.items, inv.slots) then
        return false, 'slots'
    end
    return true
end

---Move a secondary inventory to a new id, keeping its contents, viewers and
---durable row. ox_inventory's UpdateVehicle renames trunk/glovebox inventories
---when a plate changes; setting inv.id in place is not enough -- the registry
---is keyed by the OLD key, so the inventory stays reachable only under the old
---name while its own .key field claims otherwise.
---@return string|nil newKey, string|nil err
local function rekeySecondary(reference, newKind, newId)
    local oldKey, inv = resolveInventoryRef(reference)
    if not oldKey or not inv then
        return nil, 'inventory'
    end
    if inv.type == 'player' then
        return nil, 'player inventories cannot be rekeyed'
    end
    if inv._legacyDeletePending then return nil, 'inventory busy' end

    local newKey = key(newKind or inv.type, newId)
    if newKey == oldKey then
        return newKey
    end
    if inventories[newKey] then
        return nil, 'target inventory already exists'
    end

    -- Drop the durable row under the old identity BEFORE re-registering, so a
    -- crash between the two cannot leave the same contents persisted twice.
    local persistence = inventory.persistence
    if persistence and persistence.delete and persistence.shouldPersist and persistence.shouldPersist(inv) then
        persistence.delete(inv.type, inv.id)
    end

    inventories[oldKey] = nil
    inv.key, inv.id = newKey, newId
    if newKind then
        inv.type = newKind
    end
    inventories[newKey] = inv

    -- Any session pointing at the old key would fail every subsequent
    -- revision check, so move viewers across rather than stranding them.
    for _, session in pairs(sessions) do
        if session.primary == oldKey then
            session.primary = newKey
        end
        if session.secondary == oldKey then
            session.secondary = newKey
        end
    end

    bump(newKey)
    broadcast(newKey)
    return newKey
end

local function removeSecondaryInventory(reference)
    local inventoryKey, inv = resolveInventoryRef(reference)
    if not inventoryKey or not inv then
        return false, 'inventory not found'
    end
    if inv.type == 'player' then
        return false, 'player inventories are owned by kora_core'
    end
    if inv._legacyDeletePending then return false, 'inventory busy' end

    inventories[inventoryKey] = nil
    if inventory.persistence and inventory.persistence.delete then
        local ok, err = inventory.persistence.delete(inv.type, inv.id)
        if not ok and inventory.persistence.getStatus and inventory.persistence.getStatus().ready then
            -- Keep the authoritative in-memory record if deleting durable
            -- storage failed, so a retry cannot silently resurrect it.
            inventories[inventoryKey] = inv
            return false, err
        end
    end
    return true
end

setInventoryItems = function(reference, items, restoring)
    local inventoryKey, inv = resolveInventoryRef(reference)
    if not inventoryKey or not inv then
        return false, 'inventory not found'
    end
    if inv.durablePending then return false, 'inventory recovery is being reconciled' end
    if inv.blocked then return false, 'inventory is locked' end
    if type(items) ~= 'table' then
        return false, 'items must be a table'
    end
    if inv.type == 'player' then
        return replacePlayerItems(inv.source, items, restoring)
    end
    local checked = {}
    for rawSlot, rawItem in pairs(items) do
        local slot = math.floor(tonumber(rawSlot) or 0)
        local amount = rawItem and inventory.amount(rawItem.amount or rawItem.count, 1)
        if slot < 1 or slot > inv.slots or not rawItem or not amount or not itemDef(rawItem.name) then
            return false, 'invalid item table'
        end
        local built, err = buildItem(rawItem.name, amount, slot, rawItem.info or rawItem.metadata)
        if not built then
            return false, err
        end
        copyItemExtensions(built, rawItem)
        checked[slot] = built
    end
    -- A shop registered with `weightLimit = false` is a catalogue (its stock
    -- is not a container load: RegisterShop never weighs the seed either), so
    -- a restock cannot be refused for weight. Every other inventory, and any
    -- shop that keeps the default, stays capped at maxWeight.
    if not (inv.type == 'shop' and inv.weightLimit == false)
        and inventory.totalWeight(checked) > inv.maxWeight then
        return false, 'over weight'
    end
    if grid and not grid.replacement(inv, checked, itemDef) then
        return false, 'item footprints overlap or exceed inventory bounds'
    end
    inv.items = checked
    if inv.type == 'shop' then
        inv.stock = inv.items
    end
    bump(inventoryKey)
    broadcast(inventoryKey)
    removeEmptyDrop(inv)
    return true
end

inventory.internal = {
    key = key,
    playerKey = playerKey,
    getInventory = getInventory,
    resolveInventory = resolveInventoryRef,
    createSecondary = secondary,
    setInventoryItems = setInventoryItems,
    setPlayerItemInfo = setPlayerItemInfo,
    removeSecondary = removeSecondaryInventory,
    rekeySecondary = rekeySecondary,
    canAdd = canAddToInventory,
    addTo = addTo,
    addSecondary = addSecondary,
    restoreRemoved = ext.restoreRemoved,
    placement = ext.placement,
    auditAdd = ext.auditAdd,
    removeFrom = removeFrom,
    buildItem = buildItem,
    itemDef = itemDef,
    createItemHook = createItemHook,
    runHooks = runHooks,
    finishHooks = finishHooks,
    view = view,
    bump = bump,
    broadcast = broadcast,
    lock = lock,
    open = open,
    openSelf = openSelf,
    openInventory = openInventory,
    openedBy = function(inventoryKey)
        for src, session in pairs(sessions) do
            if session.secondary == inventoryKey or session.primary == inventoryKey then
                return src
            end
        end
        return false
    end,
    close = close,
    canAccess = canAccess,
    -- For server/trade.lua: the session lease check every intent uses, the
    -- single kora_core item write (own-write tracked), audit, receipts and the
    -- physical cash policy. Server-only; never reachable from a client.
    validSession = validSession,
    playerSetPath = playerSetPath,
    recordAudit = recordAudit,
    showItemBox = showItemBox,
    cashPolicy = cashPolicy,
    isDowned = isDowned,
    isCuffed = isCuffed,
    isSlotBusy = isSlotBusy,
    -- Mid-use lock for server/combine.lua, which waits on a client progress
    -- bar the way a useable handler does: the slot stays locked against
    -- drop/give/move until it clears (or config.busyTimeout passes).
    setSlotBusy = function(src, slot, busy)
        if config.blockWhileBusy == false or type(slot) ~= 'number' then
            return
        end
        if busy then
            busySlots[src] = busySlots[src] or {}
            busySlots[src][slot] = GetGameTimer()
        elseif busySlots[src] then
            busySlots[src][slot] = nil
        end
    end,
    notifyBusyBlocked = notifyBusyBlocked,
    busyError = BUSY_ERROR,
    sameDropBucket = sameDropBucket,
    hasUseable = hasUseable,
    setBuiltInUseable = setBuiltInUseable,
    getRevision = revision,
    -- Read-only view of a player's live session. Compatibility bridges need the
    -- token and the two authorised inventory keys to translate a legacy request
    -- into a validated transfer; they must never be able to invent them.
    sessionOf = function(src)
        local session = sessions[src]
        if not session then
            return nil
        end
        return {
            token = session.token,
            primary = session.primary,
            secondary = session.secondary,
            expires = session.expires,
        }
    end,
    -- The validated move/split/swap funnel: token, both revisions, access,
    -- routing bucket, distance and hooks are all rechecked inside its lock.
    -- Legacy transports translate onto this instead of mutating items directly.
    transfer = transfer,
    copy = inventory.copy,
    itemWeight = inventory.itemWeight,
    totalWeight = inventory.totalWeight,
    sameInfo = inventory.sameInfo,
    config = config,
}

-- Hook for server/decay.lua (lazy expiry + sweep); recordAudit, showItemBox
-- and playerSetPath are already in the table literal above.
inventory.internal.removeEmptyDrop = removeEmptyDrop

-- The schema event precedes yielding restoreAll. Consumers that depend on
-- inventories being authoritative must wait for both phases.
local function getPersistenceStatus()
    local status = inventory.persistence and inventory.persistence.getStatus() or {}
    local enabled = config.persistence.enabled == true
    return {
        ready = enabled and status.ready == true and persistenceHydrated,
        schemaReady = status.ready == true,
        restoring = enabled and status.ready == true and not persistenceHydrated and not persistenceRestoreError,
        enabled = enabled,
        lastError = persistenceRestoreError or (not persistenceHydrated and status.lastError or nil),
    }
end

-- Stock qb-policejob deletes its trash stash with a legacy SQL statement.
-- kora_sql translates only that reviewed command into this fixed-identity bridge;
-- no client or arbitrary SQL can choose an inventory here.
local function deleteLegacyPoliceTrash(callback)
    assert(inventory.isCallable(callback), 'delete callback is required')
    if GetInvokingResource() ~= 'kora_sql' then
        callback(nil, 'legacy inventory SQL bridge is restricted to kora_sql')
        return
    end
    CreateThread(function()
        local deadline = now() + 60000
        local function delete()
            while true do
                local status = getPersistenceStatus()
                if not status.enabled then return nil, 'inventory persistence is disabled' end
                if status.lastError then return nil, status.lastError end
                if status.ready then break end
                if now() >= deadline then return nil, 'inventory persistence readiness timed out' end
                Wait(0)
            end
            local inventoryKey, persistence = key('stash', 'policetrash'), inventory.persistence
            while true do
                local ok, err, affectedRows = lock({ inventoryKey }, function()
                    local original = inventories[inventoryKey]
                    if original and original.durablePending then return false, 'inventory recovery is being reconciled' end
                    -- Keep a blocked record visible while SQL yields. A trusted
                    -- registration cannot reload stale storage into this key.
                    local inv = original or {
                        key = inventoryKey, type = 'stash', id = 'policetrash', label = 'policetrash',
                        slots = config.defaultSlots, maxWeight = config.defaultMaxWeight, items = {}, revision = 0,
                    }
                    local wasBlocked = inv.blocked
                    inv.blocked, inv._legacyDeletePending = true, true
                    inventories[inventoryKey] = inv
                    local deleted, deleteError, rows
                    repeat
                        deleted, deleteError, rows = persistence.withLock('stash', 'policetrash', function()
                            return persistence.deleteLegacyPoliceTrash()
                        end)
                        if deleteError ~= 'inventory persistence busy' then break end
                        if now() >= deadline then deleteError = 'inventory persistence drain timed out'; break end
                        Wait(0)
                    until false
                    inv.blocked, inv._legacyDeletePending = wasBlocked, nil
                    if not deleted then
                        inventories[inventoryKey] = original
                        return false, deleteError
                    end
                    -- The mutation lock excluded new item changes while every
                    -- earlier save drained. Discard registration-only snapshots
                    -- too, so none can recreate the deleted item contents.
                    persistence.committed(inv)
                    secondaryGenerations[inventoryKey] = (secondaryGenerations[inventoryKey] or 0) + 1
                    inventories[inventoryKey] = nil
                    for src, session in pairs(sessions) do
                        if session.secondary == inventoryKey then close(src, 'inventory deleted') end
                    end
                    return true, nil, rows
                end)
                if ok then return affectedRows end
                if err ~= 'inventory busy' then return nil, err end
                if now() >= deadline then return nil, 'inventory mutation drain timed out' end
                Wait(0)
            end
        end
        local ok, affectedRows, err = xpcall(delete, debug.traceback)
        if not ok then affectedRows, err = nil, affectedRows end
        local replied, replyError = pcall(callback, affectedRows, err)
        if not replied then Kora.logging.warn('legacy_sql.reply_unavailable', 'Legacy SQL reply unavailable', { error = tostring(replyError) }) end
    end)
end

-- A handset's inserted SIM lives in its metadata, so consuming/returning the
-- loose SIM and changing the handset commit together in one inventory write.
-- kora_phone-stevie is this server's folder name; kora_phone is the name its
-- install guide documents, so a reinstall under that name keeps working.
local phoneCallers = { ['kora_phone-stevie'] = true, kora_phone = true }
local phoneHandsets = { phone = true, phone_standard = true, phone_flip = true, phone_fold = true }
local function phoneItemTransaction(src, request)
    if not phoneCallers[GetInvokingResource()] then
        return false, 'phone integration only'
    end
    if type(src) ~= 'number' or src < 1 or src % 1 ~= 0 or type(request) ~= 'table' then
        return false, 'invalid phone transaction'
    end
    local function validId(value)
        return type(value) == 'string' and #value >= 16 and #value <= 64 and value:match('^[%w%-_]+$') ~= nil
    end
    local function validSlot(slot)
        return type(slot) == 'number' and slot >= 1 and slot % 1 == 0 and slot <= config.playerSlots
    end
    local op = request.op
    local slot = op == 'bindSim' and request.simSlot or request.handsetSlot
    local serial = op == 'bindSim' and request.simId or request.handsetId
    if not validSlot(slot) or not validId(serial) then
        return false, 'invalid phone identity'
    end
    if op ~= 'bindHandset' and op ~= 'bindSim' and op ~= 'insertSim' and op ~= 'removeSim' and op ~= 'resell' and op ~= 'replaceSim' then
        return false, 'unknown phone operation'
    end
    if request.legacySimId ~= nil and (op ~= 'bindHandset' or not validId(request.legacySimId)) then
        return false, 'invalid legacy SIM identity'
    end
    local moneyAmount = op == 'resell' and request.payout or op == 'replaceSim' and request.fee or nil
    if (op == 'resell' or op == 'replaceSim') and (type(moneyAmount) ~= 'number'
        or moneyAmount < 0 or moneyAmount > 100000000 or moneyAmount % 1 ~= 0) then
        return false, 'invalid phone service amount'
    end
    if op == 'replaceSim' and (not validId(request.newSimId) or request.newSimId == request.simId) then
        return false, 'invalid replacement SIM identity'
    end
    local saleShopKey
    local lockKeys = { playerKey(src) }
    if request.shopId ~= nil then
        if op ~= 'resell' or type(request.shopId) ~= 'string' or #request.shopId > 128
            or request.shopId:sub(1,8) ~= 'kora_phone:' or type(request.salePrice) ~= 'number'
            or request.salePrice < 0 or request.salePrice > 100000000 or request.salePrice % 1 ~= 0 then
            return false, 'invalid phone resale shop'
        end
        saleShopKey = key('shop', request.shopId)
        lockKeys[#lockKeys+1] = saleShopKey
    end
    return lock(lockKeys, function()
        if not playerData(src) then return false, 'player unavailable' end
        local items = inventory.copy(playerItems(src))
        local handset = items[slot]
        if not handset or handset.amount ~= 1 then return false, 'item missing or stacked' end
        local def = itemDef(handset.name)
        local isSim = op == 'bindSim'
        if not def or def.unique ~= true or (isSim and handset.name ~= 'phone_sim')
            or (not isSim and not phoneHandsets[handset.name]) then
            return false, 'unsupported phone item'
        end
        handset.info = inventory.copy(handset.info or handset.metadata or {})
        local idField = isSim and 'simId' or 'handsetId'
        local returnedSim
        if op == 'bindHandset' or isSim then
            if request.itemName ~= handset.name then return false, 'item changed' end
            local currentId = handset.info[idField]
            if currentId ~= nil then
                if currentId ~= serial then return false, 'identity already bound' end
                return true, nil, inventory.copy(handset)
            end
            if op == 'bindHandset' and request.legacySimId then
                if handset.info.phoneSimId ~= nil then return false, 'SIM slot occupied' end
                handset.info.phoneSimId = request.legacySimId
                handset.info.phoneSimInfo = { simId = request.legacySimId }
            end
            handset.info[idField] = serial
        else
            if handset.info.handsetId ~= serial then return false, 'handset changed' end
            if op == 'resell' then
                if handset.info.phoneSimId ~= nil or handset.info.phoneSimInfo ~= nil then
                    return false, 'remove SIM before resale'
                end
                if request.itemName and request.itemName ~= handset.name then return false, 'item changed' end
            elseif not (op == 'replaceSim' and (request.simId == nil or request.simId == '')) and not validId(request.simId) then
                return false, 'invalid SIM identity'
            end
            if op == 'resell' then
                items[slot] = nil
            elseif op == 'replaceSim' then
                local expectedEmpty = request.simId == nil or request.simId == ''
                if expectedEmpty then
                    if handset.info.phoneSimId ~= nil or handset.info.phoneSimInfo ~= nil then
                        return false, 'inserted SIM changed'
                    end
                elseif handset.info.phoneSimId ~= request.simId or type(handset.info.phoneSimInfo) ~= 'table'
                    or handset.info.phoneSimInfo.simId ~= request.simId then
                    return false, 'inserted SIM changed'
                end
                handset.info.phoneSimId = request.newSimId
                handset.info.phoneSimInfo = { simId = request.newSimId }
            elseif op == 'insertSim' then
                if handset.info.phoneSimId ~= nil then return false, 'SIM slot occupied' end
                local simSlot = request.simSlot
                if not validSlot(simSlot) or simSlot == slot then return false, 'invalid SIM slot' end
                local sim = items[simSlot]
                local simDef = sim and itemDef(sim.name)
                local simInfo = sim and (sim.info or sim.metadata)
                if not sim or sim.name ~= 'phone_sim' or sim.amount ~= 1 or not simDef or simDef.unique ~= true
                    or type(simInfo) ~= 'table' or simInfo.simId ~= request.simId then
                    return false, 'SIM changed'
                end
                handset.info.phoneSimId = request.simId
                handset.info.phoneSimInfo = inventory.copy(simInfo)
                items[simSlot] = nil
            else
                if handset.info.phoneSimId ~= request.simId or type(handset.info.phoneSimInfo) ~= 'table'
                    or handset.info.phoneSimInfo.simId ~= request.simId then
                    return false, 'inserted SIM changed'
                end
                local err
                returnedSim, err = buildItem('phone_sim', 1, nil, handset.info.phoneSimInfo)
                if not returnedSim or not returnedSim.unique then return false, err or 'unsupported SIM item' end
                local freeSlot = ext.placement({ type = 'player', items = items, slots = config.playerSlots },
                    returnedSim, nil, 1)[1]
                if not freeSlot then return false, 'no free slot' end
                returnedSim.slot = freeSlot
                items[freeSlot] = returnedSim
                handset.info.phoneSimId, handset.info.phoneSimInfo = nil, nil
            end
        end
        handset.metadata = inventory.copy(handset.info)
        if op ~= 'resell' then items[slot] = handset end
        local saleShop, saleStock
        if saleShopKey then
            saleShop = getInventory(saleShopKey)
            if not saleShop or saleShop.type ~= 'shop' then return false, 'shop not found' end
            local allowed, accessErr = canAccess(src, saleShop)
            if not allowed then return false, accessErr end
            saleStock = inventory.copy(saleShop.stock or saleShop.items or {})
            for _, stocked in pairs(saleStock) do
                local metadata = stocked.info or stocked.metadata
                if metadata and metadata.handsetId == serial then return false, 'handset already stocked' end
            end
            local saleSlot = inventory.firstFreeSlot(saleStock, saleShop.slots)
            if not saleSlot then return false, 'phone shop is full' end
            local stockItem, stockErr = buildItem(handset.name, 1, saleSlot, handset.info)
            if not stockItem then return false, stockErr end
            copyItemExtensions(stockItem, handset)
            stockItem.price = request.salePrice
            saleStock[saleSlot] = stockItem
            if inventory.totalWeight(saleStock) > saleShop.maxWeight then return false, 'phone shop is over weight' end
        end
        -- Phone-service amounts are exact, untaxed amounts, including refunds.
        -- No yielded SQL belongs inside this bounded inventory/money operation.
        local moneyAction = op == 'resell' and 'addMoney' or 'removeMoney'
        local refundAction = op == 'resell' and 'removeMoney' or 'addMoney'
        local beforeRevision = revision(playerKey(src))
        local beforeShopRevision = saleShopKey and revision(saleShopKey)
        if moneyAmount and moneyAmount > 0 then
            local paid, err = exports.kora_core[moneyAction](exports.kora_core, src, 'bank', moneyAmount, 'kora_phone-' .. op, true)
            if not paid then return false, err or 'bank service unavailable' end
        end
        local function refund()
            if moneyAmount and moneyAmount > 0 then
                local refunded = exports.kora_core[refundAction](exports.kora_core, src, 'bank', moneyAmount, 'kora_phone-service-rollback', true)
                if not refunded then Kora.logging.error('phone.compensation_failed', 'Phone bank compensation failed', { playerId = src }) end
                return refunded
            end
            return true
        end
        -- Money change event subscribers may run synchronously; never overwrite
        -- an inventory they changed while observing the payment.
        if revision(playerKey(src)) ~= beforeRevision or (saleShopKey and revision(saleShopKey) ~= beforeShopRevision) then
            if not refund() then return false, 'bank compensation failed' end
            return false, 'inventory changed during payment'
        end
        -- replacePlayerItems validates all registry definitions, capacity and
        -- unchanged physical cash before its single kora_core funnel write.
        local ok, err = replacePlayerItems(src, items)
        if not ok then
            if not refund() then return false, 'bank compensation failed' end
            return false, err
        end
        if saleShop then
            -- Same committed stock/persistence path as BuyItem; retain the
            -- individual serial instead of turning this handset into a template.
            saleShop.stock, saleShop.items = saleStock, saleStock
            bump(saleShopKey)
            broadcast(saleShopKey)
            recordAudit('phoneResale', src, { shop = request.shopId, item = handset.name,
                handsetId = serial, payout = moneyAmount, price = request.salePrice })
        end
        return true, nil, inventory.copy(op == 'resell' and handset or items[slot]), inventory.copy(returnedSim)
    end)
end

-- Compatibility aliases. The matching __cfx handlers below make these callable
-- through the qb-inventory and ox_inventory provided identities as well.
local api = {
    PhoneItemTransaction = phoneItemTransaction,
    getWeight = getWeight,
    canCarry = canCarry,
    addItem = addItem,
    removeItem = removeItem,
    getItemByName = getItemByName,
    getItemsByName = getItemsByName,
    getItemBySlot = getItemBySlot,
    getItemCount = getItemCount,
    hasItem = hasItem,
    getFreeSlot = getFreeSlot,
    moveItem = moveItem,
    clearInventory = clearInventory,
    setItems = setItems,
    createUseable = createUseable,
    getUseable = getUseable,
    useItem = useItem,
    stashGet = stashGet,
    stashSet = stashSet,
    stashOpen = stashOpen,
    dropCreate = dropCreate,
    dropTake = dropTake,
    AddItem = addItem,
    RemoveItem = removeItem,
    GetItemByName = getItemByName,
    GetItemsByName = getItemsByName,
    GetItemBySlot = getItemBySlot,
    GetItemCount = getItemCount,
    HasItem = hasItem,
    GetFreeSlot = getFreeSlot,
    CanAddItem = canCarry,
    GetFreeWeight = function(src)
        local currentWeight, maxWeight = getWeight(src)
        return maxWeight - currentWeight
    end,
    ClearInventory = clearInventory,
    SetInventory = setItems,
    CreateUsableItem = createUseable,
    OpenInventory = openQbInventory,
    CloseInventory = closeInventory,
    GetInventory = function(src)
        return playerItems(src)
    end,
    shopGet = shopGet,
    shopSet = shopSet,
    GetStashItems = stashGet,
    SetStashItems = stashSet,
    RegisterStash = registerStash,
    RegisterStashPolicy = registerStashPolicy,
    RebindStashPolicy = rebindStashPolicy,
    UnregisterStashPolicy = unregisterStashPolicy,
    SetStashBlocked = setStashBlocked,
    GetShopItems = shopGet,
    SetShopItems = shopSet,
    CreateTemporaryStash = createTemporaryStash,
    RegisterShop = registerShop,
    registerShop = registerShop,
    BuyItem = buyItem,
    RegisterHook = registerHook,
    ImportOxItems = importOxItems,
    RemoveHooks = removeHooks,
    registerHook = registerHook,
    removeHooks = removeHooks,
    RegisterInspectionAccess = registerInspectionAccess,
    RemoveInspectionAccess = removeInspectionAccess,
    registerInspectionAccess = registerInspectionAccess,
}

-- Every public name is reachable in BOTH cases. Half of this surface already
-- carried a lowercase alias (registerShop/registerHook/removeHooks/
-- registerInspectionAccess) and half did not, so a caller had to know which
-- half a given name fell in -- kora_ambulance called `registerStash` and got
-- "No such export". Alias by reference rather than re-declaring the closure,
-- so both cases stay the same function object. .workspace/test/smoke/contract.lua asserts
-- the pairing, so a future one-cased addition fails the suite.
api.phoneItemTransaction = api.PhoneItemTransaction
api.registerStash = api.RegisterStash
api.registerStashPolicy = api.RegisterStashPolicy
api.rebindStashPolicy = api.RebindStashPolicy
api.unregisterStashPolicy = api.UnregisterStashPolicy
api.setStashBlocked = api.SetStashBlocked
api.getShopItems = api.GetShopItems
api.setShopItems = api.SetShopItems
api.createTemporaryStash = api.CreateTemporaryStash
api.buyItem = api.BuyItem
api.importOxItems = api.ImportOxItems
api.getInventory = api.GetInventory
api.getFreeWeight = api.GetFreeWeight
api.removeInspectionAccess = api.RemoveInspectionAccess

-- These are kora_inventory-private bridge exports for kora_core only. They are not
-- advertised through qb-inventory/ox_inventory compatibility identities.
local physicalCashApi = {
    physicalCashGet = physicalCashGet,
    physicalCashAdd = physicalCashAdd,
    physicalCashRemove = physicalCashRemove,
    physicalCashSet = physicalCashSet,
    physicalCashTransfer = physicalCashTransfer,
    physicalCashImport = physicalCashImport,
    physicalCashCanImport = physicalCashCanImport,
}
-- Capture the calling resource where each export ENTERS: deeper in the call
-- (and after any yield) GetInvokingResource() no longer names the caller, so
-- the audit log reads it from this per-coroutine context instead.
-- Only the exports that can create (or, optionally, remove) items are wrapped,
-- so read-only exports pay nothing.
do
local captureInvoker = inventory.auditLog and inventory.auditLog.wrapExport or function(fn) return fn end
local auditedExports = {
    addItem = true, AddItem = true, removeItem = true, RemoveItem = true,
    setItems = true, SetInventory = true, stashSet = true, SetStashItems = true,
    buyItem = true, BuyItem = true,
}
for name, fn in pairs(api) do
    exports(name, auditedExports[name] and captureInvoker(fn) or fn)
end
end
for name, fn in pairs(physicalCashApi) do
    exports(name, fn)
end
exports('getPersistenceStatus', getPersistenceStatus)
exports('deleteLegacyPoliceTrash', deleteLegacyPoliceTrash)
inventory.api = api

-- One bucket per player for every request channel below; the raw events skip kora_lib's gateway,
-- so they are limited here (needs kora_lib with Kora.guard). Config.kora_inventory.requestRateLimit.max = 0 turns it off.
local function withinRequestRate(src)
    local limit = config.requestRateLimit
    if type(limit) ~= 'table' or (tonumber(limit.max) or 0) < 1 then return true end
    local allowed = Kora.guard.rate(src, 'inventory:request', math.floor(limit.max), math.floor(tonumber(limit.window) or 10000))
    if not allowed then Kora.guard.violation(src, 'inventory.rate') end
    return allowed
end

RegisterNetEvent('kora_inventory:server:open', function(invType, data)
    if GetInvokingResource() or not withinRequestRate(source) then
        return
    end
    local ok, result = openInventory(source, invType, data)
    if not ok then
        TriggerClientEvent('kora_inventory:client:rejected', source, result)
    end
end)
RegisterNetEvent('kora_inventory:server:close', function(token)
    if GetInvokingResource() then
        return
    end
    if sessions[source] and sessions[source].token == token then
        close(source, 'requested')
    elseif type(token) == 'string' then
        -- No such session here (already closed, expired, or lost across a
        -- restart): still answer, or the client keeps NUI focus on a dead panel.
        TriggerClientEvent('kora_inventory:client:sessionClosed', source, token, 'closed')
    end
end)
-- Every path answers: transfer never raises into the callback layer and always
-- returns (ok, result), so the client's request can never be left pending.
local function replyingTransfer(src, request)
    local called, ok, result, extra = pcall(transfer, src, request)
    if not called then
        Kora.logging.error('transfer.failed', 'Transfer failed', { error = tostring(ok) })
        return false, 'transfer failed'
    end
    if ok == nil then
        return false, 'transfer failed'
    end
    return ok, result, extra
end
inventory.replyingTransfer = replyingTransfer
RegisterNetEvent('kora_inventory:server:transfer', function(request)
    if GetInvokingResource() or not withinRequestRate(source) then
        return
    end
    local ok, result = replyingTransfer(source, request)
    if not ok then
        TriggerClientEvent('kora_inventory:client:rejected', source, result)
    end
end)
RegisterNetEvent('kora_inventory:server:intent', function(request)
    if GetInvokingResource() or not withinRequestRate(source) then
        return
    end
    local ok, result = handleIntent(source, request)
    if not ok then
        TriggerClientEvent('kora_inventory:client:rejected', source, result)
    elseif type(request) == 'table' and request.action == 'give' and config.closeOnGive ~= false then
        -- The bundled UI's give goes through here; close its panel once the give committed.
        close(source, 'give')
    end
end)
-- These callbacks share the request bucket above instead of kora_lib's default per-callback limit.
Kora.callback.register('kora_inventory:server:open', function(src, invType, data)
    if not withinRequestRate(src) then return false, 'too many requests' end
    return openInventory(src, invType, data)
end, { rateLimit = false })
-- Server-side time a request took, logged when it exceeds
-- Config.kora_inventory.slowRequestMs (0 turns it off). The server answers a move
-- in a few milliseconds; if a tester still sees seconds, this line is how to
-- tell the server's share of the wait from the network's and the client's.
local function timedRequest(action, src, handler, request)
    local started = GetGameTimer()
    local called, ok, result, extra = pcall(handler, src, request)
    local elapsed = GetGameTimer() - started
    local threshold = tonumber(config.slowRequestMs) or 0
    -- Opening a searched bag runs its progress bar inside the request.
    if threshold > 0 and elapsed >= threshold and not (type(request) == 'table' and request.action == 'openTargetContainer') then
        Kora.logging.warn('request.slow', 'Slow inventory request', { action = action, playerId = src, elapsedMs = elapsed })
    end
    return called, ok, result, extra
end

Kora.callback.register('kora_inventory:server:transfer', function(src, request)
    if not withinRequestRate(src) then return false, 'too many requests' end
    local called, ok, result, extra = timedRequest('transfer', src, replyingTransfer, request)
    if not called then
        error(ok, 0)
    end
    return ok, result, extra
end, { rateLimit = false })
Kora.callback.register('kora_inventory:server:intent', function(src, request)
    if not withinRequestRate(src) then return false, 'too many requests' end
    local called, ok, result, extra = timedRequest('intent', src, handleIntent, request)
    if not called then
        error(ok, 0)
    end
    return ok, result, extra
end, { rateLimit = false })

-- Direct request transport for the bundled UI (Config.kora_inventory.ui.directTransport).
-- One reliable event in, one out: the verdict is sent the moment the handler
-- returns, after the patches it produced (same ordered channel, so the client
-- applies the new inventories before it hears "ok"). It skips kora_lib's
-- callback layer -- a token handshake, two cross-resource hops and a promise
-- await on the client -- which added latency to every drag and which a request
-- could silently fall out of (a dropped token means no answer at all). The
-- callbacks above stay registered for third-party renderers.
local directHandlers = { transfer = replyingTransfer, intent = handleIntent }
RegisterNetEvent('kora_inventory:server:call', function(requestId, action, request)
    if GetInvokingResource() then
        return
    end
    local src = source
    if not withinRequestRate(src) then
        if type(requestId) == 'number' then
            TriggerClientEvent('kora_inventory:client:callResult', src, requestId, false, 'too many requests')
        end
        return
    end
    if type(requestId) ~= 'number' or requestId < 1 or requestId % 1 ~= 0 or requestId > 2 ^ 31 then
        return
    end
    local handler = type(action) == 'string' and directHandlers[action] or nil
    if not handler then
        TriggerClientEvent('kora_inventory:client:callResult', src, requestId, false, 'unsupported request')
        return
    end
    local called, ok, result = timedRequest(action, src, handler, request)
    if not called then
        Kora.logging.error('request.failed', 'Inventory request failed', { action = action, error = tostring(ok) })
        ok, result = false, 'request failed'
    end
    TriggerClientEvent('kora_inventory:client:callResult', src, requestId, ok == true, result)
end)
-- Legacy hotbar event: never trust the transmitted item record. The only
-- accepted slot is resolved again from kora_core-owned PlayerData before use.
RegisterNetEvent('QBCore:Server:UseItem', function(item)
    if type(item) ~= 'table' then
        return
    end
    local slot = math.floor(tonumber(item.slot) or 0)
    local owned = slot > 0 and getItemBySlot(source, slot) or nil
    if owned and owned.name == item.name then
        useItem(source, slot)
    end
end)

-- Persistence is deliberately a secondary-store concern. Hydrating happens
-- only after its schema setup succeeds; malformed rows remain quarantined
-- by that module instead of being silently loaded into live state.
AddEventHandler('kora_inventory:server:persistenceReady', function()
    local persistence = inventory.persistence
    if not persistence or not persistence.restoreAll then
        return
    end
    local restored, rejected = persistence.restoreAll()
    if not restored then
        persistenceRestoreError = tostring(rejected or 'secondary inventory restore failed')
        Kora.logging.error('persistence.restore_failed', 'Secondary inventory restore failed', { error = persistenceRestoreError })
        return
    end
    for _, inv in ipairs(restored) do
        inv.key = key(inv.type, inv.id)
        local current = inventories[inv.key]
        if current then
            if current._registered then
                inv.temporary = current.temporary
                ext.refreshRegistration(inv, current)
                if current.accessRequired and not current.access then
                    -- Keep a required callback unless re-registration removed it.
                    inv.accessRequired = true
                    if persistence.markDirty then persistence.markDirty(inv) end
                end
            else
                inv._suppliedOptions = current._suppliedOptions
                if current._suppliedOptions then
                    applySecondaryOptions(inv, current, current._suppliedOptions)
                end
                -- Domain open flows may have rebound a callback after loading.
                if current.access then
                    inv.access = current.access
                    inv.accessRequired = true
                elseif current.accessRequired then
                    inv.accessRequired = true
                end
                if persistence.markDirty then
                    -- Replace startup snapshots with the hydrated contents.
                    persistence.markDirty(inv)
                end
            end
        end
        inventories[inv.key] = inv
    end
    for _, bad in ipairs(rejected or {}) do
        Kora.logging.warn('persistence.malformed_ignored', 'Ignored malformed persisted inventory', { inventoryType = bad.type, inventoryId = bad.id, reason = bad.reason })
        TriggerEvent('kora_inventory:server:persistenceRejected', inventory.copy(bad))
    end
    persistenceHydrated, persistenceRestoreError = true, nil
    Kora.logging.info('persistence.restored', 'Restored secondary inventories', { count = #restored })
    TriggerEvent('kora_inventory:server:ready', getPersistenceStatus())
end)

-- Writes made by another server resource through kora_core's public mutation
-- funnel remain kora_core-owned. We only advance the session revision and push a
-- replacement view, so an open shared panel cannot overwrite that change.
AddEventHandler('kora_core:server:inventoryChanged', function(src)
    if ownPlayerWrites[src] then
        return
    end
    if not getInventory(playerKey(src)) then
        return
    end
    bump(playerKey(src))
    broadcast(playerKey(src))
end)

AddEventHandler('playerDropped', function()
    busySlots[source], lastBusyNotify[source] = nil, nil
    inventory._organize.forget(source)
    dropViewers[source] = nil
    close(source, 'disconnected')
end)
AddEventHandler('onResourceStop', function(name)
    for _, inv in pairs(inventories) do
        if inv.policyOwner == name then
            inv.access, inv.accessRequired = nil, true
            closeSessionsFor(inv.key, 'stash policy unavailable')
        end
    end
    if name == resourceName then
        -- Do not unregister physical cash here. A restart gap must fail closed
        -- in kora_core rather than silently create a second ledger balance.
        for src in pairs(sessions) do
            close(src, 'resource stopped')
        end
    end
    if inventory.vehicles and inventory.vehicles.cleanupResource then
        inventory.vehicles.cleanupResource(name)
    end
    ext.removeHooksOwnedBy(name)
    for id, hook in pairs(inspectionHooks) do
        if hook.owner == name then
            inspectionHooks[id] = nil
        end
    end
end)

CreateThread(function()
    Wait(0)
    local policy = cashPolicy()
    if not policy then
        return
    end
    local ok, err = exports.kora_core:registerPhysicalCash(policy.account)
    if not ok then
        Kora.logging.error('cash.enable_failed', 'Physical cash was not enabled', { error = tostring(err) })
        return
    end
    cashItemsActive = true
    Kora.logging.info('cash.enabled', 'Physical cash enabled', { account = policy.account, item = policy.item })
end)

CreateThread(function()
    while true do
        Wait(5000)
        for src, session in pairs(sessions) do
            if now() > session.expires then
                close(src, 'expired')
            elseif session.secondary then
                local inv = getInventory(session.secondary)
                if inv and not sameDropBucket(src, inv) then
                    close(src, 'different routing bucket')
                end
            end
        end
        -- Reuse cleanup to refresh local bags when another resource changes a bucket.
        for src, bucket in pairs(dropViewers) do
            local current = GetPlayerRoutingBucket(src)
            if current ~= bucket then
                dropViewers[src] = current
                TriggerClientEvent('kora_inventory:client:dropsUpdated', src, ext.dropList(src))
            end
        end
    end
end)
