local scriptDir = arg[0]:match('(.*/)') or './'
local ROOT = scriptDir .. '../../..'
dofile(ROOT .. '/tests/support/fivem_stubs.lua')
dofile(ROOT .. '/core/server/ORM/Dialects/Init.lua')
dofile(ROOT .. '/core/server/ORM/Dialects/MySQL.lua')
dofile(ROOT .. '/core/server/ORM/Dialects/Postgres.lua')
dofile(ROOT .. '/core/server/ORM/Database.lua')
dofile(ROOT .. '/core/server/Services/UUID.lua')
local generatedItemId = '019535d6-8c00-7abc-8def-0123456789ab'
exports.core = { generateUuidV7 = function() return generatedItemId end }
dofile(scriptDir .. '../server/services/ItemService.lua')

CharacterService = { getActiveCharacterId = function(source) return source == 999 and generatedItemId or nil end }

local transaction = { queries = {} }
function transaction:add(query, params, options)
    self.queries[#self.queries + 1] = { query = query, params = params, expectedAffectedRows = options and options.expectedAffectedRows }
    return self
end

assert(ItemService.queueAdd(transaction, 999, { id = '019535d6-8c00-7abc-8def-0123456789ac' },
    1, { variant = 3 }, true) == true)
assert(#transaction.queries == 1, 'one inventory credit is queued')
local insert = transaction.queries[1]
assert(insert.query:find('(id, base_item_id, owner_type, owner_id, amount, data, created_at, updated_at)', 1, true),
    'transaction insert writes the UUID primary key')
assert(insert.params[1] == generatedItemId, 'transaction insert binds a generated UUID first')
assert(insert.params[2] == '019535d6-8c00-7abc-8def-0123456789ac', 'base item UUID follows the new row UUID')
assert(insert.expectedAffectedRows == 1, 'transaction insert preserves the single-row expectation')

print('ItemService UUID transaction insert: passed')
