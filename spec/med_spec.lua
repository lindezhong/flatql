-- SQL/MED's wrappers, servers and user mappings (med.lua) beyond spec/sql/foreign.test:
-- their notices and warnings, their rows kept in .flatql/ and read again, and wrapper
-- modules (the kind fdw) an extension provides.
local flatql = require("flatql")
local helpers = require("spec.helpers")

local EXT = "spec/fixtures/extensions"

local function messages(db)
  local out = {}
  for i, ev in ipairs(db:events()) do
    out[i] = ev.kind .. ": " .. ev.message
  end
  return out
end

local function read(path)
  local f = assert(io.open(path, "rb"))
  local s = f:read("*a")
  f:close()
  return s
end

local function fails(db, sql)
  local ok, err = db:exec(sql)
  assert(not ok, "no error: " .. sql)
  ---@cast err flatql.Error
  return err.message
end

local function all(db, sql)
  local out = {}
  for row in db:rows(sql) do
    local cells = {}
    for i = 1, #row do
      cells[i] = tostring(row[i])
    end
    out[#out + 1] = table.concat(cells, "|")
  end
  return out
end

describe("SQL/MED", function()
  local dir
  before_each(function()
    dir = helpers.tmpdir()
  end)
  after_each(function()
    helpers.rmdir(dir)
  end)

  local function open()
    return assert(flatql.open(dir, { extension_path = { EXT } }))
  end

  it("gives PostgreSQL's notices and warnings", function()
    local db = open()
    assert(db:exec([[
      CREATE FOREIGN DATA WRAPPER w;
      CREATE SERVER s FOREIGN DATA WRAPPER w;
      CREATE SERVER IF NOT EXISTS s FOREIGN DATA WRAPPER w;
      CREATE USER MAPPING FOR PUBLIC SERVER s;
      CREATE USER MAPPING IF NOT EXISTS FOR PUBLIC SERVER s;
      DROP USER MAPPING IF EXISTS FOR USER SERVER s;
      DROP USER MAPPING IF EXISTS FOR USER SERVER nosuch;
      DROP SERVER IF EXISTS nosuch;
      ALTER FOREIGN DATA WRAPPER w VALIDATOR flatql_fdw_validator;
      ALTER FOREIGN DATA WRAPPER w NO VALIDATOR;
      ALTER FOREIGN DATA WRAPPER w NO HANDLER;
      DROP FOREIGN DATA WRAPPER IF EXISTS nosuch;
    ]]))
    assert.are.same({
      'notice: server "s" already exists, skipping',
      'notice: user mapping for "public" already exists for server "s", skipping',
      'notice: user mapping for "current_user" does not exist for server "s", skipping',
      'notice: server "nosuch" does not exist, skipping',
      'notice: server "nosuch" does not exist, skipping',
      "warning: changing the foreign-data wrapper validator can cause the options for "
        .. "dependent objects to become invalid",
      "warning: changing the foreign-data wrapper handler can change behavior of existing "
        .. "foreign tables",
      'notice: foreign-data wrapper "nosuch" does not exist, skipping',
    }, messages(db))
    assert(db:exec("CREATE SERVER t FOREIGN DATA WRAPPER w; DROP FOREIGN DATA WRAPPER w CASCADE"))
    assert.are.same({ "notice: drop cascades to 3 other objects" }, messages(db))
    assert(db:exec([[
      CREATE FOREIGN DATA WRAPPER w;
      CREATE SERVER s FOREIGN DATA WRAPPER w;
      DROP FOREIGN DATA WRAPPER w CASCADE;
    ]]))
    assert.are.same({ "notice: drop cascades to server s" }, messages(db))
    db:close()
  end)

  it("keeps them in .flatql/, in order, read again when opened", function()
    local db = open()
    assert(db:exec([[
      CREATE FOREIGN DATA WRAPPER flatql_fdw VALIDATOR flatql_fdw_validator;
      CREATE SERVER other FOREIGN DATA WRAPPER flatql_fdw OPTIONS (updatable 'no', path 'b');
      CREATE USER MAPPING FOR PUBLIC SERVER other;
    ]]))
    db:close()
    assert.are.equal(
      "[\n"
        .. '  {"srvname": "other", "srvfdw": "flatql_fdw", "srvtype": null, "srvversion": null, '
        .. '"srvoptions": "{\\"updatable\\": \\"no\\", \\"path\\": \\"b\\"}"}\n]\n',
      read(dir .. "/.flatql/foreign_servers.json")
    )
    db = open()
    assert.are.same(
      { 'other|flatql_fdw|{"updatable": "no", "path": "b"}' },
      all(db, "SELECT srvname, srvfdw, srvoptions FROM flatql.foreign_servers")
    )
    assert.are.equal(
      'invalid option "pth"; perhaps you meant the option "path"',
      fails(db, "ALTER SERVER other OPTIONS (ADD pth 'y')")
    )
    assert(db:exec("DROP SERVER other CASCADE; DROP FOREIGN DATA WRAPPER flatql_fdw"))
    db:close()
  end)

  it("checks hand-edited rows when the database is opened", function()
    local db = open()
    assert(db:exec("CREATE FOREIGN DATA WRAPPER w; CREATE SERVER s FOREIGN DATA WRAPPER w"))
    db:close()
    local function corrupt(file, text)
      local f = assert(io.open(dir .. "/.flatql/" .. file, "wb"))
      f:write(text)
      f:close()
      local d, err = flatql.open(dir)
      assert(not d, "opened")
      ---@cast err flatql.Error
      assert.are.equal("CORRUPT", err.code)
      return err.message
    end
    assert.are.equal(
      "the user of a user mapping is public or current_user",
      corrupt("user_mappings.json", '[{"umuser": "bob", "srvname": "s"}]')
    )
    assert.are.equal(
      "a user mapping needs a server foreign_servers.json records",
      corrupt("user_mappings.json", '[{"umuser": "public", "srvname": "t"}]')
    )
    assert.are.equal(
      "the options of a user mapping are not a JSON object of strings",
      corrupt("user_mappings.json", '[{"umuser": "public", "srvname": "s", "umoptions": "[1]"}]')
    )
    assert.are.equal(
      "server s needs a wrapper foreign_data_wrappers.json records",
      corrupt("foreign_data_wrappers.json", "[]")
    )
  end)

  it("refuses them in a readonly database", function()
    local db = open()
    db:close()
    db = assert(flatql.open(dir, { readonly = true }))
    assert.are.equal(
      "attempt to write a readonly database",
      fails(db, "CREATE FOREIGN DATA WRAPPER w")
    )
    db:close()
  end)

  it("takes an extension's wrapper modules", function()
    local db = open()
    assert.are.equal(
      "function kv_validator() does not exist",
      fails(db, "CREATE FOREIGN DATA WRAPPER kv VALIDATOR kv_validator")
    )
    assert(db:exec([[
      CREATE EXTENSION fdwkit;
      CREATE FOREIGN DATA WRAPPER kv VALIDATOR kv_validator;
      CREATE SERVER s FOREIGN DATA WRAPPER kv OPTIONS (dir 'x');
    ]]))
    assert.are.equal(
      'invalid option "dirs"; perhaps you meant the option "dir"',
      fails(db, "CREATE SERVER t FOREIGN DATA WRAPPER kv OPTIONS (dirs 'x')")
    )
    assert.are.equal(
      'invalid option "a"; there are no valid options in this context',
      fails(db, "CREATE USER MAPPING FOR PUBLIC SERVER s OPTIONS (a 'b')")
    )
    assert.are.equal(
      "extension fdwkit: fdw broken has neither scan (a handler) nor validate (a validator)",
      fails(db, "CREATE FOREIGN DATA WRAPPER b VALIDATOR broken")
    )
    db:close()
  end)
end)
