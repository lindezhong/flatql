-- How often DDL parses the texts of other objects: what a statement looks at before its change
-- and after it is parsed once (alter.lua parse_text, callers.lua parsed).
local flatql = require("flatql")
local parser = require("flatql.parser")

-- The texts parsed while sql runs, but its own: how many, and how many different ones.
local function parses(db, sql)
  local real, n, seen, different = parser.parse, 0, {}, 0
  ---@diagnostic disable-next-line: duplicate-set-field
  parser.parse = function(text, ...)
    n = n + 1
    if not seen[text] then
      seen[text], different = true, different + 1
    end
    return real(text, ...)
  end
  local ok, err = db:exec(sql)
  parser.parse = real
  assert(ok, err)
  return n, different
end

describe("DDL with views", function()
  local db
  before_each(function()
    db = assert(flatql.open(":memory:"))
    assert(db:exec([[CREATE TABLE t (id INTEGER PRIMARY KEY, a INTEGER); CREATE TABLE z (a);
      CREATE FUNCTION g(x integer) RETURNS integer LANGUAGE SQL RETURN x + 1]]))
    for i = 1, 20 do
      assert(db:exec(("CREATE VIEW v%d AS SELECT id, g(a) + %d AS a FROM t"):format(i, i)))
    end
  end)

  for _, sql in ipairs({
    "CREATE FUNCTION f(x integer) RETURNS integer LANGUAGE SQL RETURN x + 1",
    "DROP TABLE z",
    "DROP VIEW v20",
  }) do
    it("parses each text once: " .. sql, function()
      local n, different = parses(db, sql)
      assert.is_true(different >= 19)
      -- (its own body, and a dropped view's, may be read twice)
      assert.is_true(n <= different + 2)
    end)
  end

  it("still finds what the change breaks", function()
    -- A second f that a call would now be of.
    assert(db:exec([[CREATE FUNCTION f(x numeric) RETURNS integer LANGUAGE SQL RETURN 1;
      CREATE VIEW w AS SELECT f(a) AS b FROM t]]))
    local sql = "CREATE FUNCTION f(x integer) RETURNS integer LANGUAGE SQL RETURN 2"
    local ok, err = db:exec(sql) ---@type any, any
    assert.is_nil(ok)
    assert.is_truthy(err.message:find("other objects depend on f(numeric): CAST the", 1, true))
    ok, err = db:exec("DROP TABLE t")
    assert.is_nil(ok)
    assert.is_truthy(err.message:find("depend", 1, true))
    assert(db:exec("DROP TABLE t CASCADE"))
    for row in db:rows("SELECT count(*) FROM flatql.tables WHERE type = 'view'") do
      assert.are.equal(0, row[1])
    end
  end)

  it("parses a domain's CHECK once when it is compiled", function()
    assert(db:exec("CREATE DOMAIN d AS integer CHECK (VALUE > 0); CREATE TABLE q (x d)"))
    local n, different = parses(db, "INSERT INTO q VALUES (1)")
    assert.is_true(n <= different + 1)
    local ok, err = db:exec("INSERT INTO q VALUES (0)") ---@type any, any
    assert.is_nil(ok)
    assert.is_truthy(err.message:find("violates check constraint", 1, true))
  end)
end)
