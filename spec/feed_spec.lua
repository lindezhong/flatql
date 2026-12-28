-- The rows of a SELECT are passed on one at a time (planner.lua feed, chain): what only passes
-- them on (a subquery in FROM, a view, the list of an IN, ORDER BY with a LIMIT) keeps none, and a
-- LIMIT stops what makes them.
local flatql = require("flatql")
local helpers = require("spec.helpers")

describe("rows passed on", function()
  local db, dir, calls, most

  before_each(function()
    calls, most = 0, 0
    -- seen(v): v, by an extension's function that counts its calls and notes the memory in use.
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
      if calls % 19000 == 0 then
        collectgarbage()
        collectgarbage()
        most = math.max(most, collectgarbage("count"))
      end
    end)
    db = assert(flatql.open(":memory:", { extension_path = { dir } }))
    assert(db:exec([[CREATE EXTENSION seen; CREATE TABLE t (id INTEGER, k INTEGER);
      INSERT INTO t SELECT value, value % 7 FROM generate_series(1, 20000)]]))
  end)

  after_each(function()
    rawset(flatql, "on_seen", nil)
    helpers.rmdir(dir)
  end)

  local function all(sql)
    local out = {}
    for row in db:rows(sql) do
      out[#out + 1] = tostring(row[1])
    end
    return table.concat(out, " ")
  end

  for _, c in ipairs({
    { "a subquery", "SELECT count(*) FROM (SELECT seen(id) AS i, k FROM t)", "20000" },
    {
      "subqueries",
      "SELECT sum(i) FROM (SELECT i FROM (SELECT seen(id) AS i FROM t))",
      "200010000",
    },
    { "a view", "SELECT count(*) FROM w", "20000" },
    { "a CTE", "WITH c AS (SELECT seen(id) AS i, k FROM t) SELECT count(*) FROM c", "20000" },
    {
      "UNION ALL",
      "SELECT count(*) FROM (SELECT seen(id) FROM t UNION ALL SELECT id FROM t)",
      "40000",
    },
    {
      "ORDER BY and LIMIT",
      "SELECT seen(id) FROM t ORDER BY k, id DESC LIMIT 3",
      "19999 19992 19985",
    },
    { "a table function", "SELECT sum(seen(value)) FROM generate_series(1, 20000)", "200010000" },
  }) do
    it("are not kept by " .. c[1], function()
      assert(db:exec("CREATE VIEW w AS SELECT seen(id) AS i, k FROM t"))
      collectgarbage()
      collectgarbage()
      local before = collectgarbage("count")
      assert.are.equal(c[3], all(c[2]))
      assert.are.equal(20000, calls)
      assert.is_true(most > 0)
      -- (20,000 rows as tables take 2 MB)
      assert.is_true(most - before < 900)
    end)
  end

  it("are made until a LIMIT has enough", function()
    local function made(sql, rows, n)
      calls = 0
      assert.are.equal(rows, all(sql))
      assert.are.equal(n, calls, sql)
    end
    made("SELECT i FROM (SELECT seen(id) AS i FROM t) LIMIT 2 OFFSET 1", "2 3", 3)
    made("SELECT DISTINCT seen(k) FROM t LIMIT 3", "1 2 3", 3)
    made("SELECT DISTINCT k FROM (SELECT seen(k) AS k FROM t) LIMIT 7", "1 2 3 4 5 6 0", 7)
    made("SELECT seen(id) FROM t UNION ALL SELECT id FROM t LIMIT 2", "1 2", 20000)
    made("SELECT * FROM (SELECT seen(id) FROM t UNION ALL SELECT 1) LIMIT 2", "1 2", 2)
    made("SELECT EXISTS (SELECT 1 FROM (SELECT seen(id) FROM t))", "1", 1)
    -- An error in a row that is not needed is none, as in SQLite and PostgreSQL.
    assert.are.equal("1", all("SELECT i FROM (SELECT id AS i, 1 / (3 - id) FROM t) LIMIT 1"))
  end)

  it("are made once for each use of a CTE, and once for a query run for each row", function()
    assert.are.equal(
      "20000",
      all("WITH c AS (SELECT seen(id) AS i FROM t) SELECT count(*) FROM c JOIN c d ON c.i = d.i")
    )
    assert.are.equal(20000, calls)
    calls = 0
    all(
      "WITH c AS (SELECT seen(id) AS i FROM t) SELECT (SELECT max(i) FROM c), (SELECT min(i) FROM c)"
    )
    assert.are.equal(20000, calls)
    calls = 0
    -- (the outer subquery reads o.id: it runs for each row, the one in it does not)
    local sql = "SELECT (SELECT count(*) FROM (SELECT seen(id) AS i FROM t WHERE id < 100) s "
      .. "WHERE s.i > o.id) FROM t o LIMIT 3"
    assert.are.equal("98 97 96", all(sql))
    assert.are.equal(99, calls)
  end)

  it("are all sorted for WITH TIES", function()
    local n = select(
      2,
      all("SELECT k FROM t WHERE id < 5000 ORDER BY k FETCH FIRST 3 ROWS WITH TIES"):gsub("0", "")
    )
    assert.are.equal(714, n)
  end)

  it("are sorted for a LIMIT as they are without it", function()
    local keys = { "k", "k DESC", "k, id DESC", "id % 3, k" }
    for _, key in ipairs(keys) do
      local whole = {}
      for row in db:rows("SELECT id FROM t WHERE id < 500 ORDER BY " .. key) do
        whole[#whole + 1] = row[1]
      end
      for _, l in ipairs({ { 0, 0 }, { 1, 0 }, { 10, 0 }, { 60, 45 }, { 300, 190 }, { 600, 0 } }) do
        local got = {}
        local limit = (" LIMIT %d OFFSET %d"):format(l[1], l[2])
        for row in db:rows("SELECT id FROM t WHERE id < 500 ORDER BY " .. key .. limit) do
          got[#got + 1] = row[1]
        end
        local want = {}
        for i = l[2] + 1, math.min(l[1] + l[2], #whole) do
          want[#want + 1] = whole[i]
        end
        assert.are.same(want, got)
      end
    end
  end)
end)
