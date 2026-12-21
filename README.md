> [!WARNING]
> **Kora Framework is in alpha and actively being developed.**
>
> This resource is a work in progress. Features may be incomplete or unstable,
> and APIs, configuration, and behavior may change. It is not ready for production use.
>
> **Help shape Kora:** try it out, share feedback, report bugs through this
> repository’s Issues, and contribute improvements through pull requests.

# kora_inventory

The server-authoritative inventory of the Kora framework, with a bundled NUI. Player items stay in `kora_core` (`PlayerData.items`); this resource owns stashes, shops, ground drops, vehicle storage, containers, evidence, crafting, weapons and trades.

## Features

- Player inventory (41 slots / 120 kg by default), drag and drop, split, give, drop, use.
- Shared, per-citizen and temporary stashes; ground drops; bundled 24/7, liquor, Ammu-Nation and vending shops plus `RegisterShop`.
- Vehicle trunk and glovebox, portable item containers, evidence and confiscation.
- Headless crafting API, weapon serials/durability/ammo and visible weapon carry.
- Idempotent item/cash exchanges for trusted resources and a two-sided player trade window.
- Hooks (`registerHook`) for other resources to validate or veto actions.

Full documentation: [.workspace/docs/](.workspace/docs/index.md).

## Requirements

`kora_theme`, `kora_lib`, `kora_sql`, `kora_core`, `kora_target`, plus a database configured for `kora_sql`. No other inventory resource may run next to it.

## Installation

1. Install with the [Kora installer](https://github.com/KoraFiveM/kora-installer) or the [txAdmin recipe](https://github.com/KoraFiveM/txAdminRecipe) (the normal path), or copy this folder into your `resources` directory.
2. Start order: `kora_theme`, `kora_lib`, `kora_sql`, `kora_core`, `kora_target`, then `ensure kora_inventory` before the resources that grant, remove or sell items. Its tables are created automatically on first start.

## Configuration

Settings live in `config.lua` and `config/`. Debug output is off by default.

## Commands

`/inventory`, `/openInv`, `/closeInv`, `/trunk`, `/hood`, `/trade`, `/invaudit`, `kora_inventory-migrate`. See [.workspace/docs/commands.md](.workspace/docs/commands.md).

## Compatibility

`kora_inventory` `provide`s `qb-inventory`, `ox_inventory` and `qb-weapons`, with qb-style and ox-style exports, hooks and events, so scripts written for those resources keep working. A real `qb-inventory`, `ox_inventory` or `qb-weapons` must not run alongside it (the resource refuses to start). See [.workspace/docs/compatibility.md](.workspace/docs/compatibility.md).

## Licence

GPL-3.0, see [LICENSE](LICENSE).
