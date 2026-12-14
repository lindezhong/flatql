-- Generated columns in files: a VIRTUAL one is not in the file, a STORED one is, computed
-- again when read (the expression wins over what the file has, written back with the
-- table's next commit).
local flatql = require("flatql")
local helpers = require("spec.helpers")

local function write(path, text)
  local f = assert(io.open(path, "wb"))
  f:write(text)
  f:close()
end

local function read(path)
  local f = assert(io.open(path, "rb"))
  local s = f:read("*a")
  f:close()
  return s
end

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

describe("generated columns in files", function()
  for _, fmt in ipairs({ "json", "csv", "yaml" }) do
    it("keeps a VIRTUAL one out of the " .. fmt .. " file, a STORED one in", function()
      local dir = helpers.tmpdir()
      local db = assert(flatql.open(dir))
      assert(
        db:exec(
          ("CREATE TABLE t (a INTEGER, s INTEGER AS (a * 2) STORED, v AS (a + 1))" .. " USING %s"):format(
            fmt
          )
        )
      )
      assert(db:exec("INSERT INTO t (a) VALUES (1), (2)"))
      local text = read(dir .. "/t." .. fmt)
      assert.is_truthy(text:find("s", 1, true))
      assert.is_falsy(text:find("v", 1, true))
      db:close()
      db = assert(flatql.open(dir))
      assert.are.equal("1,2,2|2,4,3", all(db, "SELECT * FROM t ORDER BY a"))
      assert.are.equal("2", all(db, "SELECT a FROM t WHERE v = 3"))
      db:close()
      helpers.rmdir(dir)
    end)
  end

  it("computes a STORED one again from the file's other columns", function()
    local dir = helpers.tmpdir()
    local db = assert(flatql.open(dir))
    assert(db:exec("CREATE TABLE t (a INTEGER, s INTEGER AS (a * 2) STORED) USING yaml"))
    assert(db:exec("INSERT INTO t (a) VALUES (1), (2)"))
    db:close()
    local path = dir .. "/t.yaml"
    write(path, "# edited by hand\n- a: 1\n  s: 99\n- a: 2\n  s: 4\n")
    db = assert(flatql.open(dir))
    assert.are.equal("1,2|2,4", all(db, "SELECT * FROM t ORDER BY a"))
    assert.are.equal("# edited by hand\n- a: 1\n  s: 99\n- a: 2\n  s: 4\n", read(path))
    assert(db:exec("UPDATE t SET a = 3 WHERE a = 2"))
    assert.are.equal("# edited by hand\n- a: 1\n  s: 2\n- a: 3\n  s: 6\n", read(path))
    db:close()
    helpers.rmdir(dir)
  end)

  it("refuses a file that has a VIRTUAL one", function()
    local dir = helpers.tmpdir()
    local db = assert(flatql.open(dir))
    assert(db:exec("CREATE TABLE t (a INTEGER, v AS (a + 1))"))
    assert(db:exec("INSERT INTO t (a) VALUES (1)"))
    db:close()
    write(dir .. "/t.json", '[{"a": 1, "v": 2}]\n')
    db = assert(flatql.open(dir))
    local ok, err = pcall(all, db, "SELECT * FROM t")
    assert.is_false(ok)
    assert.matches("VIRTUAL generated column", tostring(err), 1, true)
    db:close()
    helpers.rmdir(dir)
  end)

  it("gives a VIRTUAL one added by ALTER TABLE to the rows, not to the file", function()
    local dir = helpers.tmpdir()
    local db = assert(flatql.open(dir))
    assert(db:exec("CREATE TABLE t (a INTEGER) USING csv"))
    assert(db:exec("INSERT INTO t VALUES (1), (2)"))
    local before = read(dir .. "/t.csv")
    assert(db:exec("ALTER TABLE t ADD COLUMN v AS (a * 10)"))
    assert.are.equal("1,10|2,20", all(db, "SELECT * FROM t ORDER BY a"))
    assert.are.equal(before, read(dir .. "/t.csv"))
    db:close()
    helpers.rmdir(dir)
  end)
end)
