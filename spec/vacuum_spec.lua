-- VACUUM on disk (design 8.8): a file written anew in its format's canonical layout, its
-- comments kept before the records they were in; VACUUM INTO a copy of a database.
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
  describe("VACUUM on disk (" .. backend .. ")", function()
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

    it("writes JSON a record a line, its comments on lines before it", function()
      write(
        p("t.json"),
        '// top\n[\n  // first\n  {"a": 1.50, // after a\n   "b": "x\\u0041"}, // trail\n'
          .. '  {"b":"y","a":2}\n  // end\n]\n// bottom\n'
      )
      local db = assert(flatql.open(dir, opts))
      assert(db:exec("CREATE TABLE t (a REAL, b TEXT)"))
      local before = all(db, "SELECT * FROM t")
      assert(db:exec("VACUUM"))
      local text = '// top\n[\n  // first\n  // after a\n  // trail\n  {"a": 1.5, "b": "xA"},\n'
        .. '  {"a": 2.0, "b": "y"}\n  // end\n]\n// bottom\n'
      assert.are.equal(text, read(p("t.json")))
      local other = assert(flatql.open(dir, opts))
      assert.are.same(before, all(other, "SELECT * FROM t"))
      assert(other:exec("VACUUM t"))
      assert.are.equal(text, read(p("t.json")))
    end)

    it("writes YAML in block style, CRLF and comments kept", function()
      write(
        p("y.yaml"),
        "# top\r\n- a: 1 # after a\r\n  # between\r\n  b: 'q'\r\n- {b: r, a: 2}\r\n"
      )
      local db = assert(flatql.open(dir, opts))
      assert(db:exec("VACUUM y")) -- by name: the stdlib backend lists no directory
      assert.are.equal(
        "# top\r\n# after a\r\n# between\r\n- a: 1\r\n  b: q\r\n- a: 2\r\n  b: r\r\n",
        read(p("y.yaml"))
      )
      local other = assert(flatql.open(dir, opts))
      assert.are.same({ "1|q", "2|r" }, all(other, "SELECT a, b FROM y"))
    end)

    it("writes CSV quoted only where it must be, its BOM and line ending kept", function()
      write(p("c.csv"), '\239\187\191"a","b"\n1,"x"\n"2","y,z"\n')
      local db = assert(flatql.open(dir, opts))
      assert(db:exec("VACUUM main.c"))
      assert.are.equal('\239\187\191a,b\n1,x\n2,"y,z"\n', read(p("c.csv")))
    end)

    it("writes the system tables' files anew", function()
      local db = assert(flatql.open(dir, opts))
      assert(db:exec("CREATE TABLE t (a)"))
      local path = p(".flatql/columns.json")
      write(path, "// t's\n" .. assert(read(path)):gsub(", ", ",  "))
      local other = assert(flatql.open(dir, opts))
      assert(other:exec("VACUUM flatql"))
      local text = assert(read(path))
      assert.matches("^// t's\n%[\n  {", text)
      assert.is_nil(text:find(",  ", 1, true))
    end)

    it("copies a database with VACUUM INTO, its metadata with it", function()
      write(p("t.json"), '[\n  // one\n  {"a": 1}\n]\n')
      local src = assert(flatql.open(dir, opts))
      assert(src:exec("CREATE TABLE t (a INTEGER); CREATE DATABASE sub"))
      assert(src:exec("CREATE TABLE sub.s (x TEXT) USING yaml; INSERT INTO sub.s VALUES ('v')"))
      assert(src:exec("CREATE INDEX sub.sx ON s (x)"))
      assert(src:exec("VACUUM sub INTO '" .. p("copy") .. "'"))
      local ok, err = src:exec("VACUUM INTO '" .. p("copy") .. "'")
      assert.is_nil(ok)
      assert.matches("output file already exists", tostring(err), 1, true)
      assert(src:exec("VACUUM INTO '" .. p("copy2") .. "'"))
      assert.are.equal('[\n  // one\n  {"a": 1}\n]\n', read(p("copy2/t.json")))
      local copy = assert(flatql.open(p("copy"), opts))
      assert.are.same({ "v" }, all(copy, "SELECT x FROM s"))
      assert.are.same({ "sx" }, all(copy, "SELECT name FROM flatql.indexes WHERE origin = 'c'"))
      assert.are.same({ "main|s" }, all(copy, "SELECT schema, name FROM flatql.tables"))
    end)

    it("copies a database of one file to a file, its metadata beside it", function()
      write(p("one.json"), '[{"a": 1}]')
      local db = assert(flatql.open(p("one.json"), opts))
      assert(db:exec("CREATE TABLE one (a INTEGER)"))
      assert(db:exec("VACUUM INTO '" .. p("two.json") .. "'"))
      assert.are.equal('[\n  {"a": 1}\n]\n', read(p("two.json")))
      assert.is_not_nil(read(p(".two.json.flatql/columns.json")))
    end)

    it("refuses on a read-only handle, but copies", function()
      write(p("t.json"), '[{"a": 1}]')
      local ro = assert(flatql.open(dir, { fs = backend, readonly = true }))
      local ok, err = ro:exec("VACUUM")
      assert.is_nil(ok)
      assert.matches("attempt to write a readonly database", tostring(err), 1, true)
      assert.are.equal('[{"a": 1}]', read(p("t.json")))
      if backend ~= "stdlib" then
        assert(ro:exec("VACUUM INTO '" .. p("copy") .. "'"))
        assert.are.equal('[\n  {"a": 1}\n]\n', read(p("copy/t.json")))
      end
    end)
  end)
end
