-- The PRAGMAs that read a database's files: integrity_check on rows a file brings that its
-- table's NOT NULLs and CHECKs refuse (spec/sql/pragma.test has the rest, beside SQLite's),
-- and user_version kept in flatql.settings.
local flatql = require("flatql")
local helpers = require("spec.helpers")

local function all(db, sql)
  local out = {}
  for row in db:rows(sql) do
    local r = {}
    for i = 1, #row do
      r[i] = tostring(row[i])
    end
    out[#out + 1] = table.concat(r, ",")
  end
  return table.concat(out, "|")
end

local function write(path, text)
  local f = assert(io.open(path, "wb"))
  f:write(text)
  f:close()
end

describe("PRAGMA integrity_check", function()
  local dir, db

  before_each(function()
    dir = helpers.tmpdir()
    db = assert(flatql.open(dir))
    assert(db:exec([[
      CREATE TABLE t (id INTEGER PRIMARY KEY, n TEXT NOT NULL, v INTEGER CHECK (v > 0));
      CREATE TABLE u (k INTEGER NOT NULL);
      INSERT INTO t VALUES (1, 'a', 1);
      INSERT INTO u VALUES (1);
    ]]))
    db:close()
    -- Rows the table's constraints refuse, written by something else.
    write(
      dir .. "/t.json",
      '[{"id": 1, "n": "a", "v": 1}, {"id": 2, "n": null, "v": -5}, {"id": 3, "v": 2}]\n'
    )
    write(dir .. "/u.json", '[{"k": null}]\n')
    db = assert(flatql.open(dir))
  end)

  after_each(function()
    db:close()
    helpers.rmdir(dir)
  end)

  it("reports each row's NULLs, then its failed CHECKs, table by table", function()
    assert.are.equal(
      "NULL value in t.n|CHECK constraint failed in t|NULL value in t.n|NULL value in u.k",
      all(db, "PRAGMA integrity_check")
    )
    -- quick_check: the same (a file's keys and types are checked when it is read).
    assert.are.equal(all(db, "PRAGMA integrity_check"), all(db, "PRAGMA quick_check"))
  end)

  it("stops at N errors, or checks the table named", function()
    assert.are.equal(
      "NULL value in t.n|CHECK constraint failed in t",
      all(db, "PRAGMA integrity_check(2)")
    )
    assert.are.equal("NULL value in u.k", all(db, "PRAGMA integrity_check(u)"))
    assert.are.equal("NULL value in u.k", all(db, "SELECT * FROM pragma_integrity_check('u')"))
    -- 0 or less: the default, 100.
    assert.are.equal(all(db, "PRAGMA integrity_check"), all(db, "PRAGMA integrity_check(0)"))
  end)

  it("reports a file it cannot read, and checks the others", function()
    db:close()
    write(dir .. "/u.json", '[{"k": "x"}]\n')
    db = assert(flatql.open(dir))
    local got = all(db, "PRAGMA integrity_check")
    assert.matches("^NULL value in t%.n|CHECK constraint failed in t|NULL value in t%.n|", got)
    assert.matches(
      "|cannot read u: [^|]*u%.json:1: column k: TEXT value x does not fit its type INTEGER$",
      got
    )
    assert.are.equal(
      "NULL value in t.n|CHECK constraint failed in t|NULL value in t.n",
      all(db, "PRAGMA integrity_check(t)")
    )
  end)

  it("is ok once the rows are fixed", function()
    assert(db:exec("DELETE FROM t WHERE id > 1; UPDATE u SET k = 0"))
    assert.are.equal("ok", all(db, "PRAGMA integrity_check"))
  end)
end)

describe("PRAGMA user_version", function()
  it("is kept in flatql.settings and read after the database is opened again", function()
    local dir = helpers.tmpdir()
    local db = assert(flatql.open(dir))
    assert(db:exec("PRAGMA user_version = 3; PRAGMA application_id = 1179407441"))
    db:close()
    db = assert(flatql.open(dir))
    assert.are.equal("3", all(db, "PRAGMA user_version"))
    assert.are.equal("1179407441", all(db, "PRAGMA application_id"))
    assert.are.equal(
      "application_id,1179407441|user_version,3",
      all(db, "SELECT * FROM flatql.settings WHERE name LIKE '%_i%' ORDER BY name")
    )
    db:close()
    -- A value no 32-bit integer is refused when the file is read.
    write(dir .. "/.flatql/settings.json", '[{"name": "user_version", "setting": "x"}]\n')
    local ok, err = flatql.open(dir)
    assert.is_nil(ok)
    assert.matches("user_version cannot be x", tostring(err))
    helpers.rmdir(dir)
  end)
end)
