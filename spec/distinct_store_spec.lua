-- Distinct types (distinct.lua) wherever a value meets a type: every place that stores one and
-- every operation, each given a value of the right type (taken) and of another distinct type
-- (refused). A new way to write a value goes in this list.
local flatql = require("flatql")

local SETUP = [[
  CREATE TYPE usd AS decimal(10, 2);
  CREATE TYPE eur AS decimal(10, 2);
  CREATE TABLE t (id integer PRIMARY KEY, p usd, e eur);
  INSERT INTO t VALUES (1, 5, 6);
  CREATE TABLE u (id integer UNIQUE, p usd);
  INSERT INTO u VALUES (1, 1);
  CREATE TABLE a (x usd ARRAY);
  INSERT INTO a VALUES (ARRAY[usd(1)]);
  CREATE VIEW v AS SELECT id, p FROM t;
  CREATE VIEW w AS SELECT id, p FROM t WHERE id > 0;
  CREATE TRIGGER wi INSTEAD OF INSERT ON w BEGIN SELECT 1; END;
  CREATE TRIGGER wu INSTEAD OF UPDATE ON w BEGIN SELECT 1; END;
]]

-- Where a value is stored: $c is a column of t, $f its type's function, of usd or eur.
local STORES = {
  "INSERT INTO u VALUES (2, $f(3))",
  "INSERT INTO u VALUES (2, usd(1)), (3, $f(1))",
  "INSERT INTO u VALUES (2, (SELECT $c FROM t))",
  "INSERT INTO u SELECT 2, $c FROM t",
  "INSERT INTO u SELECT 2, p FROM t UNION ALL SELECT 3, $c FROM t",
  "INSERT INTO u VALUES (1, 1) ON CONFLICT (id) DO UPDATE SET p = $f(1)",
  "INSERT INTO u SELECT id + 1, $c FROM FINAL TABLE (UPDATE t SET id = id)",
  "UPDATE t SET p = $c",
  "UPDATE t SET (id, p) = (1, $c)",
  "UPDATE t SET (id, p) = (SELECT 1, $c FROM t)",
  "UPDATE u SET p = t.$c FROM t",
  "UPDATE a SET x = ARRAY[$f(1)]",
  "UPDATE a SET x[1] = $f(1)",
  "MERGE INTO u USING t ON u.id = t.id WHEN MATCHED THEN UPDATE SET p = t.$c",
  "MERGE INTO u USING t ON u.id = 9 WHEN NOT MATCHED THEN INSERT VALUES (9, t.$c)",
  -- Views
  "INSERT INTO v VALUES (2, $f(1))",
  "UPDATE v SET p = $f(1)",
  "INSERT INTO w VALUES (2, $f(1))",
  "INSERT INTO w (p) SELECT $c FROM t",
  "UPDATE w SET p = $f(1)",
  "UPDATE w SET (id, p) = (SELECT 1, $c FROM t)",
  -- DEFAULTs and generated columns, when they are declared
  "CREATE TABLE d (p usd DEFAULT ($f(3)))",
  "CREATE TABLE d (x usd ARRAY DEFAULT (ARRAY[$f(3)]))",
  "ALTER TABLE t ALTER p SET DEFAULT ($f(1))",
  "CREATE TABLE n (i integer); ALTER TABLE n ADD COLUMN p usd DEFAULT ($f(1))",
  "CREATE TABLE d (p usd, e eur, g usd GENERATED ALWAYS AS ($c))",
  "ALTER TABLE t ADD COLUMN g usd GENERATED ALWAYS AS ($c)",
  "CREATE TABLE n (p usd, e eur); INSERT INTO n VALUES (1, 1); ALTER TABLE n ALTER p TYPE usd "
    .. "USING $c",
  "CREATE TABLE n (p usd, e eur); ALTER TABLE n ALTER $c TYPE usd",
  -- Triggers
  "CREATE TRIGGER g AFTER INSERT ON u BEGIN UPDATE t SET p = $c; END; INSERT INTO u VALUES (2, 1)",
  -- Routines
  "CREATE FUNCTION f () RETURNS usd BEGIN ATOMIC SELECT $c FROM t; END",
  "CREATE FUNCTION f (x integer) RETURNS usd RETURN $f(x)",
  "CREATE FUNCTION f () RETURNS usd ARRAY RETURN ARRAY[$f(1)]",
  "CREATE FUNCTION f (x usd DEFAULT ($f(1))) RETURNS integer RETURN 1; SELECT f()",
  "CREATE FUNCTION f () RETURNS TABLE (a usd) BEGIN ATOMIC SELECT $c FROM t; END; "
    .. "SELECT * FROM f()",
  "CREATE PROCEDURE f (a usd) BEGIN ATOMIC SELECT 1; END; CALL f($f(1))",
  "CREATE PROCEDURE f (OUT a usd) BEGIN ATOMIC SELECT $c FROM t; END; CALL f(NULL)",
  "CREATE PROCEDURE f (OUT a usd) BEGIN ATOMIC UPDATE t SET id = id RETURNING $c; END; "
    .. "CALL f(NULL)",
  "CREATE PROCEDURE f (OUT i integer, OUT a usd, OUT b usd) BEGIN ATOMIC "
    .. "SELECT id, p, $c FROM t; END; CALL f(NULL, NULL, NULL)",
  "CREATE PROCEDURE f (OUT a usd) BEGIN ATOMIC DECLARE c CURSOR FOR SELECT $c FROM t; "
    .. "OPEN c; FETCH c INTO a; END; CALL f(NULL)",
  "CREATE PROCEDURE f (INOUT a usd ARRAY) BEGIN ATOMIC DECLARE c CURSOR FOR SELECT $c FROM t; "
    .. "OPEN c; FETCH c INTO a[1]; END; CALL f(ARRAY[usd(1)])",
  "CREATE PROCEDURE f () BEGIN ATOMIC DECLARE c CURSOR FOR SELECT p FROM t FOR UPDATE; OPEN c; "
    .. "FETCH c; UPDATE t SET p = $f(1) WHERE CURRENT OF c; END; CALL f()",
}

