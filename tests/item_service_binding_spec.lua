-- tests/item_service_binding_spec.lua
-- Run from the repository root: lua5.4 tests/item_service_binding_spec.lua
-- CORE_ROOT is the path to the core repository root. oblsk_items lives at
-- <core-root>/modules/oblsk_items/, so this file is three levels below the
-- core root: tests/ -> oblsk_items -> modules -> core-root.
local scriptDir = arg[0]:match('(.*/)') or './'
local CORE_ROOT = scriptDir .. '../../..'

dofile(CORE_ROOT .. '/tests/support/fivem_stubs.lua')
dofile(CORE_ROOT .. '/core/server/ORM/Dialects/Init.lua')
dofile(CORE_ROOT .. '/core/server/ORM/Dialects/MySQL.lua')
dofile(CORE_ROOT .. '/core/server/ORM/Dialects/Postgres.lua')
dofile(CORE_ROOT .. '/core/server/ORM/Database.lua')
dofile(CORE_ROOT .. '/core/server/ORM/QueryBuilder.lua')
dofile(CORE_ROOT .. '/core/server/ORM/BaseModel.lua')

local makeFakeQueryBuilderModule = dofile(CORE_ROOT .. '/tests/support/fake_query_builder.lua')

dofile(scriptDir .. '../server/models/BaseItem.lua')
dofile(scriptDir .. '../server/models/ItemBinding.lua')
local originalLifecycleService = LifecycleService
local lifecycleHooks
LifecycleService = {register = function(kind, name, hooks)
    assert(kind == 'module')
    assert(name == 'oblsk_items')
    lifecycleHooks = hooks
end}
dofile(scriptDir .. '../server/services/ItemService.lua')
LifecycleService = originalLifecycleService

