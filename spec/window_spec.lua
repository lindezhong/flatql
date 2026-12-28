-- Window functions (window.lua) beside what spec/sql/window*.test has: how much they read.
local flatql = require("flatql")
local fs = require("flatql.fs")
local window = require("flatql.window")
local windowparts = require("flatql.windowparts")

describe("a window function", function()
  it("reads one row of the frame for last_value, not all of them", function()
    local rows = {}
    for i = 1, 200 do
      rows[i] = { i }
    end
    local none = { fs = {}, terms = {} }
    for _, exclude in ipairs({ false, "current row" }) do
      local reads = 0
      local w = {
        partition = none,
        order = none,
        frame = {
          type = "rows",
          start = { kind = "unbounded" },
          finish = { kind = "unbounded" },
          exclude = exclude or nil,
        },
        offsets = function()
          return {}
        end,
      }
      local value = function(row)
        reads = reads + 1
        return row[1]
      end
      local out = window.compute(
        rows,
        { { window = w, name = "last_value", args = { value } } },
        function() -- (no terms: all rows are equal)
          return function()
            return 0
          end
        end
      )
      assert.are.equal(200, out[rows[1]][1])
      assert.are.equal(exclude and 199 or 200, out[rows[200]][1])
      assert.are.equal(200, reads)
    end
  end)
end)

