-- When routines and triggers were made and altered (the standard's T011: CREATED and
-- LAST_ALTERED of INFORMATION_SCHEMA), recorded in the system tables.
local flatql = require("flatql")
local helpers = require("spec.helpers")

local ROUTINES = "SELECT routine_name, created, last_altered FROM information_schema.routines"
local TRIGGERS = "SELECT trigger_name, created FROM information_schema.triggers"

describe("creation times", function()
  local dir, db, now

  local function open(path)
    return assert(flatql.open(path or dir, {
      clock = function()
        return now
      end,
    }))
  end

  local function all(sql)
    local out = {}
    for row in db:rows(sql) do
      local parts = {}
      for i = 1, #row do
        parts[i] = tostring(row[i])
      end
      out[#out + 1] = table.concat(parts, "|")
    end
    return out
  end

  before_each(function()
    dir, now = helpers.tmpdir(), 1700000000129
    db = open()
    assert(db:exec([[
      CREATE TABLE t (a INTEGER);
      CREATE FUNCTION f (x INTEGER) RETURNS INTEGER RETURN x + 1;
      CREATE FUNCTION g () RETURNS INTEGER RETURN (SELECT max(a) FROM t);
      CREATE TRIGGER r AFTER INSERT ON t BEGIN SELECT 1; END;
    ]]))
    now = now + 3600000
  end)
  after_each(function()
    db:close()
    helpers.rmdir(dir)
  end)

  it("are those of the statements", function()
    assert.same({
      "f|2023-11-14 22:13:20.12+00|2023-11-14 22:13:20.12+00",
      "g|2023-11-14 22:13:20.12+00|2023-11-14 22:13:20.12+00",
    }, all(ROUTINES))
    assert.same({ "r|2023-11-14 22:13:20.12+00" }, all(TRIGGERS))
  end)

  it("keep created when a routine is replaced, or a RENAME rewrites it", function()
    assert(db:exec("CREATE OR REPLACE FUNCTION f (x INTEGER) RETURNS INTEGER RETURN x + 2"))
    now = now + 3600000
    assert(db:exec("ALTER TABLE t RENAME TO tt"))
    local routines = {
      "f|2023-11-14 22:13:20.12+00|2023-11-14 23:13:20.12+00",
      "g|2023-11-14 22:13:20.12+00|2023-11-15 00:13:20.12+00",
    }
    assert.same(routines, all(ROUTINES))
    assert.same({ "r|2023-11-14 22:13:20.12+00" }, all(TRIGGERS))
    db:close()
    db = open()
    assert.same(routines, all(ROUTINES))
    assert.same({ "r|2023-11-14 22:13:20.12+00" }, all(TRIGGERS))
  end)

  it("are copied by VACUUM INTO, and undone by ROLLBACK", function()
    assert(db:exec("BEGIN; DROP TRIGGER r; DROP FUNCTION f; ROLLBACK"))
    local before = all(ROUTINES)
    local copy = helpers.tmpdir()
    assert(db:exec("VACUUM INTO '" .. copy .. "/copy'"))
    db:close()
    db = open(copy .. "/copy")
    assert.same(before, all(ROUTINES))
    assert.same({ "r|2023-11-14 22:13:20.12+00" }, all(TRIGGERS))
    helpers.rmdir(copy)
  end)

  it("are NULL for what was made before", function()
    db:close()
    for _, name in ipairs({ "tables", "routines" }) do
      local path = dir .. "/.flatql/" .. name .. ".json"
      local f = assert(io.open(path, "rb"))
      local text = f:read("*a")
      f:close()
      f = assert(io.open(path, "wb"))
      f:write((text:gsub(', "created": "[^"]*"', ""):gsub(', "altered": "[^"]*"', "")))
      f:close()
    end
    db = open()
    assert.same({ "f|NULL|NULL", "g|NULL|NULL" }, all(ROUTINES))
    assert.same({ "r|NULL" }, all(TRIGGERS))
  end)

  it("cannot be written, nor be what is no time", function()
    local ok, err = db:exec("UPDATE flatql.tables SET created = NULL WHERE name = 'r'")
    assert.is_nil(ok)
    assert.is_truthy(err.message:find("the created of r cannot be changed", 1, true))
    db:close()
    local path = dir .. "/.flatql/tables.json"
    local f = assert(io.open(path, "rb"))
    local text = f:read("*a")
    f:close()
    f = assert(io.open(path, "wb"))
    f:write((text:gsub('"created": "[^"]*"', '"created": "soon"')))
    f:close()
    local opened, e = flatql.open(dir)
    if opened then
      opened, e = opened:exec("SELECT 1 FROM t")
    end
    assert.is_nil(opened)
    assert.is_truthy(tostring(e):find("the created of r is a time, or NULL", 1, true))
    db = open(":memory:")
  end)
end)
