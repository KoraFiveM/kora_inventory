-- The bundled UI is intentionally presentation-only. kora_inventory owns session
-- creation, all inventory state and every server request; this bridge just
-- translates its local client events into this resource's NUI wire contract.

-- Controls overlay (client/controls.lua): optional, so the bridge also loads
-- without it. Presentation only.
local function controlsApi()
    return KoraInventory and KoraInventory.controls
end

local function hideControls()
    local controls = controlsApi()
    if controls and controls.hide then
        controls.hide()
    end
end

local activeSession
local activeToken
local activePlayerId
local activeSecondaryId
local lastSessionChange = 0

local allowedIntents = {
    close = true,
    move = true,
    use = true,
    drop = true,
    give = true,
    buy = true,
    sync = true,
    organize = true,
    split = true,
    action = true,
    combine = true,
    -- Search: open a bag in the searched player's inventory (inventory + slot only).
    openTargetContainer = true,
    -- Player trade: offer/unoffer/cash/ready/unready/confirm/cancel, and the
    -- Trade button (resolved locally, see client/trade.lua).
    trade = true,
    tradeRequest = true,
}

local function send(action, data)
    SendNUIMessage({ action = action, data = data })
end

-- The one place presentation messages leave for the browser. Other client
-- modules that only render (client/quickslots.lua) send through this rather
-- than calling SendNUIMessage themselves.
KoraInventory = KoraInventory or {}
KoraInventory.ui = {
    send = send,
    -- Taking/releasing NUI focus for overlays that are not an inventory
    -- session (client/admin_ui.lua). Refused while a session holds the focus.
    focus = function(on)
        if on and activeSession then
            return false
        end
        SetNuiFocus(on == true, on == true)
        return true
    end,
}

local function pushTheme()
    KoraTheme.refresh()
end

-- React registers its message listener after the NUI document has loaded.
-- Keep the locale push delayed on client startup so it cannot reach the page
-- before that listener exists.
local UI_LOCALE_KEYS = {
    'inventory_label',
    'slot_item',
    'slot_number',
    'split_amount',
    'drop_amount',
    'amount',
    'all',
    'durability',
    'weight',
    'price',
    'empty_slot',
    'received',
    'purchased',
    'removed',
    'used',
    'updated',
    'item_receipts',
    'hotbar',
    'release_to_drop',
    'drag_out_to_drop',
    'updating_inventory',
    'cannot_drop',
    'action_rejected',
    'inventory_timeout',
    'too_many_moves',
    'item_unavailable',
    'shop_player_only',
    'shop_read_only',
    'choose_split_amount',
    'no_empty_slot',
    'no_other_inventory',
    'no_room_other',
    'use_player_item_only',
    'shop_item_unavailable',
    'no_destination_slot',
    'player_slot_rejects_shop_item',
    'filter_selected_item',
    'filter_items',
    'filter_all',
    'filter_weapons',
    'filter_ammo',
    'filter_consumables',
    'filter_other',
    'transfer_open',
    'personal_inventory',
    'dock_tabs',
    'dock_tab_pockets',
    'dock_tab_items',
    'close_inventory',
    'selected_item_actions',
    'selected',
    'select_an_item',
    'copy_item_details',
    'copied',
    'copy_failed',
    'copy',
    'close_item_drawer',
    'shop_item',
    'quantity_to_buy',
    'amount_to_move',
    'use_item',
    'open_container',
    'buy_amount_price',
    'give_amount',
    'no_item_description',
    'item_inspector',
    'inspect_item',
    'no_secondary_inventory',
    'open_secondary_inventory',
    'hidden_by_search',
    'select_item_help',
    'split_dialog',
    'split_title',
    'move_how_many',
    'cancel',
    'split',
    'quick_amounts',
    'quick_slots',
    'quick_slot_item',
    'quick_slot_empty',
    'quick_slot_pinned',
    'quick_slot_unpin',
    'quick_slot_pin_failed',
    'quick_drawer_collapse',
    'quick_drawer_expand',
    'loadout',
    'quick_slot_loaded',
    'quick_slot_mags',
    'item_menu',
    'menu_use',
    'menu_split',
    'menu_drop',
    'menu_give',
    'menu_copy',
    'menu_ammo_info',
    'ammo_info',
    'ammo_takes',
    'ammo_loaded',
    'ammo_rounds_value',
    'ammo_rounds_per_item',
    'ammo_fits',
    'ammo_type',
    'jammed',
    'sort_panel',
    'stack_panel',
    'panel_search',
    'panel_search_placeholder',
    'controls_show',
    'controls_hide',
    'tip_controls',
    'tips_title',
    'tip_next',
    'tip_got_it',
    'tip_drag_drop',
    'tip_quick_transfer',
    'tip_modifier_drag',
    'tip_right_click_split',
    'tip_right_click_menu',
    'tip_quick_slot',
    'tip_organize',
    'tip_layout',
    'combine',
    'combine_title',
    'combine_items',
    'closed_bag',
    'closed',
    'open_bag',
    'water_damaged',
    'decay_expires_in',
    'decay_spoiled',
    -- Admin audit viewer and omnipack search (client/admin_ui.lua, InventoryPanel).
    'audit_title',
    'audit_close',
    'audit_filter_player',
    'audit_filter_item',
    'audit_filter_resource',
    'audit_range',
    'audit_range_1h',
    'audit_range_24h',
    'audit_range_7d',
    'audit_search',
    'audit_top_resources',
    'audit_top_items',
    'audit_col_time',
    'audit_col_action',
    'audit_col_player',
    'audit_col_item',
    'audit_col_amount',
    'audit_col_inventory',
    'audit_col_resource',
    'audit_col_reason',
    'audit_empty',
    'audit_loading',
    'audit_prev',
    'audit_next',
    'audit_page',
    'audit_error',
    'audit_memory_only',
    'omnipack_search',
    'omnipack_show_more',
    'omnipack_empty',
    'trade',
    'trade_request',
    'trade_you_offer',
    'trade_they_offer',
    'trade_cash',
    'trade_cash_balance',
    'trade_set_cash',
    'trade_ready',
    'trade_unready',
    'trade_confirm',
    'trade_cancel',
    'trade_waiting',
    'trade_partner_ready',
    'trade_partner_not_ready',
    'trade_partner_confirmed',
    'trade_countdown',
    'trade_locked',
    'trade_drop_here',
    'trade_remove_offer',
    'trade_offer_amount',
    'trade_offer',
    'trade_empty_offer',
    'trade_nothing_offered',
    'trade_you_ready',
    'trade_you_confirmed',
    'trade_ends_in',
    'trade_offered',
}

