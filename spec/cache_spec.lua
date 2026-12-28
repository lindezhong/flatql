-- The cache (design 14.6): cache_size (an open option, PRAGMA [db.]cache_size) keeps the
-- tables held in memory within an estimate of their bytes, the least recently used first
-- losing their CST, then their rows; what a transaction read or wrote stays.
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

local function one(db, sql)
  local row = db:rows(sql)()
  return row and row[1]
end

-- Ten tables of 500 rows (each about 20 KB), JSON and YAML with a comment.
local function tables(dir)
  for t = 1, 10 do
    local rows = {}
    if t % 2 == 0 then
      for i = 1, 500 do
        rows[i] = ("- id: %d # row %d\n  v: value %d of %d"):format(i, i, i, t)
      end
      write(
        ("%s/t%d.yaml"):format(dir, t),
        "# table " .. t .. "\n" .. table.concat(rows, "\n") .. "\n"
      )
    else
      for i = 1, 500 do
        rows[i] = ('{"id": %d, "v": "value %d of %d"}'):format(i, i, t)
      end
      write(("%s/t%d.json"):format(dir, t), "[\n  " .. table.concat(rows, ",\n  ") .. "\n]\n")
    end
  end
end

local function file(dir, t)
  return ("%s/t%d.%s"):format(dir, t, t % 2 == 0 and "yaml" or "json")
end

-- Read every table round times and write some: the files written, and the cache.
local function work(dir, opts)
  tables(dir)
  local db = assert(flatql.open(dir, opts))
  for round = 1, 3 do
    for t = 1, 10 do
      assert.are.equal(500, one(db, "SELECT count(*) FROM t" .. t))
      if t % 3 == 0 then
        assert(db:exec(("UPDATE t%d SET v = 'changed %d' WHERE id = %d"):format(t, round, round)))
      end
    end
  end
  local files = {}
  for t = 1, 10 do
    files[t] = read(file(dir, t))
  end
  return files, db:cache_stats(), db
end

