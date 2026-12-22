-- GET DIAGNOSTICS (diagnostics.lua), what SQL alone does not see: its events. The statement
-- itself is in spec/sql/diagnostics.test.
local flatql = require("flatql")

describe("GET DIAGNOSTICS", function()
  it("gives a warning event for a text it cuts", function()
    local db = assert(flatql.open(":memory:"))
    assert(db:exec([[
      CREATE TABLE t (a INTEGER);
      CREATE PROCEDURE p (OUT f VARCHAR(4), OUT g VARCHAR(20)) BEGIN ATOMIC
        INSERT INTO t VALUES (1);
        GET DIAGNOSTICS f = COMMAND_FUNCTION, g = COMMAND_FUNCTION;
      END;
    ]]))
    db:events()
    local rows = {}
    for r in db:rows("CALL p(NULL, NULL)") do
      rows[#rows + 1] = { r[1], r[2] }
    end
    assert.are.same({ { "INSE", "INSERT" } }, rows)
    assert.are.same(
      { { kind = "warning", message = "string data, right truncation: parameter f" } },
      db:events()
    )
  end)

  it("leaves no area after a CALL that failed", function()
    local db = assert(flatql.open(":memory:"))
    assert(db:exec([[
      CREATE TABLE t (a INTEGER PRIMARY KEY);
      CREATE PROCEDURE p () BEGIN ATOMIC INSERT INTO t VALUES (1), (1); END;
      CREATE PROCEDURE q (OUT n INTEGER) GET DIAGNOSTICS n = NUMBER;
    ]]))
    local ok, e = db:exec("CALL p()")
    assert.is_nil(ok)
    ---@cast e flatql.Error
    assert.are.equal("t_pkey", e.constraint_name)
    for r in db:rows("CALL q(NULL)") do
      assert.are.equal(0, r[1])
    end
  end)

  it("says an invalid condition number by its SQLSTATE", function()
    local db = assert(flatql.open(":memory:"))
    assert(db:exec([[
      CREATE PROCEDURE p (OUT s CHAR(5)) GET DIAGNOSTICS CONDITION 1 s = RETURNED_SQLSTATE
    ]]))
    local ok, e = db:exec("CALL p(NULL)")
    assert.is_nil(ok)
    ---@cast e flatql.Error
    assert.are.equal("35000", e.sqlstate)
  end)
end)
