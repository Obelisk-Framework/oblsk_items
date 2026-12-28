--- Respawn inventory cleanup plans guarded, nested writes in one native transaction.
local scriptDir = arg[0]:match('(.*/)') or './'
local root = os.getenv('OBELISK_FRAMEWORK_ROOT') or scriptDir .. '../../..'

dofile(root .. '/tests/support/fivem_stubs.lua')
dofile(root .. '/core/server/ORM/Dialects/Init.lua')
dofile(root .. '/core/server/ORM/Dialects/MySQL.lua')
dofile(root .. '/core/server/ORM/Dialects/Postgres.lua')
dofile(root .. '/core/server/ORM/Database.lua')
dofile(root .. '/core/server/ORM/QueryBuilder.lua')
dofile(root .. '/core/server/ORM/Schema.lua')
dofile(root .. '/core/server/ORM/BaseModel.lua')
dofile(scriptDir .. '../server/models/BaseItem.lua')
dofile(scriptDir .. '../server/models/Item.lua')
dofile(scriptDir .. '../server/services/ItemService.lua')

Database.config.driver = 'mysql'
Database.dialect = Dialects.resolve('mysql')
local playerEvents = {}
Obelisk = {on = function(name, handler) playerEvents[name] = handler end}
SpawnManagerService = {markConnecting = function() end}
SecureEventService = {endSession = function() end}
-- PlayerService is loaded below after its event registry is installed.
local source, characterId = 41, 500
local activeCharacter = characterId
CharacterService = {getActiveCharacterId = function() return activeCharacter end}

-- Load a real PlayerService Player through the same join registration path.
_G.Obelisk = Obelisk
_G.source = source
PlayerService = nil
dofile(root .. '/core/server/Services/PlayerService.lua')
playerEvents.playerJoining()
local player = PlayerService.get(source)

