---
title: Compatibility
sidebar_position: 7
---

# Compatibility identities

`fxmanifest.lua` declares `provide 'qb-inventory'`, `provide 'ox_inventory'` and `provide 'qb-weapons'`. Resources calling those names reach kora_inventory. The qb and ox surfaces are published as separate identities by `server/compat/providers.lua` (a namespace distinct from kora_inventory's own exports), so same-named functions keep their different upstream signatures and return shapes. A compat module never calls `exports()` itself.

The exact names are pinned in `.workspace/test/contracts/upstream.lua` (qb-inventory commit `5edddc3`, ox_inventory commit `ce8ad4c`) and checked by `.workspace/test/smoke/provider_contract.lua`.

## qb-inventory

Server exports: `AddHook`, `AddItem`, `AddListener`, `AddToStash`, `CanAddItem`, `ClearInventory`, `ClearStash`, `CloseInventory`, `CreateInventory`, `CreateShop`, `GetFirstSlotByItem`, `GetFreeWeight`, `GetInventory`, `GetItemByName`, `GetItemBySlot`, `GetItemCount`, `GetItemsByName`, `GetSlots`, `GetSlotsByItem`, `GetTotalWeight`, `HasItem`, `LoadInventory`, `OpenInventory`, `OpenInventoryById`, `OpenShop`, `RemoveFromStash`, `RemoveHook`, `RemoveInventory`, `RemoveItem`, `RemoveListener`, `SaveInventory`, `SetInventory`, `SetItemData`, `UseItem`. Client: `HasItem`.

- `AddItem` and `RemoveItem` accept a player source or a stash, `trunk-<plate>`, `glovebox-<plate>`, `drop-<id>` or temporary identifier. Unknown inventories are refused; shops, evidence, confiscation and portable containers are not reachable. `RemoveItem` without a slot drains matching slots.
- `HasItem` accepts string, array and `name = count` forms, counted across slots.
- `OpenInventory(src)` with no identifier opens the player's own inventory. `CreateInventory` on an existing stash refreshes label, slots and max weight.
- Legacy `qb-inventory:server:OpenInventory` / `inventory:server:OpenInventory` (`type, id`) open only inventories the server already knows, through the normal checks; client-supplied capacity or stock is ignored, and trunk and glovebox are refused.
- Hooks `ItemMoved`, `ItemDropped`, `ItemUsed`, `ItemBought`, `ItemAdded`, `ItemRemoved`, `InventoryOpened`, `ShopOpened` are implemented on top of the ox hook engine. Opening the player's own inventory raises no `InventoryOpened`.
- Client events handled: `qb-inventory:client:openInventory`, `closeInv`, `updateInventory`, `ItemBox`, `requiredItems`, `giveAnim` plus the `inventory:client:*` aliases; `hotbar`, `setupDropTarget`, `removeDropTarget` and `qb-inventory:server:RobPlayer` are no-ops. Server events: `qb-inventory:server:closeInventory`, `useItem`, `UseItem`, `openDrop`, `openVending`, `OpenInventory` and `SetIsOpenState` (no-op).
- Callbacks: `qb-inventory:server:GetCurrentDrops`, `createDrop`, `attemptPurchase`, `giveItem`.

## ox_inventory

Server and client exports listed in `.workspace/test/contracts/upstream.lua` are provided (for example `Items`, `ItemList`, `Search`, `GetItemCount`, `RegisterShop`, `RegisterStash`, `CreateTemporaryStash`, `CustomDrop`, `CreateDropFromPlayer`, `registerHook`, `removeHooks`, `useItem` on the server; `openInventory`, `closeInventory`, `Progress`, `Keyboard`, `notify` and others on the client). The client adapters map ox notification positions onto kora_lib placements (`center-left` and `center-right` keep their side but use the top edge), preserve multi-select input rows and map progress scenarios and props onto kora_lib.

## Legacy image paths

Some NUIs load item artwork straight from the old inventory's folder, for example `nui://ox_inventory/web/images/water.png` or `nui://qb-inventory/html/images/water_bottle.png`. `provide` does not cover these URLs: FiveM serves `nui://<name>/...` only from a running resource whose folder is literally called `<name>`. Two optional image-path stubs supply those folders without a second copy of the artwork:

| Stub | Repository | Folder it fills |
| --- | --- | --- |
| `ox_inventory` | `KoraFiveM/ox_inventory` | `web/images/` |
| `qb-inventory` | `KoraFiveM/qb-inventory` | `html/images/` |

A stub is a manifest with `kora_inventory_image_stub 'yes'`, `dependency 'kora_inventory'` and a `files` entry. It runs no code and keeps no images in Git.

**Install.** Put the stub in your resources under its exact name (any category nesting FXServer scans works) and add one line per stub to `server.cfg`:

```bash title="server.cfg"
add_filesystem_permission kora_inventory write ox_inventory
add_filesystem_permission kora_inventory write qb-inventory
```

FXServer only lets a resource's scripts write inside that resource; the line lets kora_inventory create links in the stub's folder and nothing else. The command is accepted only while `server.cfg` is executing. No `ensure` is needed for a stub; an existing `ensure` line is harmless.

**What happens on start.** `server/compat/image_links.js` runs while kora_inventory is starting:

1. It finds every resource marked `kora_inventory_image_stub 'yes'` named `ox_inventory` or `qb-inventory`, and reads both folders from `GetResourcePath`, so any layout works.
2. It links the names each stub's consumers request: `<item name>.png` for `ox_inventory`; each definition's `image` filename (what `QBCore.Shared.Items[name].image` holds) plus `<item name>.png` for `qb-inventory`. A name points at the artwork kora's own UI shows for that item (definition `image`, then `<name>.<ext>` in the default extension order `webp`, `png`, `gif`, `jpg`), looked up in `images/` (the only copy of item artwork), so a `.png` name may point at a `.webp` file. Definitions come from `exports.kora_core:allShared('items')` at that moment. Nothing else is linked: FXServer packs a link's bytes under every name it has, so every extra name grows the players' download.
3. Links are symbolic links with absolute targets, rebuilt on every start, so a moved server folder heals on the next start. Where symbolic links are refused (Windows without Developer Mode or administrator), it falls back to hard links, which need both resources on the same drive. Files and links the server owner put in the folder are never overwritten; an identical copy left by the old copying stub is replaced by a link. Names it created are tracked in the stub's `.kora_image_links.json` so stale links are removed.
4. It starts the stub with `ensure`, or `restart`s it if the links changed while it was running, so the stub's packed files include the links.

The stub has to be started from there. kora_inventory `provide`s the stub's name, and once kora_inventory has started, FXServer resolves `start ox_inventory` back to kora_inventory, which is already running. That has two consequences:

- Do not `restart ox_inventory` / `ensure ox_inventory` (or the qb name) to refresh a stub: the stop half reaches the stub, the start half reaches kora_inventory, and the stub stays stopped. kora_inventory logs `image_links.stub_stopped` when this happens. Run `restart kora_inventory` instead; it also picks up new artwork.
- `restart kora_inventory` stops the stubs (they depend on it) and starts them again.

Log codes (through `Kora.logging`): `image_links.synced` (counts per stub: `created`, `replaced`, `removed`, `unchanged`, `kept`, `failed`, and `mode` `symlink` or `hardlink`), `image_links.permission_missing` (with the exact `add_filesystem_permission` line), `image_links.stub_not_started`, `image_links.stub_stopped`, `image_links.items_unavailable` and `image_links.unknown_stub`. `server/compat/providers.lua` does not treat a marked stub as a provider conflict; an unmarked `ox_inventory` or `qb-inventory` still is.

## qb-weapons

kora_inventory provides `qb-weapons` so resources that only depend on it keep starting. It accepts the legacy draw, holster, ammo, durability and read-only ammo callback names and routes them to the current lifecycle. Legacy client item tables are reduced to a slot and the real item is read from the player's inventory; reported ammo can only decrease and reported quality can only consume durability. The repair-station and attachment-item systems are not recreated: the old repair and attachment callbacks are registered and refuse. The client export `getConfigWeaponAttachments` is derived from the explicit component allow-lists.

## Deliberate divergences from upstream

| Area | Upstream | Here |
| --- | --- | --- |
| `SetInventoryData` | Trusts client inventory ids. | Translated onto the validated transfer funnel; only the two inventories of the caller's own session. |
| `Inventories`, `Drops`, `RegisteredShops` globals | Mutable tables other resources write to. | Not exposed. |
| `qb-inventory:server:updateDrop` | Writes drop coordinates from the client. | Inert no-op. |
| `qb-inventory:server:snowball` | Grants a weapon on a client event. | Inert no-op. |
| `SaveInventory(source, offline)` | Writes player items. | Flushes secondary inventories only; kora_core owns player persistence. |
| `GetCurrentDrops`, `createDrop` | Return contents or a networked bag. | Return ids without contents. |
| `updateInventory` | Refreshes the UI. | No-op for the server event; the session stream keeps the UI current. |
| Give distance | 5.0 | `interactionDistance` (3.0). |
| ox `GetInventory` / `Inventory` | Live instance with methods. | Detached snapshot. |
| ox `SetSlotCount`, `SetMaxWeight` | Resizes any inventory. | Refuses player inventories. |
| ox `SetMetadata` | Accepts `metadata.weight`. | Rejects it. |
| ox `addCash`, `removeCash`, `getBank`, `getCards`, `giveCard` | Work on `money` or card items. | Routed to kora_core accounts. |

Item definitions for the ox identity come from kora_core's registry, not `data/items.lua`; use `ImportOxItems` to bring ox definitions over (see [Items](./api/items.md)).
