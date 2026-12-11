-- ALTER TABLE on disk (design 7.5): the data files' keys and names change in place, the
-- rest of each file byte for byte; the change is the transaction's, as any write.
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
  describe("ALTER TABLE on disk (" .. backend .. ")", function()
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

    it("renames a column's key in every JSON record, comments and layout kept", function()
      write(
        p("t.json"),
        '[\n  // people\n  {"id": 1, "name": "a"},\n  {"id": 2,\n   "name": "b", "x": [1, 2]}\n]\n'
      )
      local db = assert(flatql.open(dir, opts))
      assert(db:exec("CREATE TABLE t (id INTEGER, name TEXT, x)"))
      assert(db:exec('ALTER TABLE t RENAME COLUMN name TO "full name"'))
      assert.are.equal(
        '[\n  // people\n  {"id": 1, "full name": "a"},\n  {"id": 2,\n   "full name": "b",'
          .. ' "x": [1, 2]}\n]\n',
        read(p("t.json"))
      )
      local other = assert(flatql.open(dir, opts))
      assert.are.same({ "1|a", "2|b" }, all(other, 'SELECT id, "full name" FROM t'))
    end)

    it("renames a CSV header's name, the others as written", function()
      write(p("c.csv"), 'id,"na me",x\r\n1,a,"q,1"\r\n2,b,\r\n')
      local db = assert(flatql.open(dir, opts))
      assert(db:exec('CREATE TABLE c (id INTEGER, "na me" TEXT, x TEXT) USING csv'))
      assert(db:exec('ALTER TABLE c RENAME COLUMN "na me" TO name'))
      assert.are.equal('id,name,x\r\n1,a,"q,1"\r\n2,b,\r\n', read(p("c.csv")))
      assert(db:exec('ALTER TABLE c RENAME COLUMN x TO "x,y"'))
      assert.are.equal('id,name,"x,y"\r\n1,a,"q,1"\r\n2,b,\r\n', read(p("c.csv")))
    end)

    it("renames a key in YAML block and flow records", function()
      write(p("y.yaml"), "# people\n- id: 1   # first\n  name: a\n- {id: 2, name: b}\n-\n  id: 3\n")
      local db = assert(flatql.open(dir, opts))
      assert(db:exec("CREATE TABLE y (id INTEGER, name TEXT) USING yaml"))
      assert(db:exec('ALTER TABLE y RENAME COLUMN name TO "full name"'))
      assert(db:exec('ALTER TABLE y RENAME COLUMN id TO "a,b"'))
      assert.are.equal(
        '# people\n- a,b: 1   # first\n  full name: a\n- {"a,b": 2, full name: b}\n-\n  a,b: 3\n',
        read(p("y.yaml"))
      )
      local other = assert(flatql.open(dir, opts))
      assert.are.same({ "1|a", "2|b", "3|NULL" }, all(other, 'SELECT "a,b", "full name" FROM y'))
    end)

    it(
      "moves the data file with RENAME TO, at the commit, with the rows written meanwhile",
      function()
        write(p("t.json"), '[\n  {"a": 1}\n]\n')
        local db = assert(flatql.open(dir, opts))
        assert(db:exec("CREATE TABLE t (a INTEGER)"))
        assert(db:exec("BEGIN; INSERT INTO t VALUES (2); ALTER TABLE t RENAME TO t2"))
        assert.are.equal('[\n  {"a": 1}\n]\n', read(p("t.json")))
        assert.is_nil(read(p("t2.json")))
        assert(db:exec("COMMIT"))
        assert.is_nil(read(p("t.json")))
        assert.are.equal('[\n  {"a": 1},\n  {"a": 2}\n]\n', read(p("t2.json")))
        -- A file of the new name is not overwritten.
        write(p("t3.json"), "[]\n")
        local _, err = db:exec("ALTER TABLE t2 RENAME TO t3")
        assert.are.equal(
          "there is already another table or index with this name: t3",
          assert(err).message
        )
        -- Undone: both files as they were.
        assert(db:exec("BEGIN; ALTER TABLE t2 RENAME TO t4; ALTER TABLE t4 RENAME COLUMN a TO b"))
        assert(db:exec("ROLLBACK"))
        assert.is_nil(read(p("t4.json")))
        assert.are.equal('[\n  {"a": 1},\n  {"a": 2}\n]\n', read(p("t2.json")))
        assert.are.same({ "1", "2" }, all(db, "SELECT a FROM t2"))
        local other = assert(flatql.open(dir, opts))
        assert.are.same({ "1", "2" }, all(other, "SELECT a FROM t2"))
      end
    )

    it("gives a table without a file none when it is renamed", function()
      local db = assert(flatql.open(dir, opts))
      assert(db:exec("CREATE TABLE e (a); ALTER TABLE e RENAME TO f"))
      assert.is_nil(read(p("e.json")))
      assert.is_nil(read(p("f.json")))
      assert(db:exec("INSERT INTO f VALUES (1)"))
      assert.are.equal('[\n  {"a": 1}\n]\n', read(p("f.json")))
    end)
  end)
end