local itemRows, baseRows, queryCount, transactions, transactionReply, retentionColumnExists, afterQuery, immediateIo
local function reset(items, bases, connector)
    itemRows, baseRows, queryCount, transactions = items, bases, 0, {}
    retentionColumnExists = true
    afterQuery = nil
    immediateIo = {}
    activeCharacter = characterId
    Database.connector = connector or 'oblsk_connector'
    transactionReply = {true, 'committed'}
    Database.executeQuery = function(sql)
        immediateIo[#immediateIo + 1] = sql
        error('respawn cleanup attempted immediate database I/O')
    end
    Database.query = function(sql, params)
        queryCount = queryCount + 1
        local rows, ids = {}, {}
        if sql:find('information_schema.COLUMNS', 1, true) then
            return {{count = retentionColumnExists and 1 or 0}}
        elseif sql:find('FROM `items`', 1, true) then
            if params[1] == 'character' then
                for _, row in ipairs(itemRows) do
                    if row.owner_type == 'character' and tonumber(row.owner_id) == tonumber(params[2]) then
                        rows[#rows + 1] = row
                    end
                end
            elseif params[1] == 'item' then
                for index = 2, #params do ids[tonumber(params[index])] = true end
                for _, row in ipairs(itemRows) do
                    if row.owner_type == 'item' and ids[tonumber(row.owner_id)] then rows[#rows + 1] = row end
                end
            end
        elseif sql:find('FROM `base_items`', 1, true) then
            for _, id in ipairs(params) do ids[tonumber(id)] = true end
            for _, row in ipairs(baseRows) do
                if ids[tonumber(row.id)] then rows[#rows + 1] = row end
            end
        else
            error('unexpected query: ' .. tostring(sql))
        end
        table.sort(rows, function(a, b) return a.id < b.id end)
        local copies = {}
        for _, row in ipairs(rows) do
            local copy = {}
            for key, value in pairs(row) do copy[key] = value end
            copies[#copies + 1] = copy
        end
        if afterQuery then
            local hook = afterQuery
            afterQuery = nil
            hook(sql)
        end
        return copies
    end
    exports['oblsk_connector'] = {
        transactionSync = function(_, batch)
            transactions[#transactions + 1] = batch
            return transactionReply[1], transactionReply[2]
        end,
        executeSync = function(_, sql)
            immediateIo[#immediateIo + 1] = sql
            error('respawn cleanup attempted immediate connector I/O')
        end,
    }
end

local function item(id, baseId, ownerType, ownerId)
    return {id = id, base_item_id = baseId, owner_type = ownerType, owner_id = ownerId, amount = 1}
end
local function base(id, container, keep)
    return {id = id, is_container = container and 1 or 0, is_kept_after_respawn = keep and 1 or 0}
end
local function check(value, message) assert(value, message or 'expected true') end
local function eq(actual, expected, message)
    assert(actual == expected, (message or 'values differ') .. ': expected ' .. tostring(expected) .. ', got ' .. tostring(actual))
end

local function writeParams(write)
    return write.values or write.parameters or write.params
end
local function writeId(write)
    local params = writeParams(write)
    return params[#params - 3]
end

do
    reset({
        item(1, 1, 'character', characterId),
        item(2, 2, 'item', 1),
        item(3, 3, 'item', 1),
        item(4, 4, 'item', 3),
        item(5, 5, 'item', 3),
        item(6, 6, 'character', characterId),
        item(7, 5, 'item', 6),
        item(8, 2, 'item', 6),
        item(9, 3, 'item', 6),
        item(10, 2, 'item', 9),
    }, {
        base(1, true, false), base(2, false, true), base(3, true, false),
        base(4, false, true), base(5, false, false), base(6, true, true),
    })

    local ok, reason = ItemService.removeItemsOnRespawn(player)
    check(ok, reason)
    eq(#transactions, 1, 'cleanup should commit one transaction')
    eq(#immediateIo, 0, 'cleanup must stage writes instead of executing immediate I/O')
    local batch, indexes = transactions[1], {}
    local oldOwners = {
        [1] = {'character', characterId, 1}, [2] = {'item', 1, 2}, [3] = {'item', 1, 3},
        [4] = {'item', 3, 4}, [5] = {'item', 3, 5}, [6] = {'character', characterId, 6},
        [7] = {'item', 6, 5}, [9] = {'item', 6, 3}, [10] = {'item', 9, 2},
    }
    for index, write in ipairs(batch) do
        local id, params = writeId(write), writeParams(write)
        indexes[id] = index
        eq(write.expectedAffectedRows, 1, 'each cleanup write must detect stale rows')
        check(write.query:find('`owner_type` = ?', 1, true) and write.query:find('`owner_id` = ?', 1, true),
            'every write must match the row’s original owner')
        check(write.query:find('`base_item_id` = ?', 1, true), 'every write must match the planned base item')
        eq(params[#params - 2], oldOwners[id][1])
        eq(params[#params - 1], oldOwners[id][2])
        eq(params[#params], oldOwners[id][3])
    end
    check(indexes[2] and indexes[4] and indexes[10], 'kept items under deleted parents should be moved')
    check(indexes[5] < indexes[3] and indexes[4] < indexes[3], 'children must be handled before their deleted parent')
    check(indexes[3] < indexes[1] and indexes[2] < indexes[1], 'nested parent must be handled before the root')
    check(indexes[7] and indexes[9], 'unmarked children inside a kept container should be deleted')
    check(not indexes[6] and not indexes[8], 'kept containers and already-accessible kept children should remain')

    local moved = {}
    for _, write in ipairs(batch) do
        if write.query:find('UPDATE `items`', 1, true) then
            local setValues = {}
            local setClause = write.query:match(' SET (.-) WHERE ')
            local valueIndex = 1
            for column in setClause:gmatch('`([^`]+)`%s*=%s*%?') do
                setValues[column] = writeParams(write)[valueIndex]
                valueIndex = valueIndex + 1
            end
            moved[writeId(write)] = {type = setValues.owner_type, id = setValues.owner_id}
        end
    end
    eq(moved[2].type, 'character')
    eq(moved[2].id, characterId)
    eq(moved[4].type, 'character')
    eq(moved[10].type, 'item')
    eq(moved[10].id, 6, 'a kept descendant should move to its nearest kept container')
end

do
    reset({item(1, 99, 'character', characterId)}, {})
    local ok, reason = ItemService.removeItemsOnRespawn(player)
    eq(ok, false)
    check(reason:find('missing base item', 1, true), 'missing catalog records should fail before deleting inventory')
    eq(#transactions, 0)
end

do
    reset({item(1, 5, 'character', characterId)}, {base(5, false, false)})
    retentionColumnExists = false
    local ok, reason = ItemService.removeItemsOnRespawn(player)
    eq(ok, false)
    check(reason:find('retention flag is not installed', 1, true))
    eq(queryCount, 1, 'missing retention schema should fail before reading inventory')
    eq(#transactions, 0)
end

do
    reset({item(1, 5, 'character', characterId)}, {base(5, false, false)})
    CharacterService.getActiveCharacterId = function() return nil end
    local ok, reason = ItemService.removeItemsOnRespawn(player)
    eq(ok, false)
    check(reason:find('active character', 1, true))
    eq(queryCount, 0, 'missing character identity must be rejected before reading inventory')
    CharacterService.getActiveCharacterId = function() return activeCharacter end
end

do
    reset({item(1, 5, 'character', characterId)}, {base(5, false, false)}, 'oxmysql')
    local ok, reason = ItemService.removeItemsOnRespawn(player)
    eq(ok, false)
    check(reason:find('atomic', 1, true), 'unsupported adapters should fail closed')
    eq(#transactions, 0, 'unsupported adapter must not receive cleanup writes')
end

do
    reset({item(1, 5, 'character', characterId)}, {base(5, false, false)})
    local inTransaction = Database.inTransaction
    Database.inTransaction = nil
    local ok = ItemService.removeItemsOnRespawn(player)
    Database.inTransaction = inTransaction
    eq(ok, false, 'older transaction APIs must fail before an immediate write can run')
    eq(#immediateIo, 0)
    eq(#transactions, 0)
end

do
    reset({item(1, 5, 'character', characterId)}, {base(5, false, false)})
    transactionReply = {false, 'rolled_back'}
    local ok, reason = ItemService.removeItemsOnRespawn(player)
    eq(ok, false)
    check(reason:find('rolled back', 1, true), 'a stale row outcome should surface as a cleanup failure')
    eq(#transactions, 1)
    eq(transactions[1][1].expectedAffectedRows, 1)
end

do
    reset({item(1, 5, 'character', characterId)}, {base(5, false, false)})
    local calls = 0
    CharacterService.getActiveCharacterId = function()
        calls = calls + 1
        return calls == 1 and characterId or characterId + 1
    end
    local ok, reason = ItemService.removeItemsOnRespawn(player)
    eq(ok, false)
    check(reason:find('active character changed', 1, true))
    eq(#transactions, 0, 'changed character identity must not queue cleanup')
    CharacterService.getActiveCharacterId = function() return activeCharacter end
end

do
    reset({item(1, 5, 'character', characterId)}, {base(5, false, false)})
    local stalePlayer = player
    _G.source = source
    playerEvents.playerJoining()
    player = PlayerService.get(source)
    check(player ~= stalePlayer, 'a reused source should receive a new Player identity')
    local ok, reason = ItemService.removeItemsOnRespawn(stalePlayer)
    eq(ok, false)
    check(reason:find('no longer active', 1, true))
    eq(queryCount, 0, 'a stale Player must be rejected before inventory reads')
    eq(#transactions, 0)
end

do
    reset({item(1, 5, 'character', characterId)}, {base(5, false, false)})
    local stalePlayer = player
    afterQuery = function(sql)
        if sql:find('FROM `items`', 1, true) then
            _G.source = source
            playerEvents.playerJoining()
            player = PlayerService.get(source)
        end
    end
    local ok, reason = ItemService.removeItemsOnRespawn(stalePlayer)
    eq(ok, false)
    check(reason:find('Player or active character changed', 1, true))
    eq(#transactions, 0, 'a source reused during inventory reads must not commit cleanup')
end

print('ItemService respawn cleanup checks passed')
