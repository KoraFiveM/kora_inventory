fx_version 'cerulean'
game 'gta5'
lua54 'yes'

name 'kora_inventory'
author 'qbcore2'
version '0.2.2'
description 'Server-authoritative inventory with bundled NUI'

-- The NUI is only a renderer. `server.lua` remains the sole inventory authority
-- and client/ui.lua may only submit validated intents through client.lua.
provide 'qb-inventory'
provide 'ox_inventory'
-- qb-inventory now owns the weapon lifecycle too.  Keep this provider alias
-- so resources which only declare qb-weapons as a dependency can be migrated
-- without a second weapon controller running beside the inventory.
provide 'qb-weapons'

dependency 'kora_theme'
dependency 'kora_lib'
dependency 'kora_sql'
dependency 'kora_core'
dependency 'kora_target'

shared_scripts {
    '@kora_lib/init.lua',
    'config.lua',
    -- Per-feature /config editor schema (Kora.config descriptors), one file per
    -- feature so they never collide; then the single adopt call.
    'config/schema/*.lua',
    'config/adopt.lua',
    'config/shops/ammunation.lua',
    'config/shops/vendingmachine.lua',
    'config/shops/liquorstore.lua',
    'config/shops/convenience.lua',
    'shared.lua',
    -- Pure sort / stack-all planner used by the `organize` intent. No state.
    'shared/organize.lua',
    'shared/trunk_cargo.lua',
    -- Pure item decay maths (stamps, remaining life, merge/pause rules).
    'shared/decay.lua',
    -- Pure quick slot resolver (pointers to real inventory slots). No state.
    'shared/quickslots.lua',
}

