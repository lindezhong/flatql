-- SQL writes to the system tables on disk (design 7.5): .flatql/'s files and the data files
-- change as the DDL with the same effect changes them, in the statement's transaction.
local flatql = require("flatql")
local F = require("flatql.fs")
local helpers = require("spec.helpers")

local function write(path, text)
  local f = assert(io.open(path, "wb"))
  f:write(text)
  f:close()
end

local function read(path)
  local f = io.open(path, "rb")
  if not f then
    return nil
  end
  local s = f:read("*a")
  f:close()
  return s
end

local function all(db, sql)
  local out = {}
  for row in db:rows(sql) do
    local t = {}
    for i = 1, #row do
      t[i] = tostring(row[i])
    end
    out[#out + 1] = table.concat(t, "|")
  end
  return out
end

local function mkdir(path)
  assert(os.execute((helpers.windows and 'mkdir "%s"' or "mkdir -p '%s'"):format(path)))
end

local backends = {}
for _, name in ipairs(F.ORDER) do
  local forced = helpers.fs_backend()
  if (not forced or forced == name) and F.available(name) then
    backends[#backends + 1] = name
  end
end

for _, backend in ipairs(backends) do
  describe("writes to the system tables on disk (" .. backend .. ")", function()
    local dir, opts
    before_each(function()
      dir = helpers.tmpdir()
      opts = { fs = backend }
      if backend == "stdlib" then
        opts.mkdir = function(p)
          mkdir(p)
          return true
        end
      end
    end)
    after_each(function()
      helpers.rmdir(dir)
    end)
    local function p(name)
      return dir .. "/" .. name
    end

    it("converts a column's values in place when its type changes", function()
      write(p("t.json"), '[\n  // n as text\n  {"id": 1, "n": "10"},\n  {"id": 2, "n": "20"}\n]\n')
      local db = assert(flatql.open(dir, opts))
      assert(db:exec("CREATE TABLE t (id INTEGER PRIMARY KEY, n TEXT)"))
      assert(db:exec("UPDATE flatql.columns SET type = 'INTEGER' WHERE name = 'n'"))
      assert.are.equal(
        '[\n  // n as text\n  {"id": 1, "n": 10},\n  {"id": 2, "n": 20}\n]\n',
        read(p("t.json"))
      )
      assert.matches(
        '"name": "n", "type": "INTEGER"',
        assert(read(p(".flatql/columns.json"))),
        1,
        true
      )
      local other = assert(flatql.open(dir, opts))
      assert.are.same({ "10|integer", "20|integer" }, all(other, "SELECT n, typeof(n) FROM t"))
    end)

    it("writes a key records lack before a column's DEFAULT changes", function()
      write(p("t.json"), '[\n  {"id": 1},\n  {"id": 2, "s": "x"}\n]\n')
      local db = assert(flatql.open(dir, opts))
      assert(db:exec("CREATE TABLE t (id INTEGER PRIMARY KEY, s TEXT DEFAULT 'old')"))
      assert(db:exec("UPDATE flatql.columns SET dflt_value = '''new''' WHERE name = 's'"))
      assert.are.equal('[\n  {"id": 1, "s": "old"},\n  {"id": 2, "s": "x"}\n]\n', read(p("t.json")))
      local other = assert(flatql.open(dir, opts))
      assert.are.same({ "1|old", "2|x" }, all(other, "SELECT * FROM t"))
    end)

    it("writes the columns of 0.4.0 only when they are not NULL", function()
      local db = assert(flatql.open(dir, opts))
      assert(db:exec("CREATE TABLE t (a NOT NULL, b UNIQUE, CHECK (a > 0))"))
      assert(db:exec("CREATE INDEX ta ON t (a)"))
      local function keys()
        local text = ""
        for _, t in ipairs({ "columns", "indexes", "index_columns", "constraints" }) do
          text = text .. assert(read(p(".flatql/" .. t .. ".json")))
        end
        return text
      end
      for _, k in ipairs({ "notnull_conflict", "where_sql", "on_conflict", "expr", '"cid": null' }) do
        assert.is_nil(keys():find(k, 1, true))
      end
      -- Set, the key is written; NULL again, the row (written anew) has it no more.
      assert(db:exec("UPDATE flatql.columns SET notnull_conflict = 'ignore' WHERE name = 'a'"))
      assert.matches('"notnull_conflict": "ignore"', keys(), 1, true)
      assert(db:exec("UPDATE flatql.columns SET notnull_conflict = NULL WHERE name = 'a'"))
      assert.is_nil(keys():find("notnull_conflict", 1, true))
      local other = assert(flatql.open(dir, opts))
      assert.are.same(
        { "a|NULL" },
        all(other, "SELECT name, notnull_conflict FROM flatql.columns WHERE name = 'a'")
      )
    end)

    it("renames the data file with the table's row, and drops it with the row", function()
      local db = assert(flatql.open(dir, opts))
      assert(db:exec("CREATE TABLE t (a, b) WITH (schema = 'none'); INSERT INTO t VALUES (1, 2)"))
      assert(db:exec("UPDATE flatql.tables SET name = 'u' WHERE name = 't'"))
      assert.is_nil(read(p("t.json")))
      assert.are.equal('[\n  {"a": 1, "b": 2}\n]\n', read(p("u.json")))
      assert(db:exec("UPDATE flatql.columns SET name = 'c' WHERE tbl_name = 'u' AND name = 'b'"))
      assert.are.equal('[\n  {"a": 1, "c": 2}\n]\n', read(p("u.json")))
      assert(db:exec("DELETE FROM flatql.tables WHERE name = 'u'"))
      assert.is_nil(read(p("u.json")))
      assert.are.equal("[\n]\n", read(p(".flatql/columns.json")))
    end)

    it("leaves the files as they were when the transaction rolls back", function()
      write(p("t.csv"), "a,b\n1,x\n")
      local db = assert(flatql.open(dir, opts))
      assert(db:exec("CREATE TABLE t (a INTEGER, b TEXT)"))
      local columns = read(p(".flatql/columns.json"))
      assert(db:exec("BEGIN"))
      assert(db:exec("UPDATE flatql.tables SET name = 'u' WHERE name = 't'"))
      assert(
        db:exec("INSERT INTO flatql.columns (schema, tbl_name, name) VALUES ('main', 'u', 'c')")
      )
      assert(db:exec("ROLLBACK"))
      assert.are.equal("a,b\n1,x\n", read(p("t.csv")))
      assert.is_nil(read(p("u.csv")))
      assert.are.equal(columns, read(p(".flatql/columns.json")))
      assert.are.same({ "1|x" }, all(db, "SELECT * FROM t"))
    end)

    it("adds a CSV column with its DEFAULT, written on every line", function()
      write(p("t.csv"), "a\n1\n2\n")
      local db = assert(flatql.open(dir, opts))
      assert(db:exec("CREATE TABLE t (a INTEGER)"))
      assert(db:exec([[INSERT INTO flatql.columns (schema, tbl_name, name, type, dflt_value)
        VALUES ('main', 't', 'b', 'TEXT', '''n''')]]))
      assert.are.equal("a,b\n1,n\n2,n\n", read(p("t.csv")))
    end)

    it("refuses on a read-only handle", function()
      local db = assert(flatql.open(dir, opts))
      assert(db:exec("CREATE TABLE t (a)"))
      local ro = assert(flatql.open(dir, { fs = backend, readonly = true }))
      local ok, err = ro:exec("UPDATE flatql.columns SET type = 'TEXT'")
      assert.is_nil(ok)
      assert.matches("attempt to write a readonly database", tostring(err), 1, true)
    end)
  end)
end
