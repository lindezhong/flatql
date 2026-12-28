-- Rows in temporary files (spill.lua): each kind of value read back as it was, the sorter beside
-- sort.sort, large results, and what happens to the files.
local flatql = require("flatql")
local helpers = require("spec.helpers")
local spill = require("flatql.spill")
local T = require("flatql.types")
local mtype = rawget(math, "type")
local fs = require("flatql.fs")

-- An account of so many bytes, with the file system's temporary files counted.
local function account(limit)
  local made = { open = 0, closed = 0, bytes = 0 }
  local backend = fs.open()
  local session = {
    dbs = {
      work_mem = limit,
      fs = {
        tempfile = function()
          local f = assert(backend.tempfile())
          made.open = made.open + 1
          return {
            append = function(s)
              made.bytes = made.bytes + #s
              return f.append(s)
            end,
            read = f.read,
            close = function()
              made.closed = made.closed + 1
              return f.close()
            end,
          }
        end,
      },
    },
  }
  return assert(spill.account(session)), made
end

local function text(v)
  if type(v) ~= "table" then
    local kind = mtype and mtype(v) or type(v)
    if type(v) == "number" then
      return kind .. " " .. ("%.17g"):format(v) .. (v == 0 and 1 / v < 0 and " minus" or "")
    end
    return kind .. " " .. tostring(v)
  elseif v == T.NULL then
    return "NULL"
  end
  local out = {}
  for k, x in pairs(v) do
    if not (T.is_json(v) and k == "tree") then
      out[#out + 1] = text(k) .. "=" .. text(x)
    end
  end
  table.sort(out)
  local boxed = getmetatable(v) ~= nil
  return (boxed and T.typeof(v) or "digits") .. " {" .. table.concat(out, ", ") .. "}"
end

-- xorshift, the same on every Lua
local seed = 7
local function random(n)
  seed = (seed * 16807) % 2147483647
  return seed % n + 1
end

describe("a temporary file", function()
  it("gives each kind of value back as it was", function()
    local db = assert(flatql.open(":memory:"))
    ---@type any[]
    local values = { T.NULL, true, false, "", "a;b\n", "\0\255 s3;", ("x"):rep(70000) }
    for _, n in ipairs({ 0, 1, -1, 42, 123456789012345, 2 ^ 53 - 1, -(2 ^ 53 - 1) }) do
      values[#values + 1] = n
      values[#values + 1] = T.real(n)
    end
    for _, n in ipairs({ -0.0, 0.1, 1 / 3, 1e300, 5e-324, 2 ^ 60, math.huge, -math.huge }) do
      values[#values + 1] = n
      values[#values + 1] = T.real(n)
    end
    for _, sql in ipairs({
      "x'00ff3b'",
      "1.50",
      "CAST('-123456789012345678901234567890.1234567890' AS DECIMAL)",
      "CAST('1.50' AS DECFLOAT(16))",
      "CAST('12345678901234567890123456789012.34' AS DECFLOAT(34))",
      "DATE '2024-02-29'",
      "TIME '23:59:59.123456'",
      "TIMESTAMP '1999-12-31 00:00:00'",
      "TIMESTAMPTZ '2024-01-01 12:00:00+05:30'",
      "INTERVAL '1' YEAR",
      "INTERVAL '-3 04:05:06.7' DAY TO SECOND",
      'json(\'{"a": [1, null, "x"]}\')',
    }) do
      local s = require("flatql.parser").parse("SELECT " .. sql)[1]
      local res = require("flatql.executor").run(db, s, function()
        return T.NULL
      end)
      values[#values + 1] = res.rows[1][1]
    end
    local mem, made = account(1)
    local list = spill.list(mem, #values)
    list.add(values)
    list.add(values)
    local rows, more = list.done()
    assert(more)
    assert.is_nil(rows)
    for _ = 1, 2 do
      local row = assert(more())
      for i, v in ipairs(values) do
        assert.are.equal(text(v), text(row[i]))
        assert.are.equal(getmetatable(v), getmetatable(row[i]))
      end
    end
    assert.is_nil(more())
    assert.is_nil(more())
    assert.are.same({ 1, 1 }, { made.open, made.closed })
    local out = {}
    spill.put(out, 0, 0 / 0)
    local nan = spill.get(table.concat(out), 1)
    assert.is_true(nan ~= nan)
  end)

  it("gives rows back whose kinds change from one to the next", function()
    local some = { 1, 2.5, "x", T.NULL, true, "", T.real(3), -0.0, 2 ^ 53, 7 }
    local mem = account(1)
    local list, rows = spill.list(mem, 3), {}
    for i = 1, 4000 do
      -- (a column's kind stays for a while, or not)
      local function pick(k)
        return some[(i % 50 < 25 and k or random(#some))]
      end
      rows[i] = { pick(1), pick(10), pick(3) }
      list.add(rows[i])
    end
    local _, more = list.done()
    for i = 1, #rows do
      local row = assert(assert(more)())
      for k = 1, 3 do
        if text(rows[i][k]) ~= text(row[k]) then
          error(("row %d, %d: %s, not %s"):format(i, k, text(row[k]), text(rows[i][k])))
        end
      end
    end
    assert.is_nil(assert(more)())
  end)

  it("sorts as sort.sort, whatever fits in memory", function()
    local function cmp(a, b)
      return a[1] - b[1]
    end
    for _, n in ipairs({ 0, 1, 2, 7, 100, 3000 }) do
      for _, limit in ipairs({ 1, 500, 3000, 20000, 1e9 }) do
        for _, best in ipairs({ -1, 0, 1, 5, 150, 5000 }) do
          local mem, made = account(limit)
          local list = {}
          local sorter = spill.sorter(mem, 2, cmp, best >= 0 and best or nil)
          for i = 1, n do
            local k = random(n < 100 and 3 or 40)
            list[i] = { k, "r" .. i }
            sorter.add({ k, "r" .. i })
          end
          spill.sort(list, cmp)
          local i = 0
          local want = best >= 0 and math.min(best, n) or n
          for row in sorter.rows() do
            i = i + 1
            if i > want then
              break
            end
            if list[i][2] ~= row[2] then
              error(("n %d, limit %d, best %d: row %d"):format(n, limit, best, i))
            end
          end
          assert.is_true(i >= want)
          spill.close(mem)
          assert.are.equal(made.open, made.closed)
          assert.are.equal(limit == 1 and n > 0 and best ~= 0, made.open > 0 and limit == 1)
        end
      end
    end
  end)
end)

describe("work_mem", function()
  local function all(db, sql)
    local out = {}
    for row in db:rows(sql) do
      local vals = {}
      for i = 1, #row do
        local v = row[i]
        local list = type(v) == "table" and v[1] ~= nil
        vals[i] = list and "[" .. table.concat(v, " ") .. "]" or tostring(v)
      end
      out[#out + 1] = table.concat(vals, ",")
    end
    return table.concat(out, ";")
  end

  -- A file system whose temporary files are counted and may fail.
  local function counted(opts)
    local backend = fs.open()
    local made = { open = 0, closed = 0 }
    local own = setmetatable({}, { __index = backend })
    own.tempfile = function()
      if opts.none then
        return nil, "no directory"
      end
      local f = assert(backend.tempfile())
      made.open = made.open + 1
      local appended = 0
      return {
        append = function(s)
          appended = appended + 1
          if opts.full and appended > opts.full then
            return nil, "No space left on device"
          end
          return f.append(s)
        end,
        read = function(from, n)
          return f.read(from, opts.short and n - 1 or n)
        end,
        close = function()
          made.closed = made.closed + 1
          return f.close()
        end,
      }
    end
    return own, made
  end

  local ROWS = [[CREATE TABLE t (id INTEGER, k INTEGER, s TEXT);
    INSERT INTO t SELECT value, value * 7919 % 101, 'text ' || value FROM generate_series(1, 5000)]]

  local QUERIES = {
    "SELECT * FROM t",
    "SELECT id, s FROM t ORDER BY k",
    "SELECT s FROM t ORDER BY k DESC, id % 7, s",
    "SELECT id FROM t ORDER BY k LIMIT 700 OFFSET 900",
    "SELECT id FROM t ORDER BY k FETCH FIRST 60 ROWS WITH TIES",
    "SELECT id FROM t UNION ALL SELECT k FROM t ORDER BY 1 DESC LIMIT 5000",
    "SELECT count(*), sum(id) FROM (SELECT id FROM t ORDER BY k, id LIMIT -1 OFFSET 10)",
    "SELECT id, (SELECT count(*) FROM (SELECT id FROM t ORDER BY k LIMIT 9)) FROM t WHERE id < 5",
    "SELECT DISTINCT k FROM t ORDER BY k % 10, k",
    "SELECT id, count(*), max(s) FROM t GROUP BY id",
    "SELECT id % 1700, s, min(k), string_agg(id, '+' ORDER BY k DESC) FROM t GROUP BY 1",
    "SELECT id % 1700, s, count(*) FROM t GROUP BY 1",
    "SELECT id % 1700, s, max(k) FILTER (WHERE k > 1000) FROM t GROUP BY 1",
    "SELECT nullif(id % 900, 7) AS g, sum(k), count(DISTINCT k), id FROM t GROUP BY g ORDER BY 2, 1",
    "SELECT k, id % 13, count(*), grouping(k) FROM t GROUP BY ROLLUP (k, id % 13)",
    "SELECT count(DISTINCT id), sum(DISTINCT k / 7.0), count(DISTINCT s), min(DISTINCT k) FROM t",
    "SELECT group_concat(DISTINCT s) FROM t WHERE k <> 5",
    "SELECT group_concat(DISTINCT s ORDER BY k, id) FILTER (WHERE id % 3 = 0), count(k) FROM t",
    "SELECT id % 3, count(DISTINCT id), group_concat(DISTINCT id % 900), sum(k) FROM t GROUP BY 1",
    "SELECT id % 1200 AS g, count(DISTINCT s), group_concat(DISTINCT id) FROM t GROUP BY g",
    "SELECT k % 2, id % 3, count(DISTINCT s) FROM t GROUP BY CUBE (k % 2, id % 3)",
    "SELECT DISTINCT id % 1900, s LIKE '%7' FROM t",
    "SELECT DISTINCT id % 1900 AS v FROM t ORDER BY v % 10 LIMIT 1500 OFFSET 7",
    "SELECT count(*), sum(v) FROM (SELECT DISTINCT id % 1900 AS v FROM t LIMIT 1800)",
    "SELECT id FROM t WHERE id < 3000 UNION SELECT id * 2 FROM t",
    "SELECT id % 900 FROM t INTERSECT SELECT id * 2 FROM t ORDER BY 1 DESC",
    "SELECT id, s FROM t EXCEPT SELECT id * 3, 'text ' || id * 3 FROM t LIMIT 2000",
    "SELECT id % 900 FROM t INTERSECT ALL SELECT id % 1300 FROM t",
    "SELECT id % 900 FROM t EXCEPT ALL SELECT id % 1300 FROM t WHERE id > 1000",
    "SELECT id FROM t UNION ALL SELECT k FROM t UNION SELECT -id FROM t EXCEPT SELECT 5",
    "SELECT s, count(*) FROM t GROUP BY s HAVING max(id) % 3 = 0 LIMIT 900 OFFSET 20",
  }

  it("changes no result and no order", function()
    local dbs, made = {}, nil
    for i, limit in ipairs({ 0, 1, 40 }) do
      local own, m = counted({})
      dbs[i] = assert(flatql.open(":memory:", { fs = own, work_mem = limit }))
      assert(dbs[i]:exec(ROWS))
      made = i == 2 and m or made
    end
    for _, sql in ipairs(QUERIES) do
      local want = all(dbs[1], sql)
      assert.are.equal(want, all(dbs[2], sql))
      assert.are.equal(want, all(dbs[3], sql))
    end
    assert.is_true(made.open >= #QUERIES)
    assert.are.equal(made.open, made.closed)
  end)

  it("finds the same equal rows whichever is the first without room", function()
    local dbs = {}
    for i = 1, 2 do
      dbs[i] = assert(flatql.open(":memory:"))
      assert(dbs[i]:exec([[CREATE TABLE g (id INTEGER, a TEXT COLLATE NOCASE, b REAL);
        CREATE TABLE n (id INTEGER, v);
        INSERT INTO n SELECT value, CASE value % 5 WHEN 0 THEN 9007199254740993
          WHEN 1 THEN CAST(9007199254740992 AS REAL) WHEN 2 THEN 9007199254740992 WHEN 3 THEN 0.1
          ELSE CAST(0.1 AS REAL) END FROM generate_series(1, 60);
        INSERT INTO g SELECT value, CASE WHEN value % 11 = 0 THEN NULL WHEN value % 2 = 0 THEN 'K'
          ELSE 'k' END || (value * 7 % 23), value % 3 / 2.0 FROM generate_series(1, 120)]]))
    end
    assert(dbs[1]:exec("PRAGMA work_mem = 0"))
    for _, sql in ipairs({
      "SELECT a, b, count(*), min(id), group_concat(id) FROM g GROUP BY a, b",
      "SELECT 1, count(*), sum(id) FROM g GROUP BY b * 0",
      -- (a REAL compares equal to decimals that differ from each other)
      "SELECT v, count(*), min(id) FROM n GROUP BY v",
      "SELECT -v, count(*), min(id) FROM n GROUP BY v * -1, id % 2",
      "SELECT DISTINCT v FROM n",
      "SELECT v FROM n WHERE id % 2 = 0 UNION SELECT v FROM n WHERE id % 2 = 1",
      -- ('K1' and 'k1' are equal: which of them stays)
      "SELECT DISTINCT a, b FROM g",
      "SELECT a FROM g WHERE id < 70 UNION SELECT a FROM g WHERE id > 40",
      "SELECT a FROM g WHERE id < 10 UNION SELECT a FROM g WHERE id > 30",
      "SELECT a FROM g WHERE id < 70 INTERSECT SELECT a FROM g WHERE id > 60",
      "SELECT a FROM g WHERE id < 90 EXCEPT SELECT a FROM g WHERE id > 105",
      "SELECT a FROM g WHERE id < 90 INTERSECT ALL SELECT a FROM g WHERE id > 60",
      "SELECT a FROM g WHERE id < 90 EXCEPT ALL SELECT a FROM g WHERE id > 60",
      "SELECT a, count(*) FROM g GROUP BY GROUPING SETS ((a), (), (a, b))",
      "SELECT count(DISTINCT v), count(DISTINCT -v) FROM n",
      "SELECT group_concat(DISTINCT a), group_concat(DISTINCT a ORDER BY id DESC) FROM g",
      "SELECT b, group_concat(DISTINCT a), count(DISTINCT a) FROM g GROUP BY b",
      "SELECT a, count(DISTINCT id % 7), min(DISTINCT b), id FROM g GROUP BY a",
    }) do
      local want = all(dbs[1], sql)
      for _, kib in ipairs({ 1, 2, 3, 4, 5, 6, 7, 9, 12, 16, 22, 30 }) do
        assert(dbs[2]:exec("PRAGMA work_mem = " .. kib))
        assert.are.equal(want, all(dbs[2], sql))
      end
    end
  end)

  it("is a setting: 16 MB, an option, a PRAGMA in KiB", function()
    local db = assert(flatql.open(":memory:"))
    local default = require("flatql.databases").WORK_MEM
    assert.are.equal(tostring(default), all(db, "PRAGMA work_mem"))
    assert(db:exec("PRAGMA work_mem = -100"))
    assert.are.equal("100", all(db, "SELECT * FROM pragma_work_mem"))
    local message = "work_mem takes a number of KiB (0: no limit)"
    local ok, err = db:exec("PRAGMA work_mem = 'much'")
    assert.is_nil(ok)
    assert.are.equal(message, assert(err).message)
    db = assert(flatql.open(":memory:", { work_mem = 0 }))
    assert.are.equal("0", all(db, "PRAGMA work_mem"))
    local none, why = flatql.open(":memory:", { work_mem = {} })
    assert.is_nil(none)
    assert.are.equal(message, assert(why).message)
  end)

  it("keeps the rows in memory when no temporary file can be made", function()
    for _, own in ipairs({
      (counted({ none = true })),
      setmetatable({ tempfile = false }, { __index = fs.open() }),
    }) do
      local db = assert(flatql.open(":memory:", { fs = own, work_mem = 1 }))
      local plain = assert(flatql.open(":memory:", { work_mem = 0 }))
      assert(db:exec(ROWS))
      assert(plain:exec(ROWS))
      for i = 1, #QUERIES, 3 do
        assert.are.equal(all(plain, QUERIES[i]), all(db, QUERIES[i]))
      end
    end
  end)

  it("keeps in memory what cannot be written, in its place", function()
    local db = assert(flatql.open(":memory:", { work_mem = 1 }))
    local plain = assert(flatql.open(":memory:", { work_mem = 0 }))
    for _, d in ipairs({ db, plain }) do
      assert(d:exec("CREATE TABLE a (id INTEGER, k INTEGER, v INTEGER ARRAY)"))
      assert(
        d:exec(
          "INSERT INTO a SELECT value, value % 5, CASE WHEN value % 400 = 399 "
            .. "THEN ARRAY[value, 1] END FROM generate_series(1, 1000)"
        )
      )
    end
    for _, sql in ipairs({
      "SELECT * FROM a",
      "SELECT * FROM a ORDER BY k",
      "SELECT v, id FROM a ORDER BY k DESC LIMIT 500",
      "SELECT DISTINCT id % 700, v FROM a",
      "SELECT id, v FROM a UNION SELECT id + 500, v FROM a",
      "SELECT id, v, count(*) FROM a GROUP BY id",
      "SELECT v, k, count(*) FROM a GROUP BY v, k",
      "SELECT id % 700, v, sum(k) FROM a WHERE id <> 1 GROUP BY 1",
    }) do
      assert.are.equal(all(plain, sql), all(db, sql))
    end
  end)

  it("fails the statement when the disk is full, and closes the files", function()
    for _, sql in ipairs({ QUERIES[1], QUERIES[3], QUERIES[10] }) do
      for full = 0, 1 do
        local own, made = counted({ full = full })
        local db = assert(flatql.open(":memory:", { fs = own, work_mem = 1 }))
        assert(db:exec(ROWS))
        local ok, err = pcall(all, db, sql) ---@type boolean, any
        assert.is_false(ok)
        assert.are.equal("IOERR", err.code)
        assert.are.equal("temporary file: No space left on device", err.message)
        assert.are.equal(made.open, made.closed)
        assert.are.equal("5000", all(db, "SELECT count(*) FROM t"))
      end
    end
  end)

  it("fails when the file does not give back what was written", function()
    local db = assert(flatql.open(":memory:", { fs = (counted({ short = true })), work_mem = 1 }))
    assert(db:exec(ROWS))
    for _, sql in ipairs({ QUERIES[1], QUERIES[3], QUERIES[10] }) do
      local ok, err = pcall(all, db, sql) ---@type boolean, any
      assert.is_false(ok)
      assert.are.equal("IOERR", err.code)
      assert.are.equal("temporary file: it is shorter than what was written", err.message)
    end
  end)

  it("gives a result as it was, whatever is written while it is read", function()
    local db = assert(flatql.open(":memory:", { work_mem = 1 }))
    assert(db:exec(ROWS))
    local n = 0
    for row in db:rows("SELECT id, s FROM t") do
      n = n + 1
      assert(row.id == n and row.s == "text " .. n)
      if n == 2 then
        assert(db:exec("DELETE FROM t"))
      end
    end
    assert.are.equal(5000, n)
    -- a result left half read, and two at a time
    assert(db:exec("INSERT INTO t SELECT value, value, 'x' FROM generate_series(1, 3000)"))
    local a, b =
      db:rows("SELECT id FROM t ORDER BY id"), db:rows("SELECT id FROM t ORDER BY id DESC")
    for i = 1, 10 do
      assert.are.equal(3001, a()[1] + b()[1])
      assert.is_true(i > 0)
    end
  end)

  it("gives lists to what a statement runs in turn", function()
    local dbs = {}
    for i = 1, 2 do
      dbs[i] = assert(flatql.open(":memory:", { work_mem = i - 1 }))
      assert(dbs[i]:exec(ROWS))
      assert(dbs[i]:exec([[CREATE FUNCTION f(n INTEGER) RETURNS INTEGER
          RETURN (SELECT sum(id) FROM (SELECT id FROM t ORDER BY k LIMIT n));
        CREATE FUNCTION g() RETURNS TABLE (i INTEGER, s TEXT)
          RETURN TABLE (SELECT id, s FROM t ORDER BY k)]]))
    end
    for _, sql in ipairs({
      "SELECT id, f(4000) FROM t WHERE id < 900",
      "SELECT * FROM TABLE(g()) AS x",
      "SELECT f(id), (SELECT count(*) FROM TABLE(g()) AS x) FROM t WHERE id < 4",
    }) do
      assert.are.equal(all(dbs[1], sql), all(dbs[2], sql))
    end
  end)

  it("shows a TIMESTAMPTZ in the zone the statement ran in", function()
    local db = assert(flatql.open(":memory:", { work_mem = 1 }))
    assert(db:exec("SET TIME ZONE '+02:00'"))
    local rows =
      db:rows("SELECT TIMESTAMPTZ '2024-01-01 00:00:00+00', value FROM generate_series(1, 500)")
    assert(db:exec("SET TIME ZONE '-05:00'"))
    local n = 0
    for row in rows do
      n = n + 1
      assert.are.equal("2023-12-31 22:00:00-02", tostring(row[1])) -- (POSIX's sign)
    end
    assert.are.equal(500, n)
  end)

  if fs.available("ffi") and package.config:sub(1, 1) == "/" then
    it("takes FLATQL_TMPDIR, then TMPDIR, then /tmp, and leaves nothing there", function()
      local dir = helpers.tmpdir()
      helpers.mkdir(dir .. "/a")
      helpers.mkdir(dir .. "/b")
      -- (the kernel's name of the open file, removed)
      local script = dir .. "/where.lua"
      local f = assert(io.open(script, "wb"))
      f:write(
        ("package.path = %q\n"):format(package.path),
        [[
        -- (its open files that are removed; some may be of the process that started it)
        local function files()
          local p = assert(io.popen("ls -l /proc/$PPID/fd 2>/dev/null"))
          local dirs = {}
          for dir, name in p:read("*a"):gmatch("%-> (%S*)/(flatql%-%S+) %(deleted%)") do
            dirs[name] = dir
          end
          p:close()
          return dirs
        end
        local before = files()
        local f = assert(require("flatql.fs").open({ fs = "ffi" }).tempfile())
        assert(f.append("0123456789"))
        assert(f.read(3, 4) == "3456")
        for name, dir in pairs(files()) do
          if not before[name] then
            io.write(dir)
          end
        end
      ]]
      )
      f:close()
      local exe = helpers.interpreter()
      local function where(env)
        local p =
          assert(io.popen(("env -u FLATQL_TMPDIR -u TMPDIR %s %s %s"):format(env, exe, script)))
        local out = p:read("*a")
        p:close()
        return out
      end
      local both = ("FLATQL_TMPDIR=%s/a TMPDIR=%s/b"):format(dir, dir)
      assert.are.equal(dir .. "/a", where(both))
      assert.are.equal(dir .. "/b", where("TMPDIR=" .. dir .. "/b"))
      assert.are.equal(dir .. "/b", where(("FLATQL_TMPDIR=%s/none TMPDIR=%s/b"):format(dir, dir)))
      assert.are.equal("/tmp", where(""))
      helpers.rmdir(dir)
    end)
  end
end)