server_scripts {
    '@kora_sql/init.lua',
    -- Owns secondary-inventory schema, persistence and non-destructive legacy
    -- import. It is deliberately loaded before the inventory authority.
    'server/schema.lua',
    'server/persistence.lua',
    -- Item-creation audit log. Before server.lua: the export wrappers there
    -- capture the invoking resource through it.
    'server/audit_log.lua',
    'server.lua',
    -- Admin tools: the omnipack catalogue/open path and the /invaudit and
    -- /omnipack commands (ACE-gated; see docs/security.md).
    'server/omnipack.lua',
    'server/admin_tools.lua',
    'server/recovery.lua',
    -- Item decay runtime (lazy expiry through the mutation funnel + sweep).
    'server/decay.lua',
    'server/exchange.lua',
    -- Two-player confirmed trade: the pure rules (no natives), then the
    -- wiring onto the inventory authority, intents and net events.
    'server/trade_state.lua',
    'server/trade.lua',
    'server/crafting.lua',
    -- Weapon/consumable use handlers.  The ammunition loader looks up
    -- crafting.lua's server-only per-round ballistics API at call time.
    'server/useables.lua',
    -- Drag-to-combine recipes and the `combine` intent handler (resolves
    -- crafting.lua's capacity check per call, so it only needs server.lua).
    'server/combine.lua',
    'server/vehicles.lua',
    'server/trunk_cargo.lua',
    'server/containers.lua',
    -- Water damage for electronics (Config.kora_inventory.waterDamage, off by default).
    'server/water_damage.lua',
    -- Visible weapon carry + draw/holster pacing. Loads after useables.lua,
    -- whose weapon handler delegates to it at call time, and after
    -- crafting.lua so weapon metadata rules are already in place.
    'server/weaponcarry.lua',
    -- Weapon jams, repair kits, cleaning and repair counters. Acts on the
    -- weapon weaponcarry.lua records as drawn, so it loads after it.
    'server/weapon_upkeep.lua',
    -- Narrow adapter for the legacy qb-weapons event/callback names.  This
    -- comes after the authoritative weapon modules so it can resolve slots,
    -- ammunition and durability from kora_inventory state rather than trusting
    -- the old client item payloads.
    'server/compat/qb_weapons.lua',
    'server/shops/location_policy.lua',
    'server/shops/ammunation.lua',
    'server/shops/vendingmachine.lua',
    'server/shops/liquorstore.lua',
    'server/shops/convenience.lua',
    -- Server-only compatibility helpers. Each builds a table which
    -- server/compat/providers.lua publishes under its provider identity; a
    -- compat module never calls exports() itself. The identities are LIVE and
    -- their surfaces are enforced against test/contracts/upstream.lua by
    -- test/smoke/provider_contract.lua.
    'server/compat/qb.lua',
    -- AddHook/AddListener registry; subscribes to the engine's hook dispatcher.
    'server/compat/qb_hooks.lua',
    -- Upstream qb-inventory's net-event transport, translated onto the
    -- validated transfer funnel. Loads after server.lua (needs I.api/I.internal)
    -- and after compat/qb.lua purely to keep the qb surface together.
    'server/compat/qb_events.lua',
    -- Upstream qb-inventory's QBCore callbacks (drops, purchase, give).
    'server/compat/qb_callbacks.lua',
    'server/compat/ox.lua',
    'server/compat/providers.lua',
    -- Optional image-path stubs (KoraFiveM/ox_inventory, KoraFiveM/qb-inventory):
    -- the Lua log sink, then the Node helper that links this resource's artwork
    -- into them and starts them. Node because Lua cannot create links; last so
    -- the conflict check above has already run. See docs/compatibility.md.
    'server/compat/image_stubs.lua',
    'server/compat/image_links.js',
}

client_scripts {
    '@kora_theme/client/bridge.lua',
    'client.lua',
    -- Resolves nearby recipients locally; it never exposes them to the NUI.
    'client/give_target.lua',
    -- Slot 1-5 hotbar keybinds. Loads after client.lua for KoraInventory.useGate
    -- and the legacy QBCore:Server:UseItem transport it reuses.
    'client/hotbar.lua',
    -- Quick slots: shortcuts to real inventory slots (side rail + hotkeys).
    -- Presentation and local pins only; hotkeys reuse the hotbar use path.
    'client/quickslots.lua',
    -- Ground-drop props. Presentation only; see the file header.
    'client/drops.lua',
    -- Inventory-key access to glovebox/trunk; intent only, the server resolves the vehicle.
    'client/vehicles.lua',
    'client/trunk_cargo.lua',
    -- Reports (payload-free) that the local player has been swimming.
    'client/water_damage.lua',
    -- ALT-menu trunk/hood toggles and the /trunk and /hood commands.
    'client/vehicle_doors.lua',
    'client/shops/ammunation.lua',
    'client/shops/vendingmachine.lua',
    'client/shops/liquorstore.lua',
    'client/shops/convenience.lua',
    -- Clerk peds at the 24/7 and liquor counters (Config.ShopClerks). Before
    -- shop_hints so it can drop the label where a clerk stands.
    'client/shop_clerks.lua',
    -- Optional marker/text at fixed shop points (Config.ShopHints).
    'client/shop_hints.lua',
    -- Legacy qb-inventory event/command adapter. It has no NUI authority and
    -- only routes requested targets through client.lua's validated transport.
    'client/compat.lua',
    'client/compat/ox.lua',
    -- Native instructional-buttons overlay (controls toggle); ui.lua looks it up
    -- at call time to hide it whenever the session closes.
    'client/controls.lua',
    'client/ui.lua',
    -- /invaudit overlay (read-only admin viewer); reuses ui.lua's NUI focus.
    'client/admin_ui.lua',
    -- Trade request/answer prompt, /trade and its keybind; renders the
    -- server's trade view through client/ui.lua. Intent only.
    'client/trade.lua',
    'client/useables.lua',
    -- Progress bar for the `combine` intent and the recipe list the browser
    -- may show a confirm popover for (names and labels only).
    'client/combine.lua',
    -- Renders every player's carried weapons from the server-set state bag,
    -- and plays out the draw/holster this client was asked for. It owns the
    -- weapon half of the old client/useables.lua toggle.
    'client/weaponcarry.lua',
    -- Jam blocking/clear key, upkeep progress bar and repair counter targets.
    -- Presentation and intents only; see the file header.
    'client/weapon_upkeep.lua',
    -- Legacy qb-weapons client events, translated into the server-owned
    -- kora_inventory weapon lifecycle above.
    'client/compat/qb_weapons.lua',
    -- Optional FFT hooks: returns immediately unless fft_kora_hooks is true.
    'fft_hooks.lua'
}

ui_page 'web/build/index.html'

files {
    'locales/*.lua',
    'web/build/index.html',
    'web/build/assets/**/*',
    -- Locally hosted item artwork, served as nui://kora_inventory/images/<file>.
    -- Outside web/ deliberately: web/build is Vite's output directory, and art
    -- a server owner dropped in must not be something `pnpm build` can delete.
    --
    -- '**/*' is the recursive form FiveM honours; a bare '**' matches nothing.
    'images/**/*',
    -- The bundled legacy qb-inventory PNG set (a real folder, not a link), for
    -- consumers that embed nui://kora_inventory/html/images. The image-path
    -- stubs link to it for names images/ lacks (server/compat/image_links.js).
    'html/images/**/*'
}

-- kora_qa: Gherkin test scenarios (converted legacy tests), see [kora]/kora_qa/README.md
qa_feature 'tests/*.feature'

server_script 'kora_versioncheck.lua'