describe("window functions without room in work_mem", function()
  local ROWS = [[CREATE TABLE t (id INTEGER, g INTEGER, v INTEGER, s TEXT COLLATE NOCASE, b BOOLEAN,
      a INTEGER ARRAY);
    INSERT INTO t SELECT value, value % 4, CASE WHEN value % 9 = 0 THEN NULL ELSE value * 7 % 31 END,
      CASE WHEN value % 2 = 0 THEN 'K' ELSE 'k' END || value % 6, value % 3 = 0,
      CASE WHEN value = 333 THEN ARRAY[1, 2] END FROM generate_series(1, 900)]]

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
  local function open(work_mem, own)
    local db = assert(flatql.open(":memory:", { work_mem = work_mem, fs = own }))
    assert(db:exec(ROWS))
    return db
  end

  -- One partition with all rows, and several.
  local FUNCTIONS = {
    "row_number() OVER (%s ORDER BY v, id), rank() OVER (%s ORDER BY v)",
    "dense_rank() OVER (%s ORDER BY v DESC), percent_rank() OVER (%s ORDER BY v)",
    "cume_dist() OVER (%s ORDER BY v), ntile(7) OVER (%s ORDER BY id), ntile(2000) OVER (%s ORDER BY v)",
    "lag(v) OVER (%s ORDER BY id), lead(b, 3, false) OVER (%s ORDER BY id)",
    "lag(b, 30, false) OVER (%s ORDER BY id), lead(v, 0) OVER (%s ORDER BY id)",
    "lead(id, 40, -id) OVER (%s ORDER BY id), lag(v, -2, id) OVER (%s ORDER BY id), "
      .. "lag(v, NULL, 5) OVER (%s ORDER BY id), lead(id, 5000) OVER (%s ORDER BY id)",
    "lag(id, v) OVER (%s ORDER BY id)",
    "sum(v) OVER (%s ORDER BY v), count(*) OVER (%s), max(s) OVER (%s ORDER BY s, id)",
    "sum(v / 7.0) OVER (%s ORDER BY id ROWS UNBOUNDED PRECEDING)",
    "count(DISTINCT v) OVER (%s ORDER BY id), sum(v) FILTER (WHERE b) OVER (%s ORDER BY v)",
    "first_value(b) OVER (%s ORDER BY v, id), last_value(s) OVER (%s ORDER BY s, id)",
    "last_value(id) OVER (%s ORDER BY v), last_value(id) OVER (%s ORDER BY v, id ROWS BETWEEN "
      .. "UNBOUNDED PRECEDING AND UNBOUNDED FOLLOWING)",
    "group_concat(id) OVER (%s ORDER BY v GROUPS BETWEEN 1 PRECEDING AND CURRENT ROW)",
    "sum(v) OVER (%s ORDER BY id ROWS BETWEEN 3 PRECEDING AND 2 FOLLOWING), "
      .. "row_number() OVER (%s ORDER BY id ROWS BETWEEN 3 PRECEDING AND 2 FOLLOWING)",
    "avg(v / 7.0) OVER (%s ORDER BY id ROWS 40 PRECEDING), max(s) OVER (%s ORDER BY id ROWS 40 PRECEDING)",
    "first_value(id) OVER (%s ORDER BY v, id ROWS BETWEEN 2 FOLLOWING AND 9 FOLLOWING), "
      .. "group_concat(id) OVER (%s ORDER BY v, id ROWS BETWEEN 9 PRECEDING AND 2 PRECEDING)",
    "nth_value(id, 2) OVER (%s ORDER BY id ROWS BETWEEN 1 PRECEDING AND 1 FOLLOWING EXCLUDE CURRENT ROW), "
      .. "last_value(v) IGNORE NULLS OVER (%s ORDER BY id ROWS 3 PRECEDING)",
    "count(*) OVER (%s ORDER BY id ROWS BETWEEN UNBOUNDED PRECEDING AND 3 FOLLOWING)",
    "count(*) OVER (%s ORDER BY v ROWS BETWEEN 5 PRECEDING AND 5 FOLLOWING EXCLUDE GROUP)",
    "sum(id) OVER (%s ORDER BY v RANGE BETWEEN UNBOUNDED PRECEDING AND CURRENT ROW EXCLUDE TIES)",
    "nth_value(id, 3) OVER (%s ORDER BY v), last_value(v) IGNORE NULLS OVER (%s ORDER BY id)",
  }

  local parts, given = windowparts.new, 0
  setup(function()
    rawset(windowparts, "new", function(...)
      given = given + 1
      return parts(...)
    end)
  end)
  teardown(function()
    rawset(windowparts, "new", parts)
  end)

  it("have the same values and order", function()
    local plain, dbs = open(0), { open(1), open(5), open(60) }
    for _, fns in ipairs(FUNCTIONS) do
      for _, by in ipairs({ "", "PARTITION BY g", "PARTITION BY id %% 300" }) do
        local sql = "SELECT id, " .. fns:gsub("%%s", by) .. " FROM t"
        local want = all(plain, sql)
        for _, db in ipairs(dbs) do
          given = 0
          assert.are.equal(want, all(db, sql))
          assert.are.equal(1, given)
        end
      end
    end
  end)

  it("go with the rest of a query", function()
    local plain, db = open(0), open(2)
    for _, sql in ipairs({
      "SELECT id, sum(v) OVER (PARTITION BY g ORDER BY id) AS w FROM t ORDER BY w DESC, id LIMIT 50",
      "SELECT id, rank() OVER (ORDER BY v), sum(id) OVER (PARTITION BY s ORDER BY id) FROM t LIMIT 77",
      "SELECT DISTINCT count(*) OVER (PARTITION BY v) FROM t",
      "SELECT v, count(*), rank() OVER (ORDER BY count(*), v), lag(max(id)) OVER (ORDER BY v) FROM t "
        .. "GROUP BY v",
      "SELECT g, v, sum(count(*)) OVER (PARTITION BY g ORDER BY v) FROM t GROUP BY ROLLUP (g, v)",
      "SELECT sum(r) FROM (SELECT row_number() OVER (ORDER BY v DESC, id) * id AS r FROM t)",
      "SELECT g, (SELECT max(n) FROM (SELECT row_number() OVER (ORDER BY id) + t.g AS n FROM t AS u)) "
        .. "FROM t WHERE id < 4",
      -- (an array cannot be written)
      "SELECT id, a, row_number() OVER (ORDER BY v, id) FROM t",
      "SELECT id, array_agg(id) OVER (PARTITION BY id % 200 ORDER BY id) FROM t",
      "SELECT id, sum(v) OVER () FROM t WHERE id < 0",
    }) do
      assert.are.equal(all(plain, sql), all(db, sql))
    end
    for _, sql in ipairs({
      "SELECT ntile(0) OVER (ORDER BY id) FROM t",
      "SELECT sum(v) OVER (ORDER BY id ROWS -1 PRECEDING) FROM t",
    }) do
      local _, why = pcall(all, plain, sql) ---@type any, any
      local ok, err = pcall(all, db, sql) ---@type any, any
      assert.is_false(ok)
      assert.are.equal(why.message, err.message)
    end
  end)

  it("stay in memory when no file can be made, and fail when the disk is full", function()
    local backend, room, files = fs.open(), 0, 0
    local none = open(1, setmetatable({ tempfile = false }, { __index = backend }))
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
    local sql = "SELECT id, lag(v) OVER (ORDER BY id), sum(v) OVER (PARTITION BY g) FROM t"
    local want = all(open(0), sql)
    assert.are.equal(want, all(none, sql))
    for _, writes in ipairs({ 0, 1, 7, 1e9 }) do
      room = writes
      local ok, err = pcall(all, full, sql) ---@type boolean, any
      assert.are.equal(writes == 1e9, ok)
      assert.are.equal(ok and want or "IOERR", ok and err or err.code)
      assert.are.equal(0, files)
    end
  end)
end)