local function pushLocales()
    local locales = {}
    for _, key in ipairs(UI_LOCALE_KEYS) do
        local ok, value = pcall(Kora.lang, 'ui.' .. key)
        if ok and type(value) == 'string' and value ~= 'ui.' .. key then
            locales['ui.' .. key] = value
        end
    end
    send('kora_inventory:nui:locales', locales)
end

local function uiConfig()
    return (Config.kora_inventory or {}).ui or {}
end

local function directTransport()
    return uiConfig().directTransport ~= false
end

-- How long the UI, and this bridge, wait for the server to answer a request
-- before giving up on it (ms). Config.kora_inventory.ui.moveTimeoutMs, or the
-- older moveTimeout in seconds when only that is configured. With the direct
-- transport the browser's fetch is acknowledged at once, so a long deadline
-- costs nothing (no busy cursor, no snap-back at a normal lag spike); the
-- blocking fallback keeps the short one because its fetch stays pending.
local function moveTimeoutMs()
    local ui = uiConfig()
    local ms = tonumber(ui.moveTimeoutMs)
    if not ms and tonumber(ui.moveTimeout) then
        ms = tonumber(ui.moveTimeout) * 1000
    end
    return math.floor(math.max(500, math.min(60000, ms or (directTransport() and 6000 or 1500))))
end

-- Inventory layouts the NUI knows (web/src/layouts). Anything else is treated
-- as 'classic' here and again in the page.
local LAYOUT_IDS = { 'classic', 'loadout', 'compact', 'dock' }
local LAYOUT_LABELS = { classic = 'Classic', loadout = 'Loadout', compact = 'Compact', dock = 'Dock' }
local LAYOUT_KNOWN = {}
for _, id in ipairs(LAYOUT_IDS) do
    LAYOUT_KNOWN[id] = true
end

local function knownLayout(value)
    if type(value) == 'string' and LAYOUT_KNOWN[value] then
        return value
    end
    return nil
end

local function serverLayout()
    local ui = uiConfig()
    return knownLayout(ui.layout) or 'classic'
end

-- Which layouts players may pick: booleans only, missing = allowed, and an
-- empty result still allows 'classic' so there is always something to render.
local function allowedLayouts()
    local ui = uiConfig()
    local configured = type(ui.layouts) == 'table' and ui.layouts or {}
    local allowed = {}
    for _, id in ipairs(LAYOUT_IDS) do
        allowed[id] = configured[id] ~= false
    end
    local any = false
    for _, id in ipairs(LAYOUT_IDS) do
        any = any or allowed[id]
    end
    if not any then
        allowed.classic = true
    end
    return allowed
end

-- 'split' (the dialog), 'menu' (a context menu) or 'none'. The legacy boolean
-- rightClickSplit is only read when `rightClick` is absent or invalid.
local RIGHT_CLICK_MODES = { split = true, menu = true, none = true }

local function rightClickMode(ui)
    if type(ui.rightClick) == 'string' and RIGHT_CLICK_MODES[ui.rightClick] then
        return ui.rightClick
    end
    return ui.rightClickSplit == false and 'none' or 'split'
end

