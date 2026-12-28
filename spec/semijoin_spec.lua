-- x IN (SELECT ...) whose values have no room in work_mem (semijoin.lua): the rows, their order and
-- the errors are those of the set in memory.
local flatql = require("flatql")
local fs = require("flatql.fs")
local semijoin = require("flatql.semijoin")

describe("an IN whose values go to a file", function()
  local ROWS = [[CREATE TABLE t (id INTEGER, v INTEGER, s TEXT COLLATE NOCASE, x, d DATE);
    CREATE TABLE u (id INTEGER, v INTEGER, s TEXT, x, d DATE, a INTEGER ARRAY);
    INSERT INTO t SELECT value, CASE WHEN value % 11 = 0 THEN NULL ELSE value * 7 % 401 END,
      CASE WHEN value % 2 = 0 THEN 'K' ELSE 'k' END || value * 3 % 307,
      CASE value % 3 WHEN 0 THEN value % 90 WHEN 1 THEN value % 90 / 1.0
        ELSE '2024-01-' || (10 + value % 20) END,
      DATE '2024-01-01' + value % 40 FROM generate_series(1, 700);
    INSERT INTO u SELECT value, value * 5 % 503, 'k' || value * 2 % 307,
      CASE WHEN value % 2 = 0 THEN value % 70 ELSE '' || value % 70 END,
      DATE '2024-01-01' + value % 23, CASE WHEN value % 9 = 0 THEN ARRAY[value] END
      FROM generate_series(1, 600)]]

  local function all(db, sql)
    local out = {}
    for row in db:rows(sql) do
      local vals = {}
      for i = 1, #row do
        vals[i] = tostring(row[i])
      end
      out[#out + 1] = table.concat(vals, ",")
    end
    return table.concat(out, ";")
  end
  local function open(work_mem, own)
    local db = assert(flatql.open(":memory:", { work_mem = work_mem, fs = own }))
    assert(db:exec(ROWS))
    return db
  end

  local new, late = semijoin.new, 0
  setup(function()
    rawset(semijoin, "new", function(o)
      local semi = new(o)
      local stage = semi.stage
      semi.stage = function(...)
        late = late + 1
        return stage(...)
      end
      return semi
    end)
  end)
  teardown(function()
    rawset(semijoin, "new", new)
  end)

  local QUERIES = {
    "SELECT id, v FROM t WHERE v IN (SELECT v FROM u)",
    "SELECT id FROM t WHERE v IN (SELECT CASE WHEN id % 5 > 0 THEN v END FROM u) ORDER BY v, id",
    "SELECT * FROM t WHERE s IN (SELECT s FROM u) AND id % 3 = 0 AND v > 20",
    "SELECT id, x FROM t WHERE x IN (SELECT x FROM u)",
    -- text beside dates
    "SELECT id FROM t WHERE id % 3 = 2 AND x IN (SELECT d FROM u)",
    "SELECT id FROM t WHERE d IN (SELECT CASE WHEN id % 2 = 0 THEN d ELSE '' || d END FROM u)",
    -- (some values are dates, some texts: compared one by one)
    "SELECT id, x FROM t WHERE id % 3 = 2 AND x IN (SELECT CASE WHEN id % 23 < 12 THEN d ELSE '' || d END "
      .. "FROM u)",
    -- several: both on disk
    "SELECT id FROM t WHERE v IN (SELECT v FROM u) AND s IN (SELECT s FROM u) AND id IN (SELECT id FROM u)",
    "SELECT v, count(*), min(id) FROM t WHERE v IN (SELECT v FROM u) GROUP BY v HAVING count(*) > 1",
    "SELECT id, rank() OVER (ORDER BY v) FROM t WHERE v IN (SELECT v FROM u) ORDER BY 1",
    "SELECT min(id) FROM t WHERE id IN (SELECT id + 50 FROM u)",
    "SELECT id FROM (SELECT id, v FROM t) WHERE v IN (SELECT v FROM u) LIMIT 9 OFFSET 4",
    -- an error where the IN is false is none
    "SELECT id FROM t WHERE v IN (SELECT v FROM u WHERE v <> 7) AND 10 / (id - 1) < 5",
    "SELECT id FROM t WHERE 10 / nullif(id - 1, 0) < 5 AND v IN (SELECT v FROM u)",
  }
  -- (not joined by AND, NOT IN, of the outer row, not a column, grouped again: in memory)
  local OTHERS = {
    "SELECT id FROM t WHERE v IN (SELECT v FROM u) OR id = 5",
    "SELECT id FROM t WHERE v NOT IN (SELECT v FROM u WHERE v < 200)",
    "SELECT id, v IN (SELECT v FROM u) FROM t",
    "SELECT id FROM t WHERE v IN (SELECT v FROM u WHERE u.id > t.id)",
    "SELECT id FROM t WHERE v + 0 IN (SELECT v FROM u)",
    "SELECT id % 2, v % 3, count(*) FROM t WHERE v IN (SELECT v FROM u) GROUP BY CUBE (1, 2)",
    "SELECT t.id FROM t JOIN u ON t.id = u.id WHERE t.v IN (SELECT v FROM u)",
    "SELECT id FROM t WHERE v IN (SELECT v FROM u WHERE id < 0)",
  }

  it("finds the same rows in the same order", function()
    local plain, dbs = open(0), { open(1), open(6) }
    for i, list in ipairs({ QUERIES, OTHERS }) do
      for _, sql in ipairs(list) do
        late = 0
        local want = sql .. " " .. all(plain, sql)
        assert.are.equal(0, late)
        assert.are.equal(want, sql .. " " .. all(dbs[2], sql))
        late = 0
        assert.are.equal(want, sql .. " " .. all(dbs[1], sql))
        assert.are.equal(i == 1, late > 0)
      end
    end
  end)

  it("takes values that change between two runs of a statement", function()
    local db = open(1)
    local stmt = assert(db:prepare("SELECT count(*) FROM t WHERE id IN (SELECT id FROM u)"))
    local function count()
      local n
      for row in stmt:rows() do
        n = row[1]
      end
      return tostring(n)
    end
    assert.are.equal("600", count())
    assert(db:exec("DELETE FROM u WHERE id > 450"))
    assert.are.equal("450", count())
  end)

  it("raises the error of a row whose value is found", function()
    for _, kib in ipairs({ 0, 1 }) do
      local db = open(kib)
      for _, sql in ipairs({
        "SELECT id FROM t WHERE v IN (SELECT v FROM u) AND 1 / (id - 1) < 5",
        "SELECT id FROM t WHERE v IN (SELECT 1 / (id - 599) FROM u)",
        -- (before the IN: an error whatever it says)
        "SELECT id FROM t WHERE 1 / (id - 300) < 5 AND v IN (SELECT v FROM u WHERE v <> 95)",
      }) do
        local ok, err = pcall(all, db, sql) ---@type any, any
        assert.is_false(ok)
        assert.are.equal("division by zero", err.message)
      end
    end
  end)

  it("stays in memory without a file, and fails when the disk is full", function()
    local backend, files, room = fs.open(), 0, 0
    local none = open(1, setmetatable({ tempfile = false }, { __index = backend }))
    for _, sql in ipairs(QUERIES) do
      assert.are.equal(all(open(0), sql), all(none, sql))
    end
    local full = open(
      1,
      setmetatable({
        tempfile = function()
          local f = assert(backend.tempfile())
          files = files + 1
          return {
            append = function(s)
              room = room - 1
              if room < 0 then
                return nil, "No space left on device"
              end
              return f.append(s)
            end,
            read = f.read,
            close = function()
              files = files - 1
              return f.close()
            end,
          }
        end,
      }, { __index = backend })
    )
    for _, writes in ipairs({ 0, 3, 70, 1e9 }) do
      room = writes
      local ok, err = pcall(all, full, QUERIES[1]) ---@type any, any
      assert.are.equal(writes == 1e9, ok)
      assert.is_true(ok or err.code == "IOERR")
      assert.are.equal(0, files)
    end
  end)
end)
