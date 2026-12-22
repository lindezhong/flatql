-- Lengths and ranges of types on what a file holds already (types.lua limit_of): longer values
-- are read, kept by an UPDATE of other columns, listed by integrity_check, and refused when
-- they are written.
local flatql = require("flatql")
local helpers = require("spec.helpers")

local function all(db, sql)
  local out = {}
  for row in db:rows(sql) do
    local parts = {}
    for i = 1, #row do
      parts[i] = tostring(row[i])
    end
    out[#out + 1] = table.concat(parts, "|")
  end
  return out
end

local function fails(db, sql)
  local ok, err = db:exec(sql)
  assert(not ok, "expected an error: " .. sql)
  return err
end

describe("lengths and ranges", function()
  local dir, db
  before_each(function()
    dir = helpers.tmpdir()
    db = assert(flatql.open(dir))
    assert(db:exec([[
      CREATE TABLE t (id INTEGER PRIMARY KEY, a VARCHAR(3), b CHAR(3), s SMALLINT,
        g VARCHAR(3) AS (a || 'x'));
      INSERT INTO t (id, a, b, s) VALUES (1, 'ab', 'x', 1);
    ]]))
    db:close()
    local f = assert(io.open(dir .. "/t.json", "wb"))
    f:write('[\n  {"id": 1, "a": "abcdef", "b": "x", "s": 70000}\n]\n')
    f:close()
    db = assert(flatql.open(dir))
  end)
  after_each(function()
    db:close()
    helpers.rmdir(dir)
  end)

  it("read what a file holds, a CHAR(n) without its spaces too", function()
    assert.same({ "1|abcdef|x|70000|abcdefx" }, all(db, "SELECT * FROM t WHERE b = 'x'"))
    assert.same({ "1" }, all(db, "SELECT count(*) FROM t WHERE b = 'x '"))
  end)

  it("are listed by integrity_check", function()
    assert.same({
      "value too long for type character varying(3) in t.a",
      "smallint out of range in t.s",
      "value too long for type character varying(3) in t.g",
    }, all(db, "PRAGMA integrity_check"))
  end)

  it("stop no change of other columns", function()
    assert(db:exec("UPDATE t SET b = 'yy'"))
    assert(db:exec("ALTER TABLE t ALTER COLUMN s TYPE INTEGER"))
    assert.same({ "1|abcdef|yy |70000|abcdefx" }, all(db, "SELECT * FROM t"))
  end)

  it("are errors of what is written", function()
    local err = fails(db, "UPDATE t SET a = a")
    assert.equal("MISMATCH", err.code)
    assert.equal("22001", err.sqlstate)
    err = fails(db, "UPDATE t SET s = s")
    assert.equal("22003", err.sqlstate)
  end)

  it("leave CHAR(n)'s collation out of the schema", function()
    assert(db:exec("CREATE INDEX ib ON t (b)"))
    assert.same({ "BINARY" }, all(db, "SELECT coll FROM pragma_index_xinfo('ib') WHERE cid >= 0"))
    for _, sql in ipairs(all(db, "SELECT sql FROM flatql.tables WHERE name = 't'")) do
      assert.is_nil(sql:find("COLLATE", 1, true))
    end
    db:close()
    db = assert(flatql.open(dir))
    assert.same({ "1" }, all(db, "SELECT count(*) FROM t WHERE b = 'x'"))
  end)
end)
