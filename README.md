# oblsk_items

`oblsk_items` provides the item catalog (`base_items`), owned item rows (`items`), key-based item bindings, and an item-use pipeline built on the framework's `ActionService`. It loads inside the `core` FiveM resource; restart `core` or the whole server after changing module code.

## Design

The catalog and owned state are separate. `BaseItem` describes an item type, while each `Item` stores one owner's instance or stack. This lets items share a catalog definition while keeping mutable values such as remaining charge or container contents on the individual row.

| Table | Role |
|---|---|
| `base_items` | Item definitions: name, flags, weight, template `data`, action pipeline, category, depletion settings, and respawn behavior. |
| `items` | Owned rows: `base_item_id`, `owner_type`, `owner_id`, mutable `data`, and `amount`. |
| `item_bindings` | Stable string keys such as `currency.cash` mapped to a `base_item_id`. |
| `base_item_categories` | Catalog groups with optional typed fields for category-specific item data. |

`items.owner_type` is an open string, not an enum. The `owner_id` points at the primary key for that owner type, so it has no foreign key. `HasItems.apply(Model, ownerType)` gives a persisted model a stable `itemOwner()` identity; `Item` uses the `item` type. `ItemService.add`, `remove`, and `has` also keep the numeric player-source form for active-character callers.

`BaseItemCategory.fields` describes typed data fields used by item editors. `ItemService.updateBaseItemCategoryData` accepts only declared field names and checks required values. The category table and `base_items.base_item_category_id` are nullable, so categorization is optional. `is_kept_after_respawn` is a separate catalog flag.

### Plugin bindings

Plugins declare item requirements in the table returned by `shared/config.lua`. For example:

```lua
BankingConfig.Requires = {
    bindings = {
        ['currency.cash'] = {
            live = false,
            description = 'Deposits and withdrawals',
            hint = 'A stackable item without metadata',
        },
    },
}

return BankingConfig
```

During the module register phase, Items reads each installed plugin's returned config and calls `ItemService.registerRequirements`. Other modules can register their own requirements directly. Registration records the key, its consumers, a hint, and whether every consumer permits live rebinding; it does not create an `item_bindings` row or an item automatically.

`ItemService.binding(key)` resolves the persisted key to a `BaseItem`. If a registered key has no binding row, it returns `nil`; the module reports all required but unbound keys at boot without stopping startup. If a caller asks for an unregistered key, the service warns and returns `nil`. Callers decide how to handle the missing item, usually by refusing that operation. The admin panel can inspect required keys and persisted bindings separately.

### Inventory, stacking, and depletion

`ItemService.has` sums an owner's stacks. `remove` spends oldest rows first and returns a failure without mutation when the owner lacks the requested amount. `add` can force a new row for item variants whose instance data must stay separate. Transaction helpers `queueAdd` and `queueRemove` let callers include inventory changes in a caller-owned database transaction.

`Item.isStackableWith` compares the base item, owner, and JSON-encoded instance data. It does not check `is_stackable` or `max_stack_amount`; those need the catalog row. The current direct `ItemService.add` path merges an existing row for the same owner and base item without calling that helper, and does not enforce `max_stack_amount`. Use `forceNewStack` when data-distinct variants must not merge; stack-cap enforcement remains a follow-up.

Character carry checks are separate: `ItemService.hasCapacity` enforces the module's character-wide slot and weight limits. It does not impose per-container limits, and callers must run the check before adding when they need that guard.

`base_items.step` and `step_key` describe depletion for a type, such as reducing `data.fill_ml` by `step` on each use. `BaseItem.data[step_key]` is the starting value; `Item.data[step_key]` is the mutable remaining value. `ItemService.consumeStep` clamps the result at zero and saves the instance. `Item:getWeight()` scales that item's weight by its remaining fraction. An empty item stays in inventory; removal is a separate operation.

### Use pipeline

`base_items.actions` is an ordered JSON array of `{ action_id, data }` entries. `action_id` is the integer `actions.id` managed by `ActionService`; Items does not keep a second action registry. `ItemService.use(player, item)` checks `is_useable`, resolves each action ID to its registered string, adds `item` and `baseItem` to the action data, and calls `ActionService.execute`. A caller may pass one action ID to run only a selected entry.

Because the pipeline uses `ActionService.execute`, normal action hooks and attached policies still apply. Unknown action IDs are warned about and skipped, so later entries can still run. The built-in `item:consume_step` and `item:notify` actions are registered from `server/actions/ItemActions.lua`.

## Item owners

Pass a persisted model implementing `itemOwner()` to `ItemService.add`, `remove`, or `has`. `Item` uses the module's `HasItems` trait; other modules can implement `itemOwner()` directly. The returned polymorphic type is explicit and stable, never inferred from a table name. Existing numeric player-source calls remain supported for active-character callers.

## Current scope

The module provides catalog and inventory data, owner-aware item operations, and the use pipeline. It does not provide an inventory NUI, world pickup/drop wiring, or per-container capacity rules. The separate `oblsk_inventory` plugin supplies the inventory UI layer.

## License

Licensed under the [Mozilla Public License 2.0](LICENSE).

Obelisk Framework is a product by [LYROS LLC](https://lyros.ch).
