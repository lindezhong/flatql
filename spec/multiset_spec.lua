-- Multisets in the Lua API (doc/sql.md#multisets, doc/lua-api.md#values): tables, as arrays are.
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