local tests, failures, passed = {}, {}, 0
local function test(name, fn) tests[#tests + 1] = { name = name, fn = fn } end
local function eq(actual, expected, msg)
    if actual ~= expected then
        error((msg or 'assertion failed') .. '\n  expected: ' .. tostring(expected) .. '\n  actual:   ' .. tostring(actual), 2)
    end
end
local function truthy(v, msg) if not v then error(msg or 'expected truthy', 2) end end

--- Fresh fake-DB tables + a fresh ItemService binding cache per test, so
--- tests don't leak state through ItemService's module-level `resolved` cache.
---
--- NOTE on fake_query_builder's real shape (differs from a first-draft guess):
--- `makeFakeQueryBuilderModule(tables)` takes the seed tables as its argument
--- and mutates that same table in place (see tests/support/fake_query_builder.lua's
--- docstring: "tableName -> array of row tables (shared, mutated in place across
--- calls)"). It does NOT return a wrapper object with a `.tables` field or a
--- `.new` field distinct from itself — the return value IS the fake QueryBuilder
--- module (has `.new(tableName)` directly on it). So we keep our own `tables`
--- reference and mutate that between assertions, and assign the returned module
--- itself to `QueryBuilder.new`.
local function withFreshState(fn)
    local tables = {
        base_items = {},
        item_bindings = {},
    }
    local FakeQueryBuilderModule = makeFakeQueryBuilderModule(tables)
    QueryBuilder.new = FakeQueryBuilderModule.new
    ItemService.resetBindingCacheForTests()
    fn(tables)
end

test('unbound key with no requirer resolves to nil and warns, never errors', function()
    withFreshState(function()
        local ok, result = pcall(ItemService.binding, 'currency.cash')
        eq(ok, true, 'binding() must not throw')
        eq(result, nil)
    end)
end)

test('key required but not assigned resolves to nil', function()
    withFreshState(function(tables)
        ItemService.registerRequirements('banking', { ['currency.cash'] = { live = false, description = 'deposits' } })
        eq(ItemService.binding('currency.cash'), nil)
        eq(ItemService.hasBinding('currency.cash'), false)
    end)
end)

test('assigned key resolves to the base item row', function()
    withFreshState(function(tables)
        tables.base_items[1] = { id = 1, name = 'cash' }
        tables.item_bindings[1] = { id = 1, key = 'currency.cash', base_item_id = 1 }
        ItemService.registerRequirements('banking', { ['currency.cash'] = { live = false } })

        local base = ItemService.binding('currency.cash')
        eq(base ~= nil, true)
        eq(base.id, 1)
        eq(ItemService.hasBinding('currency.cash'), true)
    end)
end)

test('assignment pointing at a deleted item resolves to nil, not an error', function()
    withFreshState(function(tables)
        tables.item_bindings[1] = { id = 1, key = 'currency.cash', base_item_id = 999 }
        ItemService.registerRequirements('banking', { ['currency.cash'] = { live = false } })

        eq(ItemService.binding('currency.cash'), nil)
    end)
end)

test('resolved lookups are cached — second call does not re-query', function()
    withFreshState(function(tables)
        tables.base_items[1] = { id = 1, name = 'cash' }
        tables.item_bindings[1] = { id = 1, key = 'currency.cash', base_item_id = 1 }
        ItemService.registerRequirements('banking', { ['currency.cash'] = { live = false } })

        ItemService.binding('currency.cash')
        tables.item_bindings = {}  -- if this were re-queried, the second call would now see nothing
        local base = ItemService.binding('currency.cash')
        eq(base.id, 1, 'expected the cached row, not a fresh (now-empty) query')
    end)
end)

test('live merges as logical AND across multiple requirers', function()
    withFreshState(function(tables)
        ItemService.registerRequirements('banking', { ['currency.cash'] = { live = false, description = 'deposits' } })
        ItemService.registerRequirements('shops', { ['currency.cash'] = { live = true, description = 'payments' } })
        eq(ItemService.bindingIsLive('currency.cash'), false, 'one false requirer must make the merged flag false')
    end)
end)

test('getRequiredBindingKeys returns all registered keys', function()
    withFreshState(function(tables)
        ItemService.registerRequirements('banking', { ['currency.cash'] = { live = true }, ['currency.crypto'] = { live = true } })
        ItemService.registerRequirements('shops', { ['currency.gold'] = { live = true } })

        local keys = ItemService.getRequiredBindingKeys()
        eq(#keys, 3, 'should have exactly 3 keys')

        -- Collect returned keys into a set for order-independent comparison
        local keySet = {}
        for _, key in ipairs(keys) do
            keySet[key] = true
        end

        eq(keySet['currency.cash'], true, 'should include currency.cash')
        eq(keySet['currency.crypto'], true, 'should include currency.crypto')
        eq(keySet['currency.gold'], true, 'should include currency.gold')
    end)
end)

test('getRequiredBindingKeys returns empty table when no keys registered', function()
    withFreshState(function(tables)
        local keys = ItemService.getRequiredBindingKeys()
        eq(#keys, 0, 'should return empty table when nothing registered')
    end)
end)

test('lifecycle registers plugin requirements before boot resolves binding rows', function()
    withFreshState(function()
        local originalLoad, originalPrint, originalWhere = LoadResourceFile, print, ItemBinding.where
        local queries, messages = 0, {}
        local config = 'return { Requires = { bindings = { ["currency.cash"] = { live = false } } } }'
        LoadResourceFile = function(_, path)
            if path == 'plugins/banking/shared/config.lua' then return config end
        end
        print = function(message) messages[#messages + 1] = tostring(message) end
        ItemBinding.where = function()
            return {first = function() queries = queries + 1; return nil end}
        end

        eq(type(lifecycleHooks.register), 'function')
        eq(type(lifecycleHooks.boot), 'function')
        lifecycleHooks.register({plugins = {'banking', 'plugin_without_config'}})
        eq(queries, 0, 'register phase must only collect plugin definitions')
        eq(ItemService.getRequiredBindingKeys()[1], 'currency.cash')
        lifecycleHooks.boot()
        eq(queries, 1, 'boot phase resolves the DB binding after migrations')
        truthy(table.concat(messages, '\n'):find('currency.cash', 1, true),
            'boot phase should report an unbound required key')

        LoadResourceFile, print, ItemBinding.where = originalLoad, originalPrint, originalWhere
    end)
end)

--------------------------------------------------------------------------------
-- listBindings / setBinding / clearBinding
--------------------------------------------------------------------------------

test('listBindings: returns every item_bindings row, joined with the bound item name', function()
    withFreshState(function(tables)
        tables.base_items[1] = { id = 1, name = 'cash' }
        tables.item_bindings[1] = { id = 1, key = 'currency.cash', base_item_id = 1 }
        local rows = ItemService.listBindings()
        eq(#rows, 1)
        eq(rows[1].key, 'currency.cash')
        eq(rows[1].base_item_id, 1)
        eq(rows[1].base_item_name, 'cash')
    end)
end)

test('listBindings: tolerates a binding pointing at a missing item (nil name, no error)', function()
    withFreshState(function(tables)
        tables.item_bindings[1] = { id = 1, key = 'currency.cash', base_item_id = 999 }
        local ok, rows = pcall(ItemService.listBindings)
        eq(ok, true)
        eq(#rows, 1)
        eq(rows[1].base_item_name, nil)
    end)
end)

test('setBinding: inserts a new item_bindings row when the key has none yet', function()
    withFreshState(function(tables)
        tables.base_items[1] = { id = 1, name = 'cash' }
        local ok = ItemService.setBinding('currency.cash', 1)
        truthy(ok)
        eq(#tables.item_bindings, 1)
        eq(tables.item_bindings[1].key, 'currency.cash')
        eq(tables.item_bindings[1].base_item_id, 1)
    end)
end)

test('setBinding: rebinds an existing key to a different item and invalidates the resolve cache', function()
    withFreshState(function(tables)
        tables.base_items[1] = { id = 1, name = 'old cash' }
        tables.base_items[2] = { id = 2, name = 'new cash' }
        tables.item_bindings[1] = { id = 1, key = 'currency.cash', base_item_id = 1 }
        ItemService.registerRequirements('banking', { ['currency.cash'] = { live = true } })

        eq(ItemService.binding('currency.cash').id, 1, 'resolve cache is warm before the rebind')

        local ok = ItemService.setBinding('currency.cash', 2)
        truthy(ok)
        eq(#tables.item_bindings, 1, 'must update the existing row, not insert a second one')
        eq(tables.item_bindings[1].base_item_id, 2)
        eq(ItemService.binding('currency.cash').id, 2, 'binding() must re-resolve to the new item')
    end)
end)

test('clearBinding: deletes the item_bindings row for that key', function()
    withFreshState(function(tables)
        tables.base_items[1] = { id = 1, name = 'cash' }
        tables.item_bindings[1] = { id = 1, key = 'currency.cash', base_item_id = 1 }
        ItemService.registerRequirements('banking', { ['currency.cash'] = { live = true } })
        ItemService.binding('currency.cash')

        local ok = ItemService.clearBinding('currency.cash')
        truthy(ok)
        eq(#tables.item_bindings, 0)
        eq(ItemService.binding('currency.cash'), nil, 'binding() must re-resolve (now unbound) after clearBinding')
    end)
end)

test('clearBinding: a key with no binding is a harmless no-op', function()
    withFreshState(function(tables)
        local ok = ItemService.clearBinding('currency.cash')
        truthy(ok)
        eq(#tables.item_bindings, 0)
    end)
end)

for _, t in ipairs(tests) do
    local ok, err = pcall(t.fn)
    if ok then
        passed = passed + 1
        print('  PASS  ' .. t.name)
    else
        table.insert(failures, { name = t.name, err = err })
        print('  FAIL  ' .. t.name .. '\n        ' .. tostring(err))
    end
end

print(('\n%d passed, %d failed'):format(passed, #failures))
os.exit(#failures > 0 and 1 or 0)
