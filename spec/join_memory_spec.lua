-- What a join leaves in memory: the hash of a table lives as long as the statement that made it
-- (join.lua st.hash), though the statement's plan is kept.
local flatql = require("flatql")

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
