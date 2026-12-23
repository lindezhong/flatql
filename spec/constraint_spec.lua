-- The fields of a constraint's error (constraint.lua): which constraint, of which table.
local flatql = require("flatql")
local helpers = require("spec.helpers")

local db

-- The error of a statement, as "constraint schema table column datatype" (- for none).
local function fields(sql, h)
  local ok, e = (h or db):exec(sql)
  assert(not ok, sql)
  ---@cast e flatql.Error
  local out = {}
  for i, k in ipairs({
    "constraint_name",
    "schema_name",
    "table_name",
    "column_name",
    "datatype_name",
  }) do
    out[i] = e[k] or "-"
  end
  return table.concat(out, " "), e
end

local function run(sql)
  assert(db:exec(sql))
end

describe("a constraint's error", function()
  before_each(function()
    db = assert(flatql.open(":memory:"))
    run([[
      CREATE TABLE p (id INTEGER PRIMARY KEY, k TEXT UNIQUE);
      INSERT INTO p VALUES (1, 'a'), (2, 'b');
      CREATE TABLE t (a INTEGER NOT NULL, b INTEGER CHECK (b > 0), c INTEGER,
        CONSTRAINT small CHECK (c < 100), CONSTRAINT once UNIQUE (a, c));
      INSERT INTO t VALUES (1, 1, 1);
    ]])
  end)

  it("names the constraint, its table and a NOT NULL's column", function()
    assert.are.equal("t_a_not_null main t a -", fields("INSERT INTO t VALUES (NULL, 1, 1)"))
    assert.are.equal("t_b_check main t - -", fields("INSERT INTO t VALUES (2, 0, 1)"))
    assert.are.equal("small main t - -", fields("UPDATE t SET c = 100"))
    assert.are.equal("once main t - -", fields("INSERT INTO t VALUES (1, 2, 1)"))
    assert.are.equal("p_pkey main p - -", fields("INSERT INTO p VALUES (1, 'c')"))
    assert.are.equal("p_k_key main p - -", fields("INSERT OR FAIL INTO p VALUES (3, 'a')"))
    run("CREATE UNIQUE INDEX one ON t (b)")
    assert.are.equal("one main t - -", fields("INSERT INTO t VALUES (3, 1, 3)"))
  end)

  it("leaves the message and the text as they were", function()
    local _, e = fields("INSERT INTO t VALUES (NULL, 1, 1)")
    assert.are.equal("NOT NULL constraint failed: t.a", e.message)
    assert.are.equal("23502", e.sqlstate)
    assert.are.equal("flatql: <sql>:1: NOT NULL constraint failed: t.a (CONSTRAINT)", tostring(e))
    assert.is_nil(e.about)
  end)

  it("names a foreign key, whichever side broke it", function()
    run([[
      PRAGMA foreign_keys = on;
      CREATE TABLE c (x INTEGER REFERENCES p, y TEXT,
        CONSTRAINT by_k FOREIGN KEY (y) REFERENCES p (k) ON DELETE RESTRICT);
      INSERT INTO c VALUES (1, NULL), (NULL, 'b');
    ]])
    assert.are.equal("c_x_fkey main c - -", fields("INSERT INTO c VALUES (9, 'a')"))
    assert.are.equal("by_k main c - -", fields("INSERT INTO c VALUES (1, 'z')"))
    assert.are.equal("c_x_fkey main c - -", fields("DELETE FROM p WHERE id = 1"))
    assert.are.equal("by_k main c - -", fields("DELETE FROM p WHERE id = 2"))
  end)

  it("names what was deferred, at COMMIT", function()
    run([[
      PRAGMA foreign_keys = on;
      CREATE TABLE d (x INTEGER REFERENCES p DEFERRABLE INITIALLY DEFERRED,
        y INTEGER UNIQUE DEFERRABLE INITIALLY DEFERRED);
      BEGIN;
      INSERT INTO d VALUES (9, 1);
    ]])
    assert.are.equal("d_x_fkey main d - -", fields("SET CONSTRAINTS ALL IMMEDIATE"))
    assert.are.equal("d_x_fkey main d - -", fields("COMMIT")) -- which ends the transaction
    run("BEGIN; INSERT INTO d VALUES (1, 1), (2, 1)")
    assert.are.equal("d_y_key main d - -", fields("COMMIT"))
    local ok, e = pcall(db.transaction, db, function()
      run("INSERT INTO d VALUES (8, 1)")
    end)
    assert.is_false(ok)
    ---@cast e flatql.Error
    assert.are.equal("d_x_fkey", e.constraint_name)
  end)

  it("names a domain and a view", function()
    run([[
      CREATE DOMAIN pos AS INTEGER NOT NULL CONSTRAINT above CHECK (VALUE > 0);
      CREATE TABLE q (v pos);
      CREATE VIEW low AS SELECT a, c FROM t WHERE c < 10 WITH CHECK OPTION;
    ]])
    assert.are.equal("above main - - pos", fields("INSERT INTO q VALUES (-1)"))
    assert.are.equal("pos_not_null main - - pos", fields("INSERT INTO q VALUES (NULL)"))
    local text, e = fields("INSERT INTO low VALUES (5, 50)")
    assert.are.equal("- main low - -", text)
    assert.are.equal("44000", e.sqlstate)
  end)

  it("has the session's name of the database", function()
    run([[
      ATTACH ':memory:' AS other;
      CREATE TABLE other.t (a INTEGER NOT NULL);
      CREATE TEMP TABLE s (a INTEGER PRIMARY KEY);
      INSERT INTO s VALUES (1);
      CREATE SCHEMA two;
      CREATE TABLE two.t (a INTEGER UNIQUE);
      INSERT INTO two.t VALUES (1);
    ]])
    assert.are.equal("t_a_not_null other t a -", fields("INSERT INTO other.t VALUES (NULL)"))
    assert.are.equal("s_pkey temp s - -", fields("INSERT INTO s VALUES (1)"))
    assert.are.equal("t_a_key two t - -", fields("INSERT INTO two.t VALUES (1)"))
  end)

  it("names the constraint an ALTER TABLE adds", function()
    run("INSERT INTO t VALUES (5, 1, NULL)")
    assert.are.equal("t_c_check main t - -", fields("ALTER TABLE t ADD CHECK (c > 1)"))
    assert.are.equal("big main t - -", fields("ALTER TABLE t ADD CONSTRAINT big CHECK (c > 1)"))
    assert.are.equal("t_c_not_null main t c -", fields("ALTER TABLE t ALTER c SET NOT NULL"))
    assert.are.equal("t_b_key main t - -", fields("ALTER TABLE t ADD UNIQUE (b)"))
    assert.are.equal("t_pkey main t c -", fields("ALTER TABLE t ADD PRIMARY KEY (c)"))
    assert.are.equal("i main t - -", fields("CREATE UNIQUE INDEX i ON t (b)"))
    run("PRAGMA foreign_keys = on; INSERT INTO t VALUES (9, 9, 9)")
    assert.are.equal(
      "t_a_fkey main t - -",
      fields("ALTER TABLE t ADD FOREIGN KEY (a) REFERENCES p")
    )
  end)

  it("keeps UNIQUE (VALUE) one of the entire row", function()
    local dir = helpers.tmpdir()
    local h = assert(flatql.open(dir))
    assert(
      h:exec("CREATE TABLE r (a INTEGER, b TEXT, UNIQUE (VALUE)); INSERT INTO r VALUES (1, 'x')")
    )
    h:close()
    h = assert(flatql.open(dir))
    assert.are.equal("r_value_key main r - -", fields("INSERT INTO r VALUES (1, 'x')", h))
    assert(
      h:exec("ALTER TABLE r ADD c INTEGER; UPDATE r SET c = 1; INSERT INTO r VALUES (1, 'x', 2)")
    )
    h:close()
    h = assert(flatql.open(dir))
    assert.are.equal("r_value_key main r - -", fields("INSERT INTO r VALUES (1, 'x', 2)", h))
    local sql = require("flatql.catalog").create_sql(select(2, h.dbs:find("main", "r")))
    assert.is_truthy(sql:find("UNIQUE (VALUE)", 1, true))
    h:close()
  end)

  it("has none of these fields when it is no table's constraint", function()
    assert.are.equal("- - - - -", fields("SELECT nope"))
    run([[
      CREATE TRIGGER no BEFORE DELETE ON t BEGIN SELECT RAISE(ABORT, 'kept'); END
    ]])
    assert.are.equal("- - - - -", fields("DELETE FROM t"))
  end)
end)
