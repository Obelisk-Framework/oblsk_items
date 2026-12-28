--- ItemService - runs a BaseItem's use pipeline (base_items.actions) through
--- the existing ActionService, and holds the pure step-consumption logic the
--- item:consume_step action delegates to.
ItemService = {}

--- Flat, framework-wide carry limits (not per-character for v1 — see
--- docs/superpowers/specs/2026-08-16-fishing-plugin-design.md). Public and
--- mutable so tests (and, later, an admin setting) can override them.
ItemService.MaxSlots = 40
ItemService.MaxWeight = 30.0

--- True only for the DB's various truthy encodings of a boolean flag. A
--- TINYINT(1) column decodes to 0 or 1, and 0 is truthy in Lua, so callers
--- must not check the raw attribute directly.
--- @param v any
--- @return boolean
local function isTruthyFlag(v)
    return v == true or v == 1 or v == '1'
end

--- Subtract baseItem.step from item.data[baseItem.step_key], clamped to >= 0,
--- and persist the item. No-op if the item type has no step_key configured.
--- Kept separate from the item:consume_step action registration below so
--- this logic stays a plain, unit-testable function.
--- @param item table Item instance
--- @param baseItem table BaseItem instance
function ItemService.consumeStep(item, baseItem)
    local key = baseItem.step_key
    if not (key and baseItem.step) then return end

    item.data = item.data or {}
    local current = item.data[key] or 0
    item.data[key] = math.max(0, current - baseItem.step)
    item:save()
end

--- Run a BaseItem's use pipeline for a given Item instance. Does nothing if
--- the item type isn't marked is_useable. Each pipeline entry's action_id is
--- an integer referencing actions.id (see ActionService); unknown ids are
--- skipped with a warning, not treated as a hard failure.
--- @param player table Player instance
--- @param item table Item instance
--- @param onlyActionDbId number|nil when given, run only the pipeline
---   entry(ies) whose action_id matches this actions.id (a context-menu
---   click on one specific resolved action); when nil, run every pipeline
---   entry as before (the generic "Use" fallback for items without
---   per-action UI yet)
function ItemService.use(player, item, onlyActionDbId)
    local baseItem = BaseItem:find(item.base_item_id)
    if not baseItem or not isTruthyFlag(baseItem.is_useable) then return end

    item.baseItem = baseItem

    for _, entry in ipairs(baseItem.actions or {}) do
        if onlyActionDbId == nil or entry.action_id == onlyActionDbId then
            local actionId = ActionService.resolveDbId(entry.action_id)
            if actionId then
                local data = baseItem:copyTable(entry.data or {})
                data.item = item
                data.baseItem = baseItem
                ActionService.execute(player, actionId, data)
            else
                print('[ItemService] WARNING: base_item #' .. baseItem.id .. ' references unknown action db id ' .. tostring(entry.action_id) .. ', skipping')
            end
        end
    end
end

--- Resolve a persisted HasItems model, while keeping the source-number form
--- working for existing character callers.
--- @param target table|number
--- @return table|nil identity { type = string, id = any }
--- @return string|nil reason
local function resolveOwner(target)
    if type(target) == 'number' then
        if type(CharacterService) ~= 'table' or type(CharacterService.getActiveCharacterId) ~= 'function' then
            return nil, 'Character module is not installed'
        end

        local characterId = CharacterService.getActiveCharacterId(target)
        if not characterId then return nil, 'No active character' end
        return { type = 'character', id = characterId }
    end

    if type(target) ~= 'table' or type(target.itemOwner) ~= 'function' then
        return nil, 'Target must implement HasItems'
    end

    local owner, reason = target:itemOwner()
    if type(owner) ~= 'table' or type(owner.type) ~= 'string' or owner.type == '' or owner.id == nil then
        return nil, reason or 'Invalid item owner'
    end

    return owner
end

--- Total amount of `baseItem` owned by this item owner, summed across stacks.
--- @param owner table { type = string, id = any }
--- @param baseItem table base_items row
--- @return number
local function ownedAmount(owner, baseItem)
    if not owner then return 0 end

    local rows = Item:where('owner_type', owner.type)
        :where('owner_id', owner.id)
        :where('base_item_id', baseItem.id)
        :get()

    local total = 0
    for _, row in ipairs(rows) do
        total = total + (row.amount or 0)
    end
    return total