local function organizeConfig()
    local organize = Config.kora_inventory.organize
    organize = type(organize) == 'table' and organize or {}
    local enabled = organize.enabled ~= false
    return {
        enabled = enabled,
        sort = enabled and organize.sort ~= false,
        stack = enabled and organize.stack ~= false,
        panelSearch = organize.panelSearch ~= false,
    }
end

local function tipsConfig()
    local tips = (Config.kora_inventory.ui or {}).tips
    tips = type(tips) == 'table' and tips or {}
    return {
        enabled = tips.enabled ~= false,
        maxShows = math.floor(Kora.util.clamp(tonumber(tips.maxShows) or 5, 1, 50)),
    }
end

local function controlsConfig()
    local controls = controlsApi()
    if controls and controls.settings then
        return controls.settings(Config.kora_inventory.ui)
    end
    return { button = true, defaultVisible = false }
end

-- Read on every push so a live config edit applies on the next open.
local function decayPresentation()
    local decay = Config.kora_inventory.decay or {}
    return {
        enabled = decay.enabled == true,
        showOnSlot = decay.showOnSlot ~= false,
        warnBelow = Kora.util.clamp(tonumber(decay.warnBelow) or 0.25, 0.0, 1.0),
    }
end

local OWN_IMAGE_SOURCE = 'nui://kora_inventory/images'
local MAX_IMAGE_SOURCES = 3

