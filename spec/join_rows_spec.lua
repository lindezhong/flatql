-- A join gives its rows one at a time (join.lua): what stops it, what it keeps, and their order.
local flatql = require("flatql")
local helpers = require("spec.helpers")

describe("the rows of a join", function()
  local db, dir, calls, most
  before_each(function()
    calls, most = 0, 0
    -- seen(v): v (an extension's function, which calls what is below).
    dir = helpers.tmpdir()
    helpers.mkdir(dir .. "/seen/lua/flatql/functions")
    local function put(path, text)
      local f = assert(io.open(dir .. "/seen/" .. path, "wb"))
      f:write(text)
      f:close()
    end
    put("seen.control", "version = '1'\nflatql_api = 1\nprovides = 'functions/seen'\n")
    put(
      "lua/flatql/functions/seen.lua",
      'return { nargs = 1, fn = function(_, v) require("flatql").on_seen() return v end }'
    )
    rawset(flatql, "on_seen", function()
      calls = calls + 1
      if calls % 10000 == 0 then
        collectgarbage()
        most = math.max(most, collectgarbage("count"))
      end
    end)
    db = assert(flatql.open(":memory:", { extension_path = { dir } }))
    assert(db:exec("CREATE EXTENSION seen"))
    assert(db:exec([[CREATE TABLE a (id INTEGER, k INTEGER); CREATE TABLE b (id INTEGER, k INTEGER);
      INSERT INTO a SELECT value, value % 10 FROM generate_series(1, 200);
      INSERT INTO b SELECT value, value % 10 FROM generate_series(1, 200)]]))
  end)

  after_each(function()
    rawset(flatql, "on_seen", nil)
    helpers.rmdir(dir)
  end)

  local function all(sql)
    local out = {}
    for row in db:rows(sql) do
      local vals = {}
      for i = 1, 6 do
        vals[i] = row[i] ~= nil and tostring(row[i]) or nil
      end
      out[#out + 1] = table.concat(vals, ",")
    end
    return out
  end

  it("are no more than a LIMIT takes", function()
    assert.are.equal(
      3,
      #all("SELECT a.id FROM a JOIN b ON a.k = b.k WHERE seen(a.id + b.id) > 0 LIMIT 3")
    )
    assert.are.equal(3, calls)
    calls = 0
    all("SELECT EXISTS (SELECT 1 FROM a JOIN b ON a.k = b.k AND seen(a.id + b.id) > 0)")
    assert.are.equal(1, calls)
  end)

  it("are joined once for several grouping sets", function()
    local sql = "SELECT a.k, b.k, count(*) FROM a JOIN b ON a.k = b.k AND seen(a.id + b.id) > 0"
    assert.are.equal(21, #all(sql .. " GROUP BY GROUPING SETS (a.k, b.k, ())"))
    assert.are.equal(4000, calls)
  end)

  it("are not kept for the next table's join", function()
    -- 200 x 200 x 5 rows: over 10 MB as tables.
    assert(db:exec("CREATE TABLE c (id INTEGER); INSERT INTO c VALUES (1), (2), (3), (4), (5)"))
    collectgarbage()
    local before = collectgarbage("count")
    local sql = "SELECT count(seen(a.id)) FROM c, a, b WHERE a.id + b.id > c.id - 9"
    assert.are.same({ "200000" }, all(sql))
    assert.are.equal(200000, calls)
    assert.is_true(most - before < 1000)
  end)

  it("come in the order of the tables, those without a match last", function()
    assert(db:exec([[CREATE TABLE x (i); CREATE TABLE y (i); CREATE TABLE z (i);
      INSERT INTO x VALUES (1), (2), (3); INSERT INTO y VALUES (4), (2), (1), (2), (5);
      INSERT INTO z VALUES (5), (1), (6), (2)]]))
    assert.are.same(
      { "1,1", "2,2", "2,2", "NULL,4", "NULL,5" },
      all("SELECT x.i, y.i FROM x RIGHT JOIN y ON x.i = y.i")
    )
    -- (y's are joined to z, then z's own come)
    assert.are.same(
      { "1,1,1", "2,2,2", "2,2,2", "3,NULL,NULL", "NULL,4,NULL", "NULL,5,5", "NULL,NULL,6" },
      all("SELECT x.i, y.i, z.i FROM x FULL JOIN y ON x.i = y.i FULL JOIN z ON z.i = y.i")
    )
    assert.are.same(
      { "1,1", "2,2" },
      all("SELECT x.i, y.i FROM x FULL JOIN y ON x.i = y.i LIMIT 2")
    )
    assert.are.same(
      { "2,2", "NULL,4", "NULL,5" },
      all("SELECT x.i, y.i FROM x FULL JOIN y ON x.i = y.i WHERE y.i > 1 LIMIT 4 OFFSET 1")
    )
  end)
end)