end

--- @param target number|table legacy player source or persisted HasItems model
--- @param baseItem table base_items row
--- @param amount number
--- @return boolean true if the owner has at least `amount` of `baseItem`
function ItemService.has(target, baseItem, amount)
    return ownedAmount(resolveOwner(target), baseItem) >= amount
end

--- Merges `amount` into the owner's existing stack of `baseItem` if one
--- exists, otherwise creates a new stack row. Does not split across
--- `max_stack_amount` — see the module-level note on this function's known
--- limitation (fine for currency-shaped items, not a general stacker).
--- @param target number|table player source or persisted HasItems model
--- @param baseItem table base_items row
--- @param amount number
--- @param data table|nil per-instance data merged onto the stack row (new
---   stacks only — an existing stack is never overwritten with different
---   instance data, since merging two different garments into one stack
---   would lose one side's component/drawable/texture)
--- @param forceNewStack boolean|nil when truthy, skip the existing-stack
---   lookup entirely and always insert a new row — an escape hatch for
---   callers whose `data` distinguishes otherwise-identical base items
---   (e.g. clothing variants sharing one base_item_id) and must never be
---   silently merged into an existing stack
--- @return boolean, string|nil reason
function ItemService.add(target, baseItem, amount, data, forceNewStack)
    if type(amount) ~= 'number' or amount <= 0 then
        return false, 'Invalid amount'
    end

    local owner, reason = resolveOwner(target)
    if not owner then return false, reason end

    local existing = not forceNewStack and Item:where('owner_type', owner.type)
        :where('owner_id', owner.id)
        :where('base_item_id', baseItem.id)
        :first()

    if existing then
        existing:update({
            amount = existing.amount + amount,
            updated_at = Database.now(),
        })
    else
        Item:create({
            base_item_id = baseItem.id,
            owner_type = owner.type,
            owner_id = owner.id,
            amount = amount,
            data = data or {},
            created_at = Database.now(),
            updated_at = Database.now(),
        })
    end

    return true
end

--- Spends `amount` of `baseItem` from the owner's stacks, oldest row first,
--- deleting any stack that reaches zero. Fails (no mutation at all) if the
--- owner doesn't have enough — callers may check `ItemService.has`
--- first if they need to distinguish "not enough" from other failures, but
--- this also self-checks so it's safe to call directly.
--- @param target number|table player source or persisted HasItems model
--- @param baseItem table base_items row
--- @param amount number
--- @return boolean, string|nil reason
function ItemService.remove(target, baseItem, amount)
    if type(amount) ~= 'number' or amount <= 0 then
        return false, 'Invalid amount'
    end

    local owner, reason = resolveOwner(target)
    if not owner then return false, reason end

    if not ItemService.has(target, baseItem, amount) then
        return false, 'Not enough items'
    end

    local rows = Item:where('owner_type', owner.type)
        :where('owner_id', owner.id)
        :where('base_item_id', baseItem.id)
        :orderBy('id', 'asc')
        :get()

    local remaining = amount
    for _, row in ipairs(rows) do
        if remaining <= 0 then break end
        local take = math.min(remaining, row.amount)
        remaining = remaining - take
        local newAmount = row.amount - take
        if newAmount <= 0 then
            row:delete()
        else
            row:update({
                amount = newAmount,
                updated_at = Database.now(),
            })
        end
    end

    return true
end

--- Per-unit weight of a base_items row, scaled by a depleting item's
--- remaining step data the same way Item:getWeight() computes it for a
--- single instance — duplicated here (rather than reusing the Item model)
--- because hasCapacity works off raw base_items/items rows via
--- QueryBuilder, not loaded Item/BaseItem model instances.
--- @param base table base_items row
--- @param row table items row (may be nil for a not-yet-existing stack)
--- @return number
local function unitWeight(base, row)
    local w = base.weight or 0
    local key = base.step_key
    if key and base.step and row and row.data and base.data and row.data[key] and base.data[key] then
        return w * (row.data[key] / base.data[key])
    end
    return w
end

--- Total weight of everything a character carries: every top-level
--- character-owned stack, plus recursively every item stored inside a
--- container the character owns (owner_type = 'item', chained owner_id).
--- @param characterId number
--- @return number
local function totalCarriedWeight(characterId)
    local baseItemsById = {}
    local function base(id)
        if baseItemsById[id] == nil then
            baseItemsById[id] = BaseItem:find(id) or false
        end
        return baseItemsById[id] or nil
    end

    local total = 0
    local function sumOwnedBy(ownerType, ownerId)
        local rows = Item:where('owner_type', ownerType):where('owner_id', ownerId):get()
        for _, row in ipairs(rows) do
            local b = base(row.base_item_id)
            if b then
                total = total + unitWeight(b, row) * (row.amount or 1)
                sumOwnedBy('item', row.id) -- recurse into this row's own contents, if any
            end
        end
    end

    sumOwnedBy('character', characterId)
    return total
end

--- Whether granting `amount` of `baseItem` to a character owner would exceed
--- ItemService.MaxSlots or ItemService.MaxWeight. Other owner types have no
--- generic capacity rules here; inventory modules own those constraints.
--- @param target number|table player source or persisted HasItems model
--- @param baseItem table base_items row
--- @param amount number
--- @param forceNewStack boolean|nil
--- @return boolean ok
--- @return string|nil reason
function ItemService.hasCapacity(target, baseItem, amount, forceNewStack)
    local owner, reason = resolveOwner(target)
    if not owner then return false, reason end
    if owner.type ~= 'character' then return true end

    local existing = not forceNewStack and Item:where('owner_type', owner.type)
        :where('owner_id', owner.id)
        :where('base_item_id', baseItem.id)
        :first()

    local currentSlots = #Item:where('owner_type', owner.type):where('owner_id', owner.id):get()
    local projectedSlots = currentSlots + (existing and 0 or 1)
    if projectedSlots > ItemService.MaxSlots then
        return false, 'Not enough inventory space'
    end

    local projectedWeight = totalCarriedWeight(owner.id) + unitWeight(baseItem, nil) * amount
    if projectedWeight > ItemService.MaxWeight then
        return false, 'Too heavy to carry'
    end

    return true
end

local function validAmount(amount)
    return type(amount) == 'number' and amount > 0 and amount % 1 == 0 and amount < math.huge
end

--- Queue an inventory debit into a caller-owned transaction.
--- @param tx table
--- @param source number
--- @param baseItem table base_items row
--- @param amount number
--- @return boolean, string|nil reason
function ItemService.queueRemove(tx, source, baseItem, amount)
    if type(tx) ~= 'table' or type(tx.add) ~= 'function' then return false, 'Transaction required' end
    if not validAmount(amount) then return false, 'Invalid amount' end
    if type(baseItem) ~= 'table' or not baseItem.id then return false, 'Item not found' end

    local characterId = CharacterService.getActiveCharacterId(source)
    if not characterId then return false, 'No active character' end

    local rows = Item:where('owner_type', 'character'):where('owner_id', characterId)
        :where('base_item_id', baseItem.id):orderBy('id', 'asc'):get()
    local total = 0
    for _, row in ipairs(rows) do total = total + (row.amount or 0) end
    if total < amount then return false, 'Not enough items' end

    local remaining = amount
    for _, row in ipairs(rows) do
        if remaining <= 0 then break end
        local take = math.min(remaining, row.amount)
        remaining = remaining - take
        if take == row.amount then
            tx:add('DELETE FROM items WHERE id = ? AND amount = ?', { row.id, row.amount }, { expectedAffectedRows = 1 })
        else
            tx:add('UPDATE items SET amount = amount - ?, updated_at = ? WHERE id = ? AND amount >= ?',
                { take, Database.now(), row.id, take }, { expectedAffectedRows = 1 })
        end
    end
    return true
end

--- Queue an inventory credit into a caller-owned transaction.
--- @param tx table
--- @param source number
--- @param baseItem table base_items row
--- @param amount number
--- @param data table|nil
--- @param forceNewStack boolean|nil
--- @return boolean, string|nil reason
function ItemService.queueAdd(tx, source, baseItem, amount, data, forceNewStack)
    if type(tx) ~= 'table' or type(tx.add) ~= 'function' then return false, 'Transaction required' end
    if not validAmount(amount) then return false, 'Invalid amount' end
    if type(baseItem) ~= 'table' or not baseItem.id then return false, 'Item not found' end

    local characterId = CharacterService.getActiveCharacterId(source)
    if not characterId then return false, 'No active character' end

    local existing = not forceNewStack and Item:where('owner_type', 'character')
        :where('owner_id', characterId):where('base_item_id', baseItem.id):first()
    local now = Database.now()
    if existing then
        tx:add('UPDATE items SET amount = amount + ?, updated_at = ? WHERE id = ?',
            { amount, now, existing.id }, { expectedAffectedRows = 1 })
    else
        tx:add([[INSERT INTO items (base_item_id, owner_type, owner_id, amount, data, created_at, updated_at)
            VALUES (?, 'character', ?, ?, ?, ?, ?)]],
            { baseItem.id, characterId, amount, json.encode(data or {}), now, now }, { expectedAffectedRows = 1 })
    end
    return true
end

local function positiveId(value)
    local id = tonumber(value)
    if not id or id <= 0 or id >= math.huge or id % 1 ~= 0 then return nil end
    return id
end

local function respawnIdentityMatches(player, source, characterId)
    local sourceRead, currentSource = pcall(player.getSource, player)
    if not sourceRead or currentSource ~= source or
       type(PlayerService) ~= 'table' or type(PlayerService.get) ~= 'function' then return false end
    local playerRead, currentPlayer = pcall(PlayerService.get, source)
    if not playerRead or currentPlayer ~= player then return false end
    local characterRead, owner = pcall(resolveOwner, source)
    return characterRead and owner and positiveId(owner.id) == characterId
end

local function loadRespawnInventory(characterId)
    local frontier = Item:with('baseItemRelation'):where('owner_type', 'character')
        :where('owner_id', characterId):orderBy('id', 'asc'):get()
    local characterOwner, descendantOwner, seen, actions = {type = 'character', id = characterId}, {}, {}, {}

    while #frontier > 0 do
        local frontierById, parentIds = {}, {}
        for _, row in ipairs(frontier) do
            local id, ownerId = positiveId(row.id), positiveId(row.owner_id)
            if not id or seen[id] then return nil, 'Inventory contains an invalid or repeated item identity' end
            if row.owner_type == 'character' then
                if ownerId ~= characterId then return nil, 'Inventory has an invalid character owner' end
            elseif row.owner_type ~= 'item' or not descendantOwner[ownerId] then
                return nil, 'Inventory has an invalid item parent'
            end
            local base = row.baseItemRelation
            if type(base) ~= 'table' then return nil, 'Inventory references a missing base item' end

            seen[id], row.id, row.owner_id = true, id, ownerId
            row.base_item_id = positiveId(row.base_item_id)
            if not row.base_item_id then return nil, 'Inventory contains an invalid base item identity' end
            local inheritedOwner = row.owner_type == 'character' and characterOwner or descendantOwner[ownerId]
            local keep = isTruthyFlag(base.is_kept_after_respawn)
            descendantOwner[id] = keep and {type = 'item', id = id} or inheritedOwner
            frontierById[id] = row
            parentIds[#parentIds + 1] = id

            if not keep then
                actions[#actions + 1] = {kind = 'delete', row = row}
            elseif row.owner_type ~= inheritedOwner.type or ownerId ~= inheritedOwner.id then
                actions[#actions + 1] = {kind = 'move', row = row, owner = inheritedOwner}
            end
        end

        frontier = Item:with('baseItemRelation'):where('owner_type', 'item')
            :whereIn('owner_id', parentIds):orderBy('id', 'asc'):get()
        for _, child in ipairs(frontier) do
            local parentId = positiveId(child.owner_id)
            local parent = frontierById[parentId]
            if not parent or not isTruthyFlag(parent.baseItemRelation.is_container) then
                return nil, 'Inventory has contents under a missing or non-container parent'
            end
        end
    end
    return actions
end

--- Keep catalog items marked for respawn and remove the rest of the active
--- character's inventory, promoting kept descendants out of deleted containers.
--- @param player table current PlayerService Player instance
--- @return boolean, string|nil reason
function ItemService.removeItemsOnRespawn(player)
    if type(player) ~= 'table' or type(player.getSource) ~= 'function' then
        return false, 'Player instance required'
    end
    local sourceRead, source = pcall(player.getSource, player)
    if not sourceRead or type(source) ~= 'number' or source <= 0 or source >= math.huge or source % 1 ~= 0 then
        return false, 'Invalid Player source'
    end
    if type(PlayerService) ~= 'table' or type(PlayerService.get) ~= 'function' or
       PlayerService.get(source) ~= player then
        return false, 'Player session is no longer active'
    end
    local owner, reason = resolveOwner(source)
    local characterId = owner and positiveId(owner.id)
    if not characterId then return false, reason or 'Invalid active character' end
    if type(Schema) ~= 'table' or type(Schema.hasColumn) ~= 'function' then
        return false, 'Respawn retention schema cannot be verified'
    end
    local schemaChecked, hasRetentionFlag = pcall(Schema.hasColumn, 'base_items', 'is_kept_after_respawn')
    if not schemaChecked then return false, 'Could not verify respawn retention schema: ' .. tostring(hasRetentionFlag) end
    if not hasRetentionFlag then return false, 'Respawn retention flag is not installed' end

    local loaded, actions, loadError = pcall(loadRespawnInventory, characterId)
    if not loaded then return false, 'Could not inspect inventory: ' .. tostring(actions) end
    if not actions then return false, loadError end
    if #actions == 0 then return true end

    if not respawnIdentityMatches(player, source, characterId) then
        return false, 'Player or active character changed during inventory cleanup'
    end

    if type(Database.transaction) ~= 'function' then
        return false, 'Atomic inventory cleanup is unavailable'
    end

    local started, committed, outcome = pcall(Database.transaction, function()
        if type(Database.inTransaction) ~= 'function' or not Database.inTransaction() then
            error('Implicit transaction support is unavailable')
        end
        for index = #actions, 1, -1 do
            local action = actions[index]
            local row = action.row
            local query = Item:where('id', row.id):where('owner_type', row.owner_type)
                :where('owner_id', row.owner_id):where('base_item_id', row.base_item_id)
            if action.kind == 'move' then
                query:update({
                    owner_type = action.owner.type,
                    owner_id = action.owner.id,
                    updated_at = Database.now(),
                }, {expectedAffectedRows = 1})
            else
                query:delete({expectedAffectedRows = 1})
            end
        end
    end)

    if not started then return false, 'Inventory cleanup outcome is unknown: ' .. tostring(committed) end
    if committed then return true end
    if outcome == 'unsupported' then return false, 'Database connector does not support atomic cleanup' end
    if outcome == 'rolled_back' then return false, 'Inventory changed; cleanup rolled back' end
    return false, 'Inventory cleanup did not start'
end

--- Binding registry: key -> { live = bool, hint = string|nil, uses = { [pluginName] = description|true } }.
--- Populated by ItemService.registerRequirements during the module register phase
--- with each plugin's shared/config.lua Config.Requires.bindings table.
local registry = {}

--- Resolved-lookup cache: key -> BaseItem row | false (false = confirmed
--- unbound, cached so an unbound lookup doesn't re-hit the registry/DB every
--- call). `resolved[key] ~= nil` is the presence check, never truthiness.
local resolved = {}

--- @param pluginName string
--- @param bindingsTbl table|nil key -> { live, description, hint }
function ItemService.registerRequirements(pluginName, bindingsTbl)
    for key, def in pairs(bindingsTbl or {}) do
        local entry = registry[key] or { live = true, uses = {} }
        entry.live = entry.live and (def.live ~= false)
        entry.hint = entry.hint or def.hint
        entry.uses[pluginName] = def.description or true
        registry[key] = entry
    end
end

--- @param key string
--- @return table|nil the bound BaseItem's plain attributes table, or nil if unbound (or unrequired)
function ItemService.binding(key)
    local hit = resolved[key]
    if hit ~= nil then
        return hit or nil
    end

    if not registry[key] then
        print('[ItemService] WARNING: binding "' .. key .. '" is not required by any plugin')
        resolved[key] = false
        return nil
    end

    local row = ItemBinding:where('key', key):first()
    if not row then
        resolved[key] = false
        return nil
    end

    local base = BaseItem:find(row.base_item_id)
    if not base then
        print('[ItemService] ERROR: binding "' .. key .. '" points at missing item #' .. tostring(row.base_item_id))
        resolved[key] = false
        return nil
    end

    resolved[key] = base
    return base
end

--- @param key string
--- @return boolean
function ItemService.hasBinding(key)
    return ItemService.binding(key) ~= nil
end

--- @param key string
--- @return boolean whether every plugin requiring this key allows a live
---   (no-restart) rebind. false for a key nobody requires.
function ItemService.bindingIsLive(key)
    local entry = registry[key]
    return entry ~= nil and entry.live == true
end

--- Test-only: clears the module-level registry/resolved-cache between spec
--- cases. Never called from production code paths.
function ItemService.resetBindingCacheForTests()
    registry = {}
    resolved = {}
end

--- @return string[] every key any loaded plugin has registered as required
function ItemService.getRequiredBindingKeys()
    local keys = {}
    for key in pairs(registry) do
        table.insert(keys, key)
    end
    return keys
end

--- Shared upsert logic for pointing a binding key at a base item — the same
--- inline logic ItemService.createBaseItem used at creation time, extracted
--- so ItemService.setBinding can reuse it for post-creation rebinds too.
--- Invalidates the resolve cache for `key` either way.
--- @param key string
--- @param baseItemId number
local function upsertBinding(key, baseItemId)
    local existingBinding = ItemBinding:where('key', key):first()
    if existingBinding then
        existingBinding:update({
            base_item_id = baseItemId,
            updated_at = Database.now(),
        })
    else
        ItemBinding:create({
            key = key,
            base_item_id = baseItemId,
            updated_at = Database.now(),
        })
    end
    resolved[key] = nil
end

--- @return table[] every item_bindings row, each with its base_item_id and
---   (when the bound item still exists) the bound item's name
function ItemService.listBindings()
    local rows = ItemBinding:all()
    local out = {}
    for _, row in ipairs(rows) do
        local base = BaseItem:find(row.base_item_id)
        table.insert(out, {
            id = row.id,
            key = row.key,
            base_item_id = row.base_item_id,
            base_item_name = base and base.name or nil,
        })
    end
    return out
end

--- Points `key` at `baseItemId`, upserting the item_bindings row (same
--- semantics as createBaseItem's bindingKey argument, usable after creation).
--- @param key string
--- @param baseItemId number
--- @return boolean
function ItemService.setBinding(key, baseItemId)
    upsertBinding(key, baseItemId)
    return true
end

--- Deletes the item_bindings row for `key`, if any.
--- @param key string
--- @return boolean
function ItemService.clearBinding(key)
    ItemBinding:where('key', key):delete()
    resolved[key] = nil
    return true
end

--- @return table[] every base_items row
function ItemService.listBaseItems()
    return BaseItem:all()
end

--- Whitelist-updates an existing base item. `name` and the `data`/`actions`
--- JSON columns are intentionally excluded — `name` is the lookup key
--- ItemService.binding() and every plugin's Config.Requires reference by
--- string, and data/actions are config-shaped, not admin-panel-shaped.
--- @param baseItemId number
--- @param attributes table any of: description, icon, weight, is_takeable,
---   is_giveable, is_dropable, is_container, is_useable, is_stackable, max_stack_amount
--- @return boolean
local EDITABLE_BASE_ITEM_FIELDS = {
    'description', 'icon', 'weight',
    'is_takeable', 'is_giveable', 'is_dropable', 'is_container', 'is_useable', 'is_stackable',
    'max_stack_amount',
    'base_item_category_id', 'is_kept_after_respawn',
}
function ItemService.updateBaseItem(baseItemId, attributes)
    local update = {}
    for _, field in ipairs(EDITABLE_BASE_ITEM_FIELDS) do
        if attributes[field] ~= nil then
            update[field] = attributes[field]
        end
    end

    -- "Can be taken" always implies "Can be traded": if is_takeable ends up
    -- true (whether just set here or already true on the existing row),
    -- force is_giveable true too, regardless of what was separately passed.
    local resolvedTakeable = update.is_takeable
    if resolvedTakeable == nil then
        local existing = BaseItem:find(baseItemId)
        resolvedTakeable = existing and existing.is_takeable
    end
    if isTruthyFlag(resolvedTakeable) then
        update.is_giveable = true
    end

    BaseItem:find(baseItemId):update(update)

    for key, value in pairs(resolved) do
        if value and value.id == baseItemId then
            resolved[key] = nil
        end
    end

    return true
end

--- Merges only the base item's category's schema-declared field names
--- into its existing `data` JSON — every other existing `data` key is left
--- untouched. `updateBaseItem`'s own `data` exclusion is unaffected: this
--- is a separate, narrowly-scoped path for category-schema fields only.
--- @param baseItemId number
--- @param values table { [fieldName] = value, ... } — keys not declared by
---   the item's category schema are silently ignored
--- @return boolean ok false only if at least one required field resolved empty
--- @return string[] errors one entry per rejected required-but-empty field
function ItemService.updateBaseItemCategoryData(baseItemId, values)
    local baseItem = BaseItem:find(baseItemId)
    if not baseItem then
        return true, {}
    end

    local categoryId = baseItem.base_item_category_id
    if not categoryId then
        return true, {}
    end

    local category = BaseItemCategory:find(categoryId)
    local fields = (category and category.fields) or {}
    if #fields == 0 then
        return true, {}
    end

    local errors = {}
    local merged = {}
    local existing = baseItem.data or {}
    for k, v in pairs(existing) do merged[k] = v end

    for _, field in ipairs(fields) do
        local value = values[field.name]
        local isEmpty = value == nil or value == ''
        if field.required and isEmpty then
            table.insert(errors, field.name .. ' is required')
        else
            merged[field.name] = value
        end
    end

    baseItem:update({ data = merged })

    return #errors == 0, errors
end

--- @param attributes table see BaseItem.fillable for accepted keys
--- @param bindingKey string|nil if given, upserts an item_bindings row
---   pointing that key at the newly created item — the admin-panel
---   equivalent of a plugin calling ItemService.registerRequirements and an
---   operator hand-writing the item_bindings row. Does not check whether
---   any plugin has actually registered bindingKey as required; binding()
---   itself already warns on an unrequired key, that check doesn't need
---   duplicating here.
--- @return number|nil id, string|nil reason
function ItemService.createBaseItem(attributes, bindingKey)
    if not attributes.name or attributes.name == '' then
        return nil, 'Name is required'
    end

    if isTruthyFlag(attributes.is_takeable) then
        local normalized = {}
        for field, value in pairs(attributes) do normalized[field] = value end
        normalized.is_giveable = true
        attributes = normalized
    end

    local ok, result = pcall(function() return BaseItem:create(attributes) end)
    if not ok then
        return nil, 'Name already in use'
    end
    local id = result.id

    if bindingKey then
        upsertBinding(bindingKey, id)
    end

    return id, nil
end

--- @param source number target player to give the item to
--- @param baseItemId number
--- @param amount number
--- @return boolean, string|nil reason
function ItemService.giveToPlayer(source, baseItemId, amount)
    local base = BaseItem:find(baseItemId)
    if not base then
        return false, 'Item not found'
    end
    return ItemService.add(source, base, amount)
end

--- @return table[] every registered action (the `actions` table), for the
---   admin panel's action picker
function ItemService.listAvailableActions()
    return Action:all()
end

--- Whitelist-replaces a base item's `actions` pipeline (the json column
--- EDITABLE_BASE_ITEM_FIELDS/updateBaseItem intentionally excludes, since
--- it's config-shaped rather than admin-panel-shaped for most fields — this
--- is a separate, narrowly-scoped write path just for the admin's Actions
--- editor). Entries referencing an action_id not present in the `actions`
--- table are skipped rather than rejecting the whole write.
--- @param baseItemId number
--- @param actions table[] full replacement array of { action_id, data }
--- @return boolean
function ItemService.setBaseItemActions(baseItemId, actions)
    local valid = {}
    for _, entry in ipairs(actions or {}) do
        local exists = Action:find(entry.action_id)
        if exists then
            table.insert(valid, { action_id = entry.action_id, data = entry.data or {} })
        else
            print('[ItemService] WARNING: setBaseItemActions: skipping unknown action db id ' .. tostring(entry.action_id))
        end
    end
    BaseItem:where('id', baseItemId):update({ actions = valid })
    return true
end

local VALID_FIELD_TYPES = { text = true, number = true, boolean = true, ['select'] = true }

--- @param fields table[]|nil
--- @return boolean ok
--- @return string|nil reason set only when ok is false
local function validateFields(fields)
    if fields == nil then return true, nil end
    local seenNames = {}
    for _, field in ipairs(fields) do
        if not field.name or field.name == '' then
            return false, 'Field name is required'
        end
        if seenNames[field.name] then
            return false, 'Duplicate field name: ' .. field.name
        end
        seenNames[field.name] = true
        if not VALID_FIELD_TYPES[field.type] then
            return false, 'Invalid field type: ' .. tostring(field.type)
        end
    end
    return true, nil
end

--- @return BaseItemCategory[] every category row as model instances (fields decoded via json cast)
function ItemService.listCategories()
    return BaseItemCategory:all()
end

--- @param attributes table { name: string, fields: table[]|nil }
--- @return number|nil id
--- @return string|nil reason set only when id is nil
function ItemService.createCategory(attributes)
    if not attributes.name or attributes.name == '' then
        return nil, 'Name is required'
    end
    local fieldsOk, fieldsReason = validateFields(attributes.fields)
    if not fieldsOk then
        return nil, fieldsReason
    end
    local ok, result = pcall(function() return BaseItemCategory:create(attributes) end)
    if not ok then
        return nil, 'Could not create category'
    end
    return result.id, nil
end

--- @param categoryId number
--- @param attributes table any of: name, fields
--- @return boolean ok
--- @return string|nil reason set only when ok is false
function ItemService.updateCategory(categoryId, attributes)
    local fieldsOk, fieldsReason = validateFields(attributes.fields)
    if not fieldsOk then
        return false, fieldsReason
    end

    local update = {}
    if attributes.name ~= nil then update.name = attributes.name end
    if attributes.fields ~= nil then update.fields = attributes.fields end
    if next(update) == nil then return true end

    local category = BaseItemCategory:find(categoryId)
    if not category then return false, 'Category not found' end
    category:update(update)
    return true
end

--- @param categoryId number
--- @return boolean ok
--- @return string|nil reason set only when ok is false
function ItemService.deleteCategory(categoryId)
    local category = BaseItemCategory:find(categoryId)
    if not category then return true, nil end
    category:load('baseItems')
    if category.baseItems and #category.baseItems > 0 then
        return false, 'Category is still assigned to one or more items'
    end
    category:delete()
    return true, nil
end

local function registerPluginRequirements(context)
    local pluginNames = {}
    for _, name in ipairs(context.plugins or {}) do table.insert(pluginNames, name) end
    table.sort(pluginNames)
    for _, pluginName in ipairs(pluginNames) do
        local path = 'plugins/' .. pluginName .. '/shared/config.lua'
        local content = LoadResourceFile(GetCurrentResourceName(), path)
        if content then
            local chunk = load(content, path, 't', {})
            if chunk then
                local ok, config = pcall(chunk)
                if ok and config and config.Requires and config.Requires.bindings then
                    ItemService.registerRequirements(pluginName, config.Requires.bindings)
                end
            end
        end
    end
end

local function reportUnboundRequirements()
    local unbound = {}
    for _, key in ipairs(ItemService.getRequiredBindingKeys()) do
        if not ItemService.hasBinding(key) then table.insert(unbound, key) end
    end
    if #unbound > 0 then
        print('[Obelisk] ' .. #unbound .. ' item binding(s) unbound, dependent features inactive: ' .. table.concat(unbound, ', '))
    end
end

if type(LifecycleService) == 'table' and type(LifecycleService.register) == 'function' then
    LifecycleService.register('module', 'oblsk_items', {
        register = registerPluginRequirements,
        boot = reportUnboundRequirements,
    })
end

return ItemService