-- Ordered artwork bases for the NUI. Only `nui://<resource>/<path>` is accepted
-- (https:// only with allowRemote); the deprecated `localPath` is kept one
-- release as the first source. kora_inventory's own art is used only when no
-- valid source remains.
local function imageConfig(ui)
    local images = ui.images or {}
    local allowRemote = images.allowRemote == true
    local candidates = { images.localPath }
    for _, base in ipairs(images.sources or {}) do
        candidates[#candidates + 1] = base
    end

    local sources, seen = {}, {}
    for _, base in ipairs(candidates) do
        if type(base) == 'string' then
            base = base:gsub('/+$', '')
            local valid = not base:find('..', 1, true)
                and (
                    base:match('^nui://[%w_%-]+/[%w_%-/%.]*$') or (allowRemote and base:match('^https://[%w_%-%./]+$'))
                )
            if valid and not seen[base] and #sources < MAX_IMAGE_SOURCES then
                seen[base] = true
                sources[#sources + 1] = base
            end
        end
    end
    if #sources == 0 then
        sources[1] = OWN_IMAGE_SOURCE
    end

    return { sources = sources, extensions = images.extensions }
end

-- First configured artwork URL for an item name, for other resources' NUIs
-- (consumed through Kora.bridge.imageUrl in kora_lib).
exports('imageUrl', function(name)
    if type(name) ~= 'string' or not name:match('^[%w_%-]+$') then
        return nil
    end
    local images = imageConfig(Config.kora_inventory.ui or {})
    return ('%s/%s.%s'):format(images.sources[1], name, (images.extensions or {})[1] or 'webp')
end)

-- The presentation half of Config.kora_inventory, and the ONLY config that crosses
-- into the browser. Sent as a whole table rather than folded into the theme
-- tokens (which are CSS custom properties, not structured data), and re-sent on
-- every session open so a UI that reloaded mid-session is never left rendering
-- defaults.
-- hotbarSlots is included because the NUI draws the hotbar boundary and cannot
-- know where it is otherwise; it stays a read of the same single source
-- client/hotbar.lua binds its keys from, so the outline and the keys cannot
-- disagree.
local function pushConfig()
    local ui = Config.kora_inventory.ui or {}
    local ammoInfo = (Config.kora_inventory.weapons or {}).ammoInfo or {}
    local where = ammoInfo.where
    if where ~= 'inspector' and where ~= 'menu' then
        where = 'both'
    end

    local function weightWarnings()
        local w = type(ui.weightWarnings) == 'table' and ui.weightWarnings or {}
        local warnAt = Kora.util.clamp(tonumber(w.warnAt) or 0.75, 0.01, 1.0)
        local dangerAt = Kora.util.clamp(tonumber(w.dangerAt) or 0.95, 0.01, 1.0)
        return { enabled = w.enabled ~= false, warnAt = warnAt, dangerAt = math.max(warnAt, dangerAt) }
    end

    send('kora_inventory:nui:config', {
        -- Presentation hint only; the server decides which fields exist on items.
        ammoInfo = {
            enabled = ammoInfo.enabled ~= false,
            where = where,
            showLoaded = ammoInfo.showLoaded ~= false,
            showCompatible = ammoInfo.showCompatible ~= false,
        },
        hotbarSlots = Config.kora_inventory.hotbarSlots,
        centreWhenSolo = ui.centreWhenSolo ~= false,
        showHotbar = ui.showHotbar ~= false,
        rightClickSplit = ui.rightClickSplit ~= false,
        rightClick = rightClickMode(ui),
        optimisticMoves = ui.optimisticMoves ~= false,
        -- Drags made while a move is awaiting the server are queued rather than
        -- refused (only meaningful with optimisticMoves).
        queueMoves = ui.queueMoves ~= false,
        -- How long the UI waits for the server before rolling a move back.
        moveTimeoutMs = moveTimeoutMs(),
        -- The server's verdict arrives as `kora_inventory:nui:intentResult`
        -- instead of holding the browser's fetch open.
        directTransport = directTransport(),
        -- Read on every push so a live config change applies on the next open.
        scale = Kora.util.clamp(tonumber(ui.scale) or 1.0, 0.5, 2.0),
        images = imageConfig(ui),
        -- Item decay presentation (the server decides which items carry `decay`).
        decay = decayPresentation(),
        inspectorDecimals = Kora.util.clamp(math.floor(tonumber((Config.Inspector or {}).decimals) or 1), 0, 3),
        -- Selectable inspector text + Copy button (item as JSON, incl. metadata).
        inspectorCopy = (Config.Inspector or {}).allowCopy ~= false,
        -- Slot border thickness in CSS px.
        slotBorderWidth = math.max(1, math.min(4, tonumber((Config.Slots or {}).borderWidth) or 2)),
        -- Layout registry (web/src/layouts): server default, which ones may be
        -- picked, and whether players may choose in kora_hud's /ui editor.
        layout = serverLayout(),
        layouts = allowedLayouts(),
        playerLayoutChoice = ui.playerLayoutChoice ~= false,
        -- Quality-of-life presentation flags (all default on).
        quickTransfer = ui.quickTransfer ~= false,
        modifierDrag = ui.modifierDrag ~= false,
        quickAmounts = ui.quickAmounts ~= false,
        filters = ui.filters ~= false,
        tooltips = ui.tooltips ~= false,
        weightWarnings = weightWarnings(),
        -- Sort / Stack all buttons and per-panel search. The server enforces
        -- the same switches; these only decide what is drawn.
        organize = organizeConfig(),
        -- First-time tip card (shown at most maxShows openings per player).
        tips = tipsConfig(),
        -- Toggle button for the native controls overlay (client/controls.lua).
        controls = controlsConfig(),
        -- Drag-to-combine: recipe names + labels only (client/combine.lua). The
        -- server decides which recipe applies and what it costs.
        combine = KoraInventory.combinePresentation and KoraInventory.combinePresentation()
            or { enabled = false, recipes = {} },
        -- Player trade presentation: whether the Trade button shows, how many
        -- offer slots to draw and whether the cash field exists. The server
        -- enforces all three on every trade action regardless.
        trade = (function()
            local trade = type(Config.kora_inventory.trade) == 'table' and Config.kora_inventory.trade or {}
            return {
                enabled = trade.enabled ~= false,
                slots = math.floor(Kora.util.clamp(tonumber(trade.slots) or 8, 1, 32)),
                allowCash = trade.allowCash ~= false,
            }
        end)(),
    })
end

-- Per-player window placement from kora_hud's /ui editor (position, size,
-- which side the personal inventory sits on, and whether stashes/trunks use
-- the custom position). Presentation only: nothing here reaches the server or
-- inventory state. Without kora_hud, or with Config.kora_inventory.ui.playerLayout
-- = false, the window stays exactly as configured.
local UI_ID = 'inventory'

local function defaultPlayerLayout()
    return {
        x = 0,
        y = 0,
        scale = 1,
        placed = false,
        playerSide = 'left',
        useForTransfer = uiConfig().playerLayoutTransfer == true,
        -- nil: the server's Config.kora_inventory.ui.layout applies.
        layout = nil,
    }
end
local playerLayout = defaultPlayerLayout()

local function clampNumber(value, min, max, fallback)
    value = tonumber(value)
    if not value or value ~= value then
        return fallback
    end
    return math.max(min, math.min(max, value))
end

---Re-validated at this boundary like every other value that reaches the NUI.
local function setPlayerLayout(layout)
    local defaults = defaultPlayerLayout()
    if type(layout) ~= 'table' then
        playerLayout = defaults
    else
        local settings = type(layout.settings) == 'table' and layout.settings or {}
        playerLayout = {
            x = clampNumber(layout.x, -1, 1, 0),
            y = clampNumber(layout.y, -1, 1, 0),
            scale = clampNumber(layout.scale, 0.75, 1.25, 1),
            placed = layout.placed == true,
            playerSide = settings.playerSide == 'right' and 'right' or 'left',
            useForTransfer = type(settings.useForTransfer) == 'boolean' and settings.useForTransfer
                or defaults.useForTransfer,
            -- Whitelisted here; the page also checks it against the allowed set.
            layout = knownLayout(settings.layout),
        }
    end
    send('kora_inventory:nui:layout', playerLayout)
end

local function closeSession(reason)
    if not activeSession then
        return
    end

    -- The native overlay must never outlive the window it describes.
    hideControls()

    send('kora_inventory:nui:sessionClosed', {
        sessionId = activeSession,
        reason = reason or 'closed',
    })
    activeSession = nil
    activeToken = nil
    activePlayerId = nil
    activeSecondaryId = nil
    lastSessionChange = GetGameTimer()
    SetNuiFocus(false, false)
end

-- Payload is produced by kora_inventory only. Expected minimum wire shape is
-- { sessionId, token, player, secondary?, revision, secondaryRevision? }.
local function normalizeView(view)
    if type(view) ~= 'table' then
        return nil
    end
    -- kora_inventory's public view calls the server-side inventory identifier
    -- `key`; the web UI names this transport-only field `id`.
    local out = {}
    for key, value in pairs(view) do
        out[key] = value
    end
    out.id = view.key or view.id
    return out
end

-- These `kora_inventory:ui:*` events are explicitly local presentation events.
-- kora_inventory's network transport retains `kora_inventory:client:*`, preventing
-- a UI listener from ever accidentally re-entering a network event handler.
AddEventHandler('kora_inventory:ui:sessionOpened', function(payload)
    if type(payload) ~= 'table' or type(payload.token) ~= 'string' then
        return
    end

    activeToken = payload.token
    activeSession = payload.sessionId or payload.token
    lastSessionChange = GetGameTimer()
    local wire = {
        sessionId = activeSession,
        token = payload.token,
        revision = payload.revision or (payload.player or payload.primary or {}).revision,
        secondaryRevision = payload.secondaryRevision or (payload.secondary or {}).revision,
        player = normalizeView(payload.player or payload.primary),
        secondary = normalizeView(payload.secondary),
        expires = payload.expires,
    }
    if not wire.player then
        return
    end
    activePlayerId = wire.player.id
    activeSecondaryId = wire.secondary and wire.secondary.id
    pushTheme()
    pushConfig()
    send('kora_inventory:nui:layout', playerLayout)
    send('kora_inventory:nui:sessionOpened', wire)
    -- Quick slots are pointers into the inventory just sent; resolve them now.
    local quick = KoraInventory and KoraInventory.quickSlotsClient
    if quick and quick.push then
        quick.push(true)
    end
    SetNuiFocus(true, true)
    TriggerEvent('kora_inventory:client:requestGiveAvailability')
end)

-- Distance from the screen bottom (px) for the on-screen hotbar, from
-- Config.Hotbar. Read per call so a live config edit applies on the next show.
local function hotbarBottom()
    local settings = Config.Hotbar or {}
    local key = Kora.cache.vehicle() and 'vehicleBottomOffset' or 'bottomOffset'
    local fallback = key == 'bottomOffset' and 90 or 130
    local value = tonumber(settings[key])
    return math.floor(Kora.util.clamp(value or fallback, 0, 600))
end

-- The hotbar may be on screen while the player gets in or out; move it then.
Kora.cache.onChange('vehicle', function()
    send('kora_inventory:nui:hotbarPosition', { bottom = hotbarBottom() })
end)

-- Local presentation relay for client/hotbar.lua's show-hotbar key. Works
-- without an open session, so theme and config are pushed first.
AddEventHandler('kora_inventory:ui:hotbarShow', function(payload)
    if type(payload) ~= 'table' or activeSession then
        return
    end
    pushTheme()
    pushConfig()
    payload.bottom = hotbarBottom()
    -- Resolved quick slots (items only; shortcuts, not extra slots), unless
    -- Config.kora_inventory.quickSlots.inHotbarHud is off.
    local quick = KoraInventory and KoraInventory.quickSlotsClient
    local quickSettings = Config.kora_inventory.quickSlots
    if
        quick
        and quick.hud
        and type(quickSettings) == 'table'
        and quickSettings.enabled ~= false
        and quickSettings.inHotbarHud ~= false
    then
        payload.quick = quick.hud()
    end
    send('kora_inventory:nui:hotbar', payload)
end)

-- Patches must carry the session id so delayed traffic cannot change a later
-- session after close/reopen. kora_inventory remains authoritative on revisions.
AddEventHandler('kora_inventory:ui:sessionPatched', function(payload, legacyPatch)
    local token, patch
    if type(payload) == 'string' then
        token, patch = payload, legacyPatch
    elseif type(payload) == 'table' and type(payload.patch) == 'table' then
        -- client.lua forwards the authoritative network patch as a wrapper so
        -- the presentation event keeps its token separate from its payload.
        -- Unwrap it before normalising, otherwise no inventory patch reaches
        -- the browser and a pending UI move can never settle.
        token, patch = payload.token, payload.patch
    else
        patch, token = payload, payload and payload.token
    end
    if type(patch) ~= 'table' or token ~= activeToken then
        return
    end

    -- Accept kora_inventory's compact `{ key, revision, inventory }` patch and
    -- the normalized `{ player?, secondary? }` form for future UI consumers.
    local wire = {
        sessionId = activeSession,
        revision = patch.revision,
        secondaryRevision = patch.secondaryRevision,
        player = patch.player and normalizeView(patch.player) or nil,
        secondary = patch.secondary and normalizeView(patch.secondary) or nil,
        snapshot = patch.snapshot,
    }
    if patch.inventory then
        local changed = normalizeView(patch.inventory)
        if not changed or not changed.id then
            return
        end
        if changed.id == activePlayerId then
            wire.player = changed
        elseif changed.id == activeSecondaryId then
            wire.secondary = changed
            wire.secondaryRevision = patch.revision or patch.secondaryRevision
            wire.revision = nil
        else
            return
        end
    end
    send('kora_inventory:nui:sessionPatched', wire)
end)

AddEventHandler('kora_inventory:ui:sessionClosed', function(payload, legacyReason)
    local token = type(payload) == 'table' and payload.token or payload
    if token ~= activeToken then
        return
    end
    closeSession(type(payload) == 'table' and payload.reason or legacyReason)
end)

-- Refusals about a session that has just been closed or reopened, and the same
-- refusal repeated for a burst of identical requests, are noise: the player
-- sees one notice per distinct problem.
local STALE_REASONS =
    { ['invalid session'] = true, ['stale session'] = true, ['no active session'] = true, ['session expired'] = true }
local STALE_WINDOW, REPEAT_WINDOW = 3000, 1500
local lastNotice = { reason = nil, at = 0 }

AddEventHandler('kora_inventory:ui:rejected', function(payload)
    local reason = type(payload) == 'table' and payload.reason or payload
    local stamp = GetGameTimer()
    local text = tostring(reason or 'Action rejected')
    if STALE_REASONS[text] and stamp - lastSessionChange < STALE_WINDOW then
        return
    end
    if text == lastNotice.reason and stamp - lastNotice.at < REPEAT_WINDOW then
        return
    end
    lastNotice.reason, lastNotice.at = text, stamp
    Kora.bridge.sendNotify({
        title = KoraInventory.text('inventory.title', 'Inventory'),
        message = tostring(reason or 'Action rejected'),
        type = 'error',
    })
end)

-- A stock script reports its own item change with the legacy event, and the
-- server's receipt for the same change arrives too (the inventory owns receipts
-- for AddItem/RemoveItem). Whichever is seen second inside the window is the
-- duplicate and is dropped, so each change draws one box.
local RECEIPT_WINDOW = 5000
local seenReceipts = { native = {}, legacy = {} }

local function receiptKey(name, action)
    return ('%s:%s'):format(name, action)
end

local function takeSeen(pool, key)
    local list = pool[key]
    while list and #list > 0 do
        if GetGameTimer() - table.remove(list, 1) <= RECEIPT_WINDOW then
            return true
        end
    end
    return false
end

local function remember(pool, key)
    pool[key] = pool[key] or {}
    pool[key][#pool[key] + 1] = GetGameTimer()
end

-- This is a local presentation relay for the server-authoritative receipt
-- payload. It intentionally works without an open inventory session.
RegisterNetEvent('kora_inventory:client:itemBox', function(payload)
    if type(GetInvokingResource) == 'function' and GetInvokingResource() then
        return
    end
    if type(payload) ~= 'table' or type(payload.name) ~= 'string' then
        return
    end
    local key = receiptKey(payload.name, payload.action)
    if takeSeen(seenReceipts.legacy, key) then
        return
    end
    remember(seenReceipts.native, key)
    send('kora_inventory:nui:itemBox', payload)
end)

local legacyActions = { add = 'showAdditions', remove = 'showRemovals', use = 'showUses' }

-- Cosmetic only. A stock script triggers qb-inventory:client:ItemBox with an
-- item record; nothing in it is believed beyond the item NAME, and label and
-- artwork come from kora_core's registry. The server's itemBoxes policy applies.
AddEventHandler('kora_inventory:ui:legacyItemBox', function(itemData, action, amount)
    local policy = Config.kora_inventory.itemBoxes
    local policyField = legacyActions[action]
    if type(policy) ~= 'table' or policy.enabled ~= true or not policyField or policy[policyField] ~= true then
        return
    end
    local name = type(itemData) == 'table' and itemData.name or itemData
    if type(name) ~= 'string' then
        return
    end
    name = name:lower()
    local def = exports.kora_core:getShared('items', name) or exports.kora_core:getShared('weapons', name)
    if type(def) ~= 'table' then
        return
    end
    local key = receiptKey(name, action)
    if takeSeen(seenReceipts.native, key) then
        return
    end
    remember(seenReceipts.legacy, key)
    send('kora_inventory:nui:itemBox', {
        name = def.name or name,
        label = def.label or name,
        image = def.image,
        imageUrl = def.imageUrl,
        amount = math.max(1, math.floor(tonumber(amount) or 1)),
        action = action,
        duration = math.max(750, math.floor(tonumber(policy.duration) or 2600)),
    })
end)

-- The target resolver reports presentation state only.  While an in-world
-- target selection is active, relinquish NUI focus so kora_target can receive
-- gameplay input; restore it immediately on resolve or cancellation.
AddEventHandler('kora_inventory:ui:giveTargeting', function(payload)
    if not activeSession or type(payload) ~= 'table' then
        return
    end
    SetNuiFocus(payload.active ~= true, payload.active ~= true)
end)

-- Only a boolean crosses this presentation boundary.  Player identities and
-- recipient server ids stay in client/give_target.lua and client.lua.
AddEventHandler('kora_inventory:ui:giveAvailability', function(payload)
    if not activeSession or type(payload) ~= 'table' then
        return
    end
    send('kora_inventory:nui:giveAvailability', { available = payload.available == true })
end)

-- kora_lib computes the tokens in Lua, so this bridge does not duplicate the
-- design-system HSL math in TypeScript. kora_inventory can trigger this local
-- event after a live theme change without involving inventory authority.
AddEventHandler('kora_inventory:client:theme', KoraTheme.refresh)

RegisterNUICallback('kora_inventory:nui:intent', function(data, cb)
    if
        type(data) ~= 'table'
        or data.sessionId ~= activeSession
        or type(data.token) ~= 'string'
        or type(data.intent) ~= 'string'
        or not allowedIntents[data.intent]
        or type(data.payload) ~= 'table'
    then
        cb({ ok = false, error = 'invalid intent' })
        return
    end

    -- Direct transport: acknowledge the fetch immediately and deliver the
    -- server's verdict as an NUI message tagged with the browser's request id.
    -- Nothing is left pending in the browser, so there is no busy cursor, and
    -- the browser decides when a slow answer is a failure. Browsers that send
    -- no request id (an older bundle, the dev harness) get the blocking reply.
    local requestId = tonumber(data.requestId)
    if requestId and directTransport() then
        cb({ ok = true, pending = true, requestId = requestId })
        local delivered = false
        local function deliver(ok, err)
            if delivered then
                return
            end
            delivered = true
            send(
                'kora_inventory:nui:intentResult',
                { requestId = requestId, ok = ok == true, error = ok and nil or err }
            )
        end
        if data.intent ~= 'use' and data.intent ~= 'combine' and data.intent ~= 'openTargetContainer' then
            SetTimeout(moveTimeoutMs(), function()
                deliver(false, 'timeout')
            end)
        end
        local called, ok, result = pcall(KoraInventory.clientApi.submitIntent, {
            sessionId = data.sessionId,
            token = data.token,
            intent = data.intent,
            payload = data.payload,
            announce = false,
        })
        if data.sessionId ~= activeSession then
            -- Closed or reopened while this was in flight: the browser has
            -- already dropped its queue, so its old verdict is not reported.
            delivered = true
        elseif not called then
            Kora.logging.warn('ui.intent_failed', 'Inventory intent failed', { error = tostring(ok) })
            deliver(false, 'inventory request failed')
        else
            deliver(ok == true, type(result) == 'string' and result or 'action rejected')
        end
        return
    end

    -- The browser's fetch stays pending (busy cursor, no dragging) until cb runs,
    -- so cb runs exactly once and never later than the move deadline: if the
    -- server round trip is still outstanding then, the browser is answered
    -- { ok = false, error = 'timeout' } and the late result is dropped (the UI
    -- rolls back and asks for a resync). `use` and `combine` are exempt: they may wait on a
    -- progress bar.
    local answered = false
    local function reply(result)
        if answered then
            return
        end
        answered = true
        cb(result)
    end
    if data.intent ~= 'use' and data.intent ~= 'combine' and data.intent ~= 'openTargetContainer' then
        SetTimeout(moveTimeoutMs(), function()
            reply({ ok = false, error = 'timeout' })
        end)
    end

    -- Wait for kora_inventory's authoritative callback result, rather than
    -- acknowledging a merely-local hand-off as success. pcall'd so that an error
    -- in the transport still answers the browser.
    local called, ok, result = pcall(KoraInventory.clientApi.submitIntent, {
        sessionId = data.sessionId,
        token = data.token,
        intent = data.intent,
        payload = data.payload,
        announce = false,
    })
    if not called then
        Kora.logging.warn('ui.intent_failed', 'Inventory intent failed', { error = tostring(ok) })
        reply({ ok = false, error = 'inventory request failed' })
        return
    end
    reply({ ok = ok == true, error = ok and nil or result })
end)

RegisterNUICallback('kora_inventory:nui:close', function(data, cb)
    if type(data) == 'table' and data.sessionId == activeSession and type(data.token) == 'string' then
        TriggerEvent('kora_inventory:client:submitIntent', {
            sessionId = data.sessionId,
            token = data.token,
            intent = 'close',
            payload = {},
        })
    end
    cb({ ok = true })
end)

-- Show/hide the native controls overlay. Client-local presentation: nothing is
-- forwarded to the server. Only an open inventory session may show it, only
-- while ui.controls.button is on, and the button list is built from the config
-- as it is now, so only enabled features are listed.
RegisterNUICallback('kora_inventory:controls', function(data, cb)
    local controls = controlsApi()
    local wanted = type(data) == 'table' and data.show == true
    if not controls then
        cb({ ok = false, error = 'controls unavailable' })
        return
    end
    local ui = uiConfig()
    if wanted and activeSession and controls.settings(ui).button then
        cb({ ok = controls.show(ui), visible = controls.isVisible() })
        return
    end
    controls.hide()
    cb({ ok = true, visible = false })
end)

-- Quick slot pins are a local display preference (client KVP, per character).
-- The validation lives in client/quickslots.lua; nothing here reaches the
-- server. Registered only while quick slots are enabled.
do
    local quickSettings = Config.kora_inventory.quickSlots
    if type(quickSettings) == 'table' and quickSettings.enabled ~= false then
        RegisterNUICallback('kora_inventory:pinQuickSlot', function(data, cb)
            local quick = KoraInventory and KoraInventory.quickSlotsClient
            if not quick or not quick.pin then
                cb({ ok = false, error = 'quick slots unavailable' })
                return
            end
            local called, ok, err = pcall(quick.pin, data)
            if not called then
                cb({ ok = false, error = 'quick slot request failed' })
                return
            end
            cb({ ok = ok == true, error = ok and nil or err })
        end)
    end
end

local function editorWanted()
    return uiConfig().playerLayout ~= false
        and type(GetResourceState) == 'function'
        and GetResourceState('kora_hud') == 'started'
end

local function editorSettings()
    local settings = {
        {
            key = 'playerSide',
            label = 'Personal inventory side (stash/trunk view)',
            type = 'select',
            default = 'left',
            options = { { value = 'left', label = 'Left' }, { value = 'right', label = 'Right' } },
        },
        {
            key = 'useForTransfer',
            label = 'Use my position for stashes and trunks',
            type = 'toggle',
            default = uiConfig().playerLayoutTransfer == true,
            description = 'Off: stashes, trunks and gloveboxes open centred in the default two-panel layout.',
        },
    }
    if uiConfig().playerLayoutChoice ~= false then
        local allowed, options = allowedLayouts(), {}
        for _, id in ipairs(LAYOUT_IDS) do
            if allowed[id] then
                options[#options + 1] = { value = id, label = LAYOUT_LABELS[id] }
            end
        end
        -- A choice of one is no choice: only offer the picker when there is one.
        if #options > 1 then
            local default = serverLayout()
            if not allowed[default] then
                default = options[1].value
            end
            settings[#settings + 1] = {
                key = 'layout',
                label = 'Inventory layout',
                type = 'select',
                default = default,
                options = options,
            }
        end
    end
    return settings
end

-- The editor box is the personal inventory window at its default size,
-- centred (~540x670 px of the shared 1920x1080 root). The transfer view is
-- larger, but it is centred on the same point and scales from it too.
local function registerWithEditor()
    if not editorWanted() then
        return
    end
    pcall(function()
        exports['kora_hud']:registerUiElement({
            id = UI_ID,
            label = 'Inventory',
            group = 'Inventory',
            rect = { x = 0.359, y = 0.19, w = 0.282, h = 0.62 },
            origin = 'center center',
            movable = true,
            scalable = true,
            hideable = false,
            scaleMin = 0.75,
            scaleMax = 1.25,
            settings = editorSettings(),
        })
    end)
end

AddEventHandler('kora_hud:ui:apply', function(owner, id, layout)
    if owner ~= GetCurrentResourceName() or id ~= UI_ID then
        return
    end
    setPlayerLayout(layout)
end)

AddEventHandler('kora_hud:ui:ready', registerWithEditor)

-- The /ui editor takes NUI focus; an open inventory closes through the normal
-- close intent (the server ends the session) rather than sitting under it.
AddEventHandler('kora_hud:ui:editing', function(active)
    if active == true then
        hideControls()
    end
    if active ~= true or not activeSession or type(activeToken) ~= 'string' then
        return
    end
    TriggerEvent('kora_inventory:client:submitIntent', {
        sessionId = activeSession,
        token = activeToken,
        intent = 'close',
        payload = {},
    })
end)

AddEventHandler('onClientResourceStart', function(resource)
    if resource == 'kora_hud' and type(SetTimeout) == 'function' then
        SetTimeout(250, registerWithEditor)
    end
    if resource ~= GetCurrentResourceName() then
        return
    end
    CreateThread(function()
        Wait(2000)
        pushLocales()
    end)
end)

AddEventHandler('onResourceStart', function(resource)
    if resource == GetCurrentResourceName() then
        pushTheme()
        pushConfig()
        registerWithEditor()
    end
end)

AddEventHandler('onResourceStop', function(resource)
    if resource == GetCurrentResourceName() then
        -- kora_lib also hides a stopped resource's displays; be explicit.
        hideControls()
        closeSession('resource_stop')
    end
end)
