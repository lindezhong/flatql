-- What a join leaves in memory: the hash of a table lives as long as the statement that made it
-- (join.lua st.hash), though the statement's plan is kept. So do the rows of subqueries, views,
-- CTEs and table functions, the set of an IN and the values of window functions.
local flatql = require("flatql")
local helpers = require("spec.helpers")

-- The memory in use, in KB. A compiled trace holds tables as constants.
local function live()
  if rawget(_G, "jit") then
    require("jit").flush()
  end
  for _ = 1, 3 do
    collectgarbage()
  end
  return collectgarbage("count")
end

describe("a join's hash", function()
  local db
  before_each(function()
    db = assert(flatql.open(":memory:"))
    assert(db:exec([[CREATE TABLE a (id INTEGER, k INTEGER); CREATE TABLE b (id INTEGER, v INTEGER);
      INSERT INTO a SELECT value, value * 3 FROM generate_series(1, 20000);
      INSERT INTO b SELECT value * 3, value FROM generate_series(1, 20000)]]))
  end)

  local JOIN = "SELECT count(*) FROM a JOIN b ON a.k = b.id"

  it("is gone after the statement", function()
    local before = live()
    for row in db:rows(JOIN) do
      assert.are.equal(20000, row[1])
    end
    -- (over 2 MB with it)
    assert.is_true(live() - before < 300)
  end)

  it("is gone after a statement that failed", function()
    local before = live()
    -- (the last row's JSON is malformed)
    local sql =
      "SELECT json(CASE WHEN a.id = 20000 THEN '{' ELSE '1' END) FROM a JOIN b ON a.k = b.id"
    local ok, err = pcall(db.rows, db, sql) ---@type any, any
    assert.is_false(ok)
    assert.is_truthy(err.message:find("malformed JSON", 1, true))
    assert.is_true(live() - before < 300)
  end)

  it("is gone after each run of a prepared statement, which gives the same rows", function()
    local st = assert(db:prepare(JOIN .. " WHERE a.id > ?"))
    local before = live()
    for _, from in ipairs({ 0, 5, 19999 }) do
      for row in st:rows({ from }) do
        assert.are.equal(20000 - from, row[1])
      end
    end
    assert.is_true(live() - before < 300)
  end)
end)

describe("a finished statement", function()
  local db
  before_each(function()
    db = assert(flatql.open(":memory:"))
    assert(db:exec([[CREATE TABLE a (id INTEGER, k INTEGER); CREATE TABLE b (id INTEGER, v INTEGER);
      INSERT INTO a SELECT value, value * 3 FROM generate_series(1, 20000);
      INSERT INTO b SELECT value * 3, value FROM generate_series(1, 20000);
      CREATE VIEW w AS SELECT k, count(*) AS n FROM a GROUP BY k]]))
  end)

  for _, sql in ipairs({
    "SELECT count(*) FROM (SELECT id, k + 1 AS z FROM a)",
    "SELECT count(*) FROM (SELECT k FROM a UNION SELECT id FROM b)",
    "WITH c AS (SELECT id, k + 1 AS z FROM a) SELECT count(*) FROM c JOIN c d ON c.id = d.id",
    "SELECT count(*) FROM a WHERE k IN (SELECT id FROM b)",
    "SELECT count(*) FROM w",
    "SELECT count(*) FROM (SELECT row_number() OVER (ORDER BY k) FROM a)",
    "SELECT count(*) FROM generate_series(1, 20000)",
    "SELECT count(*) FROM a NATURAL JOIN (SELECT id FROM a) t",
    "WITH RECURSIVE r (n) AS (SELECT 1 UNION ALL SELECT n + 1 FROM r WHERE n < 20000) "
      .. "SELECT count(*) FROM r",
  }) do
    it("keeps no rows: " .. sql, function()
      local before = live()
      for _ = 1, 2 do
        assert.are.equal(20000, db:rows(sql)()[1])
      end
      local kept = live() - before
      assert.is_true(kept < 300)
    end)
  end

  it("keeps none when it fails either", function()
    local sql = "SELECT json(CASE WHEN id = 20000 THEN '{' ELSE '1' END) FROM (SELECT id FROM a)"
    local before = live()
    local ok, err = db:exec(sql)
    assert.is_nil(ok)
    assert.is_truthy(err.message:find("malformed JSON", 1, true))
    assert.is_true(live() - before < 300)
  end)

  it("in another one, called by a function, lets go of its own only", function()
    local dir = helpers.tmpdir()
    helpers.mkdir(dir .. "/x/lua/flatql/functions")
    local function put(path, text)
      local f = assert(io.open(dir .. "/" .. path, "wb"))
      f:write(text)
      f:close()
    end
    put("x/x.control", "version = '1'\nflatql_api = 1\nprovides = 'functions/inner_count'\n")
    put(
      "x/lua/flatql/functions/inner_count.lua",
      'return { nargs = 1, fn = function(_, v) return require("flatql").on_inner(v) end }'
    )
    local lines = { "id,v" }
    for i = 1, 50 do
      lines[#lines + 1] = i .. "," .. i * 2
    end
    helpers.mkdir(dir .. "/db")
    put("db/t.csv", table.concat(lines, "\n") .. "\n")
    for _, size in ipairs({ 0, 1 }) do
      local h = assert(flatql.open(dir .. "/db", { extension_path = { dir }, stream_size = size }))
      assert(h:exec("CREATE EXTENSION x"))
      rawset(flatql, "on_inner", function(v)
        return v + h:rows("SELECT count(*) FROM t a JOIN t b ON a.id = b.id")()[1]
      end)
      local sql = "SELECT sum(inner_count(b.v)), count(*) FROM t a JOIN t b ON a.id = b.id "
        .. "WHERE a.id IN (SELECT id FROM t)"
      local row = h:rows(sql)() or {}
      rawset(flatql, "on_inner", nil)
      assert.are.equal(2550 + 50 * 50, row[1])
      assert.are.equal(50, row[2])
      assert(h:exec("DROP EXTENSION x"))
      h:close()
    end
    helpers.rmdir(dir)
  end)
end)