-- What takes values of one type together.
local TOGETHER = {
  "SELECT p = $c FROM t",
  "SELECT p < $c FROM t",
  "SELECT p IN ($c) FROM t",
  "SELECT p IN (SELECT $c FROM t) FROM t",
  "SELECT p = ANY (SELECT $c FROM t) FROM t",
  "SELECT p BETWEEN $c AND $c FROM t",
  "SELECT (id, p) = (id, $c) FROM t",
  "SELECT p IS DISTINCT FROM $c FROM t",
  "SELECT CASE p WHEN $c THEN 1 END FROM t",
  "SELECT CASE WHEN id = 1 THEN p ELSE $c END FROM t",
  "SELECT CASE WHEN id = 1 THEN ARRAY[p] ELSE ARRAY[$c] END FROM t",
  "SELECT COALESCE(p, $c) FROM t",
  "SELECT GREATEST(p, $c) FROM t",
  "SELECT p FROM t UNION SELECT $c FROM t",
  "SELECT p FROM t UNION ALL SELECT $c FROM t",
  "SELECT 1 FROM t JOIN (SELECT $c AS p FROM t) x USING (p)",
  "SELECT 1 FROM u NATURAL JOIN (SELECT $c AS p FROM t) x",
  "SELECT ARRAY[p, $c] FROM t",
  "SELECT p MEMBER OF MULTISET[$c] FROM t",
  "SELECT MULTISET[p] MULTISET UNION MULTISET[$c] FROM t",
  "WITH RECURSIVE r(p) AS (SELECT p FROM t UNION SELECT $c FROM t) SELECT * FROM r",
}

-- What takes no distinct type, though its source type.
local NEVER = {
  "SELECT p + 1 FROM t",
  "SELECT -p FROM t",
  "SELECT p || 'x' FROM t",
  "SELECT p LIKE 'x' FROM t",
  "SELECT p = 5 FROM t",
  "SELECT p = '5' FROM t",
  "SELECT p -> '$' FROM t",
  "SELECT 1 FROM t WHERE p",
  "SELECT 1 FROM t LIMIT usd(1)",
  "SELECT abs(p) FROM t",
  "SELECT sum(p) FROM t",
  "SELECT sum(p) OVER () FROM t",
  "SELECT CAST(p AS text) FROM t",
}

describe("distinct types", function()
  local function run(sql)
    local db = assert(flatql.open(":memory:"))
    assert(db:exec(SETUP))
    local ok, e = db:exec(sql)
    db:close()
    ---@cast e flatql.Error
    return ok, not ok and e.sqlstate or nil, not ok and e.message or nil
  end

  local function with(sql, c, f)
    return (sql:gsub("%$c", c):gsub("%$f", f))
  end

  it("are converted to no other where a value is stored", function()
    for _, sql in ipairs(STORES) do
      local ok, _, message = run(with(sql, "p", "usd"))
      assert.are.equal(true, ok and true, with(sql, "p", "usd") .. ": " .. tostring(message))
      local other = with(sql, "e", "eur")
      local taken, state = run(other)
      assert.are.equal(nil, taken, other)
      local want = other:find("CALL f(eur", 1, true) and "42883"
        or other:find("FUNCTION f") and not other:find("TABLE %(a") and "42846"
        or "42804"
      assert.are.equal(want, state, other)
    end
  end)

  it("are not mixed", function()
    for _, sql in ipairs(TOGETHER) do
      local ok, _, message = run(with(sql, "p", "usd"))
      assert.are.equal(true, ok and true, with(sql, "p", "usd") .. ": " .. tostring(message))
      local other = with(sql, "e", "eur")
      local taken, state = run(other)
      assert.are.equal(nil, taken, other)
      local known = state == "42883" or state == "42804" or state == "42846"
      assert.are.equal(true, known, other .. state)
    end
  end)

  it("have none of their source's operations", function()
    for _, sql in ipairs(NEVER) do
      local taken, state = run(sql)
      assert.are.equal(nil, taken, sql)
      local known = state == "42883" or state == "42804" or state == "42846"
      assert.are.equal(true, known and true, sql .. ": " .. state)
    end
  end)

  it("are stored as their source type, and in no other", function()
    for _, sql in ipairs({
      "CREATE TABLE d (x usd); ALTER TABLE d ALTER x TYPE %s",
      "CREATE TABLE d (x %s DEFAULT (usd(1)))",
      "CREATE TABLE d (p usd, x %s GENERATED ALWAYS AS (p))",
      "CREATE TABLE d (x %s); INSERT INTO d VALUES (usd(1))",
      "CREATE PROCEDURE f (OUT a %s) BEGIN ATOMIC SELECT p FROM t; END; CALL f(NULL)",
    }) do
      local ok, _, message = run(sql:format("decimal(10, 2)"))
      assert.are.equal(true, ok and true, sql .. ": " .. tostring(message))
      for _, other in ipairs({ "integer", "text" }) do -- (without a cast: usercast.lua)
        local taken, state = run(sql:format(other))
        assert.are.equal(nil, taken, sql:format(other))
        assert.are.equal("42804", state)
      end
    end
  end)
end)
