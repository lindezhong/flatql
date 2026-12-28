-- Joins of large files whose table has no room in work_mem (partjoin.lua): the rows, and their
-- order, are those of the join in memory.
local flatql = require("flatql")
local helpers = require("spec.helpers")
local partjoin = require("flatql.partjoin")
local fs = require("flatql.fs")

local function text(v)
  if type(v) == "table" and v[1] ~= nil then
    local out = {}
    for i = 1, #v do
      out[i] = text(v[i])
    end
    return "[" .. table.concat(out, " ") .. "]"
  end
  return tostring(v)
end

local function all(db, sql)
  local out = {}
  for row in db:rows(sql) do
    local vals = {}
    for i = 1, #row do
      vals[i] = text(row[i])
    end
    out[#out + 1] = table.concat(vals, ",")
  end
  return table.concat(out, ";")
end

describe("a join's table in parts", function()
  local dir, plain, asked
  local handles = {}

  -- A handle that streams every file; asked counts the times a table went to parts.
  local function open(work_mem, own)
    local db = assert(flatql.open(dir, { stream_size = 1, work_mem = work_mem, fs = own }))
    handles[#handles + 1] = db
    return db
  end

  local new = partjoin.new
  setup(function()
    dir = helpers.tmpdir()
    local db = assert(flatql.open(dir))
    assert(db:exec([[
      CREATE TABLE t (id INTEGER, k INTEGER, s TEXT COLLATE NOCASE, x);
      CREATE TABLE u (id INTEGER, k INTEGER, s TEXT COLLATE NOCASE, x, a INTEGER ARRAY);
      CREATE TABLE v (id INTEGER, k INTEGER, d DATE);
      INSERT INTO t SELECT value, CASE WHEN value % 9 = 0 THEN NULL ELSE value * 7 % 61 END,
        CASE WHEN value % 2 = 0 THEN 'K' ELSE 'k' END || (value * 5 % 37),
        CASE value % 3 WHEN 0 THEN '2024-01-' || (10 + value % 20) WHEN 1 THEN value % 12
          ELSE value % 12 / 1.0 END FROM generate_series(1, 200);
      INSERT INTO u SELECT value, CASE WHEN value % 11 = 0 THEN NULL ELSE value * 3 % 71 END,
        CASE WHEN value % 3 = 0 THEN 'K' ELSE 'k' END || (value * 11 % 41), value % 15,
        CASE WHEN value % 40 = 7 THEN ARRAY[value, 1] END FROM generate_series(1, 150);
      INSERT INTO v SELECT value, value % 50, DATE '2024-01-01' + value % 35
        FROM generate_series(1, 90)]]))
    db:close()
    plain = open(0)
    rawset(partjoin, "new", function(o)
      asked = asked + 1
      return new(o)
    end)
  end)
  before_each(function()
    asked = 0
  end)
  teardown(function()
    rawset(partjoin, "new", new)
    for _, db in ipairs(handles) do
      db:close()
    end
    helpers.rmdir(dir)
  end)

  local QUERIES = {
    "SELECT t.id, u.id FROM t JOIN u ON t.k = u.k",
    "SELECT t.id, u.id, u.s FROM t LEFT JOIN u ON t.s = u.s AND u.id < 100",
    "SELECT t.id, u.id, t.s FROM t RIGHT JOIN u ON t.k = u.k AND t.id > 50",
    "SELECT t.id, u.id FROM t FULL JOIN u ON t.k = u.k AND t.id % 3 <> u.id % 2",
    "SELECT t.id, u.id FROM t JOIN u ON t.k = u.k AND t.s = u.s",
    "SELECT t.id, u.id FROM t JOIN u ON t.k * 1099511627776 = u.k * 1099511627776",
    -- 1, 1.0 and '1'; text that is a date beside dates
    "SELECT t.id, u.id FROM t JOIN u ON t.x = u.x",
    "SELECT t.id, v.id FROM t FULL JOIN v ON t.x = v.d WHERE t.id % 3 = 0 OR t.id IS NULL",
    "SELECT t.id, v.id FROM t LEFT JOIN v ON t.x || '' = v.d WHERE t.id % 3 = 0",
    -- a key now a date, now text: compared with each row
    "SELECT t.id, v.id FROM t JOIN v ON t.x = CASE WHEN v.id % 2 = 0 THEN v.d ELSE '' || v.d END",
    [[SELECT t.id, v.id FROM t FULL JOIN v ON coalesce(CASE WHEN t.id % 2 = 0 THEN
      DATE '2024-01-01' + t.id % 60 END, t.x) = CASE WHEN v.id % 2 = 0 THEN v.d ELSE '' || v.d END]],
    -- arrays, which cannot be written
    "SELECT t.id, u.id, u.a FROM t LEFT JOIN u ON t.k = u.k",
    "SELECT u.a, t.id, u.id FROM u FULL JOIN t ON t.k = u.k",
    -- three tables, each in parts
    "SELECT t.id, u.id, v.id FROM t JOIN u ON t.k = u.k JOIN v ON u.id = v.k",
    "SELECT t.id, u.id, v.id FROM t FULL JOIN u ON t.k = u.k LEFT JOIN v ON v.k = t.k",
    "SELECT t.id, u.id, v.id FROM t LEFT JOIN u ON t.s = u.s RIGHT JOIN v ON v.k = u.k",
    "SELECT t.id, u.id FROM t JOIN u ON t.k = u.k LIMIT 7 OFFSET 11",
    "SELECT u.s, count(*), min(t.id) FROM t JOIN u ON t.k = u.k GROUP BY u.s",
    "SELECT t.id, (SELECT count(*) FROM u JOIN v ON u.k = v.k WHERE u.id > t.id) FROM t",
  }

  it("gives the same rows in the same order", function()
    for _, kib in ipairs({ 1, 6 }) do
      local db = open(kib)
      for _, sql in ipairs(QUERIES) do
        asked = 0
        assert.are.equal(sql .. all(plain, sql), sql .. all(db, sql))
        assert.is_true(asked > 0 or kib > 1)
      end
    end
  end)

  it("is in memory while there is room, and when no file can be made", function()
    local db = open(1024)
    assert.are.equal(all(plain, QUERIES[1]), all(db, QUERIES[1]))
    db = open(
      1,
      setmetatable({
        tempfile = function()
          return nil, "no directory"
        end,
      }, { __index = fs.open() })
    )
    for i = 1, 4 do
      assert.are.equal(all(plain, QUERIES[i]), all(db, QUERIES[i]))
    end
    assert.are.equal(0, asked)
  end)

  it("fails when the disk is full, and closes every file", function()
    local backend, files, room = fs.open(), 0, 0
    local own = setmetatable({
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
    local db = open(1, own)
    for _, writes in ipairs({ 0, 1, 5, 20, 1e9 }) do
      room = writes
      local ok, err = pcall(all, db, QUERIES[14]) ---@type boolean, any
      if not ok then
        assert.are.equal("IOERR", err.code)
      end
      assert.are.equal(writes == 1e9, ok)
      assert.are.equal(0, files)
    end
    assert.are.equal(all(plain, QUERIES[17]), all(db, QUERIES[17])) -- (stopped by its LIMIT)
    assert.are.equal(0, files)
  end)

  it("puts equal keys in one part, and others in all of them", function()
    local part_of = partjoin.part_of
    assert.are.equal(part_of(7, 13), part_of(7.0, 13))
    for _, key in ipairs({ 0 / 0, math.huge, -math.huge, 2 ^ 53, -2 ^ 60, 0.1, -3, 0, "", "x" }) do
      local p = part_of(key, 13)
      assert.is_true(p >= 1 and p <= 13 and p % 1 == 0)
    end
    for _, key in ipairs({
      function(i)
        return i
      end,
      function(i)
        return i * 64
      end,
      function(i)
        return i * 1099511627776
      end,
      function(i)
        return i / 64
      end,
      function(i)
        return "https://example.org/a/very/long/prefix/of/a/key/" .. i
      end,
    }) do
      local n = {}
      for i = 1, 6400 do
        local p = part_of(key(i), 64)
        n[p] = (n[p] or 0) + 1
      end
      for p = 1, 64 do
        assert.is_true((n[p] or 0) > 20 and n[p] < 400)
      end
    end
  end)
end)
