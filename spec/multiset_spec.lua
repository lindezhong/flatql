-- Multisets in the Lua API (doc/sql.md#multisets, doc/lua-api.md#values): tables, as arrays are.
-- And in files: JSON arrays of what a column of the elements' type has.
local flatql = require("flatql")
local helpers = require("spec.helpers")

local NULL = flatql.NULL

local function one(db, sql, params)
  local row = db:rows(sql, params)()
  local v = {}
  for i = 1, #getmetatable(row).values do
    v[i] = row[i]
  end
  return v, row
end

describe("multisets in Lua", function()
  it("are tables of their elements in the order they came in, NULLs flatql.NULL", function()
    local db = assert(flatql.open(":memory:"))
    local v, row = one(
      db,
      "SELECT MULTISET[3, NULL, 1, 3], MULTISET[ARRAY[1], ARRAY[2, 3]], MULTISET[x'00ff'],"
        .. " CAST(MULTISET[] AS int MULTISET)"
    )
    assert.same({ 3, NULL, 1, 3 }, v[1])
    assert.same({ { 1 }, { 2, 3 } }, v[2])
    assert.same({ "\0\255" }, v[3])
    assert.same({}, v[4])
    assert.equal("multiset", flatql.typeof(row, 1))
    db:close()
  end)

  it("are given as tables in a CAST, with values JSON has not", function()
    local db = assert(flatql.open(":memory:"))
    local v = one(db, "SELECT MULTISET[2, 1, 2]")
    assert.same(
      { 1, 1, 1 },
      (
        one(
          db,
          "SELECT CAST(? AS int MULTISET) = MULTISET[2, 2, 1], ? MEMBER OF MULTISET['a', 'b'],"
            .. " CAST(? AS blob MULTISET) IS A SET",
          { v[1], "b", { flatql.blob("\0\255"), flatql.blob("a") } }
        )
      )
    )
    db:close()
  end)

  it("are stored from a table in a CAST", function()
    local db = assert(flatql.open(":memory:"))
    assert(db:exec("CREATE TABLE t (m integer MULTISET)"))
    assert(db:exec("INSERT INTO t VALUES (CAST(? AS int MULTISET))", { { 2, NULL, 2 } }))
    assert.same({ { 2, NULL, 2 } }, (one(db, "SELECT m FROM t")))
    db:close()
  end)

  it("refuse a parameter that is none where one is needed", function()
    local db = assert(flatql.open(":memory:"))
    local ok, e = pcall(function()
      return db:rows("SELECT ? IS A SET", { 3 })()
    end)
    assert.is_false(ok)
    assert.equal("IS A SET takes a multiset, not type integer", e.message)
    assert.equal("42804", e.sqlstate)
    db:close()
  end)
end)

local TYPES = "id integer PRIMARY KEY, i integer MULTISET, s varchar(5) MULTISET,"
  .. " d decimal(5, 2) MULTISET, f decfloat MULTISET, r real MULTISET, b blob MULTISET,"
  .. " o boolean MULTISET, t date MULTISET, z timestamp with time zone MULTISET, j json MULTISET,"
  .. " n integer MULTISET ARRAY, a integer ARRAY MULTISET"
local ROW = "INSERT INTO t VALUES (1, MULTISET[3, NULL, 3], MULTISET['b', 'a \"c', ''],"
  .. " MULTISET[1.5, 2], MULTISET['1.50', '1E+30'], MULTISET[1, 2.5e0], MULTISET[x'00ff', x''],"
  .. " MULTISET[TRUE, FALSE, NULL], MULTISET['2024-01-31'], MULTISET['2024-01-31 08:00:00+00'],"
  .. " MULTISET['{\"a\": [1]}', '\"x\"'], ARRAY[MULTISET[1, 1]], MULTISET[ARRAY[2], ARRAY[1, 3]])"
local COLS = { "i", "s", "d", "f", "r", "b", "o", "t", "z", "j", "n", "a" }

local function all(db)
  local list = {}
  for i, c in ipairs(COLS) do
    list[i] = "CAST(" .. c .. " AS text)"
  end
  local out = {}
  for id = 1, 3 do
    out[id] = one(db, "SELECT " .. table.concat(list, ", ") .. " FROM t WHERE id = " .. id)
  end
  return out
end

describe("multiset columns in files", function()
  for _, format in ipairs({ "json", "jsonc", "yaml", "csv" }) do
    it("are the same when read again: " .. format, function()
      local dir = helpers.tmpdir()
      local db = assert(flatql.open(dir))
      assert(db:exec(("CREATE TABLE t (%s) USING %s"):format(TYPES, format)))
      assert(db:exec(ROW))
      assert(db:exec("INSERT INTO t (id, i) VALUES (2, MULTISET[]), (3, NULL)"))
      local before = all(db)
      assert.equal("[3,null,3]", before[1][1])
      assert.equal("[]", before[2][1])
      db:close()
      db = assert(flatql.open(dir))
      assert.same(before, all(db))
      assert.same({ 1 }, (one(db, "SELECT id FROM t WHERE s = MULTISET['', 'a \"c', 'b']")))
      assert.same({ 1 }, (one(db, "SELECT id FROM t WHERE b = MULTISET[x'', x'00ff']")))
      assert(db:exec("UPDATE t SET i = i MULTISET UNION MULTISET[1] WHERE id < 3"))
      local after = all(db)
      assert.equal("[3,null,3,1]", after[1][1])
      db:close()
      db = assert(flatql.open(dir))
      assert.same(after, all(db))
      db:close()
      helpers.rmdir(dir)
    end)
  end

  it("of a file written by hand must fit their type", function()
    local dir = helpers.tmpdir()
    local db = assert(flatql.open(dir))
    assert(db:exec("CREATE TABLE t (id integer, x integer MULTISET)"))
    assert(db:exec("INSERT INTO t VALUES (1, MULTISET[1, 2])"))
    db:close()
    local function put(value)
      local f = assert(io.open(dir .. "/t.json", "wb"))
      f:write('[\n  {"id": 1, "x": [1, 2]},\n  {"id": 2, "x": ' .. value .. "}\n]\n")
      f:close()
      local d = assert(flatql.open(dir))
      local ok, e = d:exec("SELECT * FROM t")
      local checked = ok and one(d, "PRAGMA integrity_check")[1]
      d:close()
      return ok and checked or tostring(e):gsub("^.*/", "")
    end
    assert.equal("ok", put("[3, null, 3]"))
    assert.equal(
      't.json:3:3: column x: JSON value [3, "a"] does not fit its type integer MULTISET (CORRUPT)',
      put('[3, "a"]')
    )
    assert.equal(
      "t.json:3:3: column x: INTEGER value 3 does not fit its type integer MULTISET (CORRUPT)",
      put("3")
    )
    helpers.rmdir(dir)
  end)
end)