describe("cache_size", function()
  it("keeps the tables within it, the results and the files as without it", function()
    local a, b = helpers.tmpdir(), helpers.tmpdir()
    local want, all = work(a, {})
    local got, small, db = work(b, { cache_size = 400 })
    assert.are.same(want, got)
    assert.are.equal(0, all.evicted)
    assert.are.equal(10, all.tables)
    assert.is_true(small.evicted > 0)
    assert.is_true(small.evicted_cst > 0) -- the written tables lost their CST first
    assert.is_true(small.bytes <= 400 * 1024)
    assert.is_true(small.tables < 10)
    -- A YAML file written after its CST went keeps its comments.
    assert.matches("# table 6\n%- id: 1 # row 1\n  v: changed 1\n", got[6])
    db:close()
    helpers.rmdir(a)
    helpers.rmdir(b)
  end)

  it("lets go of nothing a transaction read: its snapshot stays", function()
    local dir = helpers.tmpdir()
    tables(dir)
    local db = assert(flatql.open(dir, { cache_size = 100, isolation_level = "repeatable_read" }))
    local other = assert(flatql.open(dir))
    db:transaction(function()
      assert.are.equal("value 1 of 1", one(db, "SELECT v FROM t1 WHERE id = 1"))
      assert(other:exec("UPDATE t1 SET v = 'other' WHERE id = 1"))
      for t = 2, 10 do
        one(db, "SELECT count(*) FROM t" .. t)
      end
      assert.are.equal(10, db:cache_stats().tables)
      assert.are.equal("value 1 of 1", one(db, "SELECT v FROM t1 WHERE id = 1"))
    end)
    assert.is_true(db:cache_stats().bytes <= 100 * 1024)
    assert.are.equal("other", one(db, "SELECT v FROM t1 WHERE id = 1"))
    db:close()
    other:close()
    helpers.rmdir(dir)
  end)

  it("lets go of a workbook's sheets, and writes them after", function()
    local dir = helpers.tmpdir()
    local options = {
      cache_size = 60,
      mkdir = function(p)
        helpers.mkdir(p)
        return true
      end,
    }
    local db = assert(flatql.open(dir, options))
    assert(db:exec("CREATE DATABASE s USING xlsx"))
    for t = 1, 4 do
      assert(db:exec(("CREATE TABLE s.t%d (id INTEGER PRIMARY KEY, v TEXT)"):format(t)))
      db:transaction(function()
        for i = 1, 100 do
          assert(db:exec(("INSERT INTO s.t%d VALUES (?, ?)"):format(t), { i, "v" .. i }))
        end
      end)
    end
    for t = 1, 4 do
      assert(db:exec(("UPDATE s.t%d SET v = 'new' WHERE id = %d"):format(t, t)))
      assert(db:exec(("DELETE FROM s.t%d WHERE id = 50"):format(t)))
    end
    local stats = db:cache_stats()
    assert.is_true(stats.evicted > 0)
    assert.is_true(stats.bytes <= 60 * 1024)
    db:close()
    db = assert(flatql.open(dir))
    for t = 1, 4 do
      assert.are.equal(99, one(db, "SELECT count(*) FROM s.t" .. t))
      assert.are.equal(t, one(db, "SELECT id FROM s.t" .. t .. " WHERE v = 'new'"))
    end
    db:close()
    helpers.rmdir(dir)
  end)

  it("drops a table it let go: its file is still the table's", function()
    local dir = helpers.tmpdir()
    local db = assert(flatql.open(dir, { cache_size = 1 }))
    assert(db:exec("CREATE DATABASE sales; CREATE TABLE sales.orders (id, amount)"))
    assert(db:exec("INSERT INTO sales.orders VALUES (1, ?)", { ("x"):rep(2000) }))
    assert(db:exec("CREATE TABLE t (a)"))
    assert(db:exec("INSERT INTO t VALUES (?)", { ("y"):rep(2000) })) -- each over 1 KiB
    assert.are.equal(0, db:cache_stats().tables)
    assert(db:exec("DROP DATABASE sales"))
    assert.is_nil(io.open(dir .. "/sales/orders.json", "rb"))
    db:close()
    helpers.rmdir(dir)
  end)

  it("is PRAGMA [db.]cache_size: KiB, a negative one its absolute value, 0 no limit", function()
    local dir, sub = helpers.tmpdir(), helpers.tmpdir()
    tables(dir)
    local db = assert(flatql.open(dir))
    assert.are.equal(0, one(db, "PRAGMA cache_size"))
    for t = 1, 10 do
      one(db, "SELECT count(*) FROM t" .. t)
    end
    assert.are.equal(10, db:cache_stats().tables)
    assert.are.equal(-1, -one(db, "PRAGMA cache_size = -1"))
    assert.are.equal(1, one(db, "PRAGMA main.cache_size"))
    assert.are.equal(0, db:cache_stats().tables) -- PRAGMA shrinks now
    assert.are.equal(500, one(db, "SELECT count(*) FROM t1")) -- read again
    local ok, err = db:exec("PRAGMA cache_size = 'lots'")
    assert.is_nil(ok)
    ---@cast err flatql.Error
    assert.are.equal("cache_size takes a number of KiB (0: no limit)", err.message)
    assert(db:exec("PRAGMA cache_size = 0"))
    assert(db:exec("ATTACH '" .. sub .. "' AS s"))
    assert.are.equal(0, one(db, "PRAGMA s.cache_size"))
    assert(db:exec("PRAGMA s.cache_size = 64"))
    assert.are.equal(64, one(db, "PRAGMA s.cache_size"))
    assert.are.equal(64, db:cache_stats("s").kib)
    assert.are.equal(0, one(db, "PRAGMA cache_size"))
    db:close()
    helpers.rmdir(dir)
    helpers.rmdir(sub)
  end)
end)
