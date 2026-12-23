-- Arrays in the Lua API: a table each way (doc/sql.md#arrays, doc/lua-api.md#values).
local flatql = require("flatql")

local NULL = flatql.NULL

local function one(db, sql, params)
  local row = db:rows(sql, params)()
  local v = {}
  for i = 1, #getmetatable(row).values do
    v[i] = row[i]
  end
  return v, row
end

describe("arrays in Lua", function()
  it("are tables of their elements, NULLs flatql.NULL", function()
    local db = assert(flatql.open(":memory:"))
    local v, row = one(
      db,
      "SELECT ARRAY[1, NULL, 3], ARRAY['a', NULL], ARRAY[1.50], ARRAY[x'00ff'], ARRAY[1 = 1],"
        .. " ARRAY[ARRAY[1], ARRAY[2, 3]], CAST(ARRAY[] AS int ARRAY), ARRAY[DATE '2024-01-31']"
    )
    assert.same({ 1, NULL, 3 }, v[1])
    assert.same({ "a", NULL }, v[2])
    assert.same({ "1.50" }, v[3])
    assert.same({ "\0\255" }, v[4])
    assert.same({ true }, v[5])
    assert.same({ { 1 }, { 2, 3 } }, v[6])
    assert.same({}, v[7])
    assert.same({ "2024-01-31" }, v[8])
    assert.equal("array", flatql.typeof(row, 1))
    db:close()
  end)

  it("are given as tables in a CAST", function()
    local db = assert(flatql.open(":memory:"))
    local sql = "SELECT CAST(CAST(? AS integer ARRAY) AS text), CAST(? AS text ARRAY)[2]"
    assert.same({ "{1,NULL,3}", "y" }, (one(db, sql, { { 1, NULL, 3 }, { "x", "y" } })))
    local v = one(db, "SELECT ARRAY[1, NULL]")
    assert.same({ "{1,NULL}", NULL }, (one(db, sql, { v[1], v[1] })))
    db:close()
  end)

  it("are stored in an array column, with values JSON has not", function()
    local db = assert(flatql.open(":memory:"))
    assert(
      db:exec("CREATE TABLE t (i int ARRAY, b blob ARRAY, r real ARRAY, d decimal(9, 2) ARRAY)")
    )
    assert(db:exec("INSERT INTO t VALUES (?, ?, ?, ?)", {
      { 1, NULL },
      { flatql.blob("\0\255"), NULL },
      { 1, 2.5, 1 / 0 },
      { flatql.decimal("1.50"), 2 },
    }))
    assert.same(
      { "{1,NULL}", '{"\\\\x00ff",NULL}', "{1.0,2.5,Inf}", "{1.50,2.00}" },
      (one(db, "SELECT CAST(i AS text), CAST(b AS text), CAST(r AS text), CAST(d AS text) FROM t"))
    )
    local ok, e = db:exec("INSERT INTO t (i) VALUES (?)", { { a = 1 } })
    assert.is_nil(ok)
    assert.equal("22018", assert(e).sqlstate)
    db:close()
  end)

  it("take their type from their first value when all are parameters", function()
    local db = assert(flatql.open(":memory:"))
    local v = one(db, "SELECT CAST(ARRAY[?, ?, ?] AS text)", { NULL, 2, "3" })
    assert.equal("{NULL,2,3}", v[1])
    assert.has_error(function()
      one(db, "SELECT ARRAY[?, ?]", { 2, "x" })
    end)
    db:close()
  end)
end)
