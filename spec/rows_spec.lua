-- Rows (doc/sql.md#rows) where a script does not see them: the three formats' files, Lua's values,
-- SQLSTATEs, the plan of a join, flagging.
local flatql = require("flatql")
local helpers = require("spec.helpers")

local TYPE = [[row(x integer, "Y z" varchar(5), b blob, d date, r row(q decimal(5, 2), w boolean),
  j json, l integer array)]]

local function texts(db, sql)
  local out = {}
  for row in db:rows(sql) do
    local r = {}
    for i = 1, #row do
      r[i] = flatql.typeof(row, i) == "null" and "NULL" or tostring(row[i])
    end
    out[#out + 1] = table.concat(r, " ")
  end
  return out
end

local function sqlstate(db, sql)
  local ok, err = db:exec(sql)
  assert.is_nil(ok)
  return err.sqlstate
end

describe("rows", function()
  local FILES = {
    json = '{"id": 1, "a": {"x": 1, "Y z": "a", "b": "AP8=", "d": "2024-01-31", '
      .. '"r": {"q": 1.50, "w": false}, "j": [1, null], "l": [1, 2]}}',
    yaml = '  a:\n    x: 1\n    Y z: a\n    b: AP8=\n    d: "2024-01-31"\n    r:\n      q: 1.50\n',
    csv = '1,"{""x"":1,""Y z"":""a"",""b"":""AP8="",""d"":""2024-01-31"",'
      .. '""r"":{""q"":1.50,""w"":false},""j"":[1,null],""l"":[1,2]}"',
  }
  for format, want in pairs(FILES) do
    it("are the same when read again: " .. format, function()
      local dir = helpers.tmpdir()
      local db = assert(flatql.open(dir))
      assert(
        db:exec(("CREATE TABLE t (id integer PRIMARY KEY, a %s) USING %s"):format(TYPE, format))
      )
      assert(
        db:exec([[INSERT INTO t VALUES (2, NULL), (3, (NULL, NULL, NULL, NULL, NULL, NULL, NULL)),
        (1, (1, 'a', x'00ff', DATE '2024-01-31', (1.5, FALSE), '[1,null]', ARRAY[1, 2]))]])
      )
      local sql = "SELECT id, CAST(a AS text), t.a.r.q, (a).r.w, (a).b IS NULL FROM t ORDER BY id"
      local before = texts(db, sql)
      db:close()
      local f = assert(io.open(dir .. "/t." .. format))
      local text = f:read("*a"):gsub("^.*\nrows:\n(.*)$", function(records)
        return (("\n" .. records):gsub("\n  ", "\n"))
      end)
      assert.is_truthy(text:find(want, 1, true))
      f:close()
      db = assert(flatql.open(dir))
      assert.same(before, texts(db, sql))
      assert(db:exec("UPDATE t SET a.r.w = TRUE, a.x = 7 WHERE id < 3"))
      local after = texts(db, sql)
      assert.is_not.same(before, after)
      db:close()
      db = assert(flatql.open(dir))
      assert.same(after, texts(db, sql))
      db:close()
      helpers.rmdir(dir)
    end)
  end

  it("are tables by field name in Lua", function()
    local db = assert(flatql.open(":memory:"))
    assert(db:exec("CREATE TABLE t (id integer, a row(x integer, y json, r row(b boolean)))"))
    assert(db:exec("INSERT INTO t VALUES (1, ?)", { { x = 1, y = { 1, 2 }, r = { b = false } } }))
    assert(db:exec("INSERT INTO t VALUES (2, ?)", { '{"x":2}' }))
    local ok = db:exec("INSERT INTO t VALUES (3, ?)", { { x = 1, q = 2 } })
    assert.is_nil(ok)
    local got = {}
    for row in db:rows("SELECT a FROM t ORDER BY id") do
      assert.equal("row", flatql.typeof(row, "a"))
      got[#got + 1] = row.a
    end
    assert.same({ x = 1, y = "[1, 2]", r = { b = false } }, got[1])
    assert.same({ x = 2, y = flatql.NULL, r = flatql.NULL }, got[2])
    for row in db:rows("SELECT CAST(? AS row(x integer, y text)) AS v, (1, 2) AS w", { { x = 5 } }) do
      assert.same({ x = 5, y = flatql.NULL }, row.v)
      assert.same({ f1 = 1, f2 = 2 }, row.w)
    end
    db:close()
  end)

  it("have PostgreSQL's SQLSTATEs", function()
    local db = assert(flatql.open(":memory:"))
    assert(db:exec("CREATE TABLE t (id integer, a row(x integer, y varchar(2)))"))
    assert.equal("42703", sqlstate(db, "SELECT t.a.z FROM t"))
    assert.equal("42809", sqlstate(db, "SELECT (id).x FROM t"))
    assert.equal("42703", sqlstate(db, "UPDATE t SET a.z = 1"))
    assert.equal("42804", sqlstate(db, "UPDATE t SET id.x = 1"))
    assert.equal("42701", sqlstate(db, "CREATE TABLE u (a row(x integer, X integer))"))
    assert.equal("42846", sqlstate(db, "SELECT CAST(5 AS row(x integer))"))
    assert.equal("22P02", sqlstate(db, "SELECT CAST('[1]' AS row(x integer))"))
    assert.equal("22001", sqlstate(db, "INSERT INTO t VALUES (1, (1, 'abc'))"))
    db:close()
  end)

  it("are no standard SQL in SET column.field", function()
    local said = {}
    local db = assert(flatql.open(":memory:", {
      flagging = true,
      on_event = function(e)
        said[#said + 1] = e.message
      end,
    }))
    assert(db:exec("CREATE TABLE t (id integer, a row(x integer))"))
    assert(db:exec("INSERT INTO t VALUES (1, ROW(1))"))
    assert(db:exec("SELECT t.a.x FROM t"))
    assert.same({}, said)
    assert(db:exec("UPDATE t SET a.x = 1"))
    assert.same({ "non-standard SQL: SET column.field" }, said)
    db:close()
  end)
end)
