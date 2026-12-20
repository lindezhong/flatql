-- The indexes in memory (index.lua): after any mix of writes, each ordered index lists every
-- row by its key, ties in the table's order; each hash index finds each key's rows; the
-- maps of the UNIQUE ones hold every key.
local flatql = require("flatql")
local index = require("flatql.index")
local T = require("flatql.types")

local function check(db)
  local _, _, st = db.dbs:find(nil, "t")
  local pos = {}
  for i, row in ipairs(st.rows) do
    pos[row] = i
  end
  for _, ix in ipairs(st.idx) do
    if ix.list then
      local list = index.sorted(st, ix)
      local members = 0
      for _, row in ipairs(st.rows) do
        if index.member(ix, row) then
          members = members + 1
        end
      end
      assert.are.equal(members, #list, ix.name)
      for i = 2, #list do
        local a, b = list[i - 1], list[i]
        local c = 0
        for n = 1, #ix.cols do
          c = T.compare(index.value(ix, n, a), index.value(ix, n, b), ix.cmps[n])
          if ix.desc[n] then
            c = -c
          end
          if c ~= 0 then
            break
          end
        end
        assert(c < 0 or (c == 0 and pos[a] < pos[b]), ix.name .. " at " .. i)
      end
    end
    if ix.buckets then
      local n = 0
      for _, b in pairs(ix.buckets) do
        n = n + #b
      end
      local want = 0
      for _, row in ipairs(st.rows) do
        if index.key(ix, row) then
          want = want + 1
          local found = index.find(st, ix, { index.value(ix, 1, row) })
          local seen = false
          for k, r in ipairs(found) do
            seen = seen or r == row
            if k > 1 then
              assert(pos[found[k - 1]] < pos[r], ix.name .. ": table order")
            end
          end
          assert(seen, ix.name .. ": a row in its bucket")
        end
      end
      assert.are.equal(want, n, ix.name)
    end
    if ix.map then
      local n = 0
      for _, row in pairs(ix.map) do
        assert(pos[row], ix.name .. ": a row of the table")
        n = n + 1
      end
      local want = 0
      for _, row in ipairs(st.rows) do
        if index.key(ix, row) then
          want = want + 1
        end
      end
      assert.are.equal(want, n, ix.name)
    end
  end
end

describe("index", function()
  it("stays in step with the table through every kind of write", function()
    local db = assert(flatql.open(":memory:"))
    assert(db:exec([[
      CREATE TABLE t (id INTEGER PRIMARY KEY, a INTEGER, b TEXT, c UNIQUE);
      CREATE INDEX ta ON t (a);
      CREATE INDEX tba ON t (b COLLATE NOCASE DESC, a);
      CREATE INDEX th ON t USING hash (a);
      CREATE UNIQUE INDEX tu ON t (b, id);
      CREATE INDEX tp ON t (a) WHERE b > 'a';
      CREATE INDEX te ON t (a * 2 + 1 DESC, lower(b));
      CREATE INDEX tph ON t USING hash (a) WHERE c IS NOT NULL;
      CREATE UNIQUE INDEX tpu ON t (c) WHERE a > 4;
    ]]))
    local seed = 7
    local function rand(n)
      seed = (seed * 1103515245 + 12345) % 2147483648
      return seed % n
    end
    local words = { "'a'", "'A'", "'b'", "'B'", "'c'", "NULL" }
    for step = 1, 400 do
      local r = rand(10)
      local sql
      if r < 3 then
        local rows = {}
        for k = 1, 1 + rand(r == 0 and 40 or 3) do
          rows[k] = ("(%s, %d, %s, %s)"):format(
            rand(4) == 0 and "NULL" or tostring(rand(300)),
            rand(8),
            words[rand(#words) + 1],
            rand(3) == 0 and "NULL" or tostring(rand(500))
          )
        end
        sql = "INSERT OR REPLACE INTO t VALUES " .. table.concat(rows, ", ")
      elseif r < 5 then
        sql = ("UPDATE OR IGNORE t SET a = a + %d, b = %s WHERE a %% %d = 0"):format(
          rand(3),
          words[rand(#words) + 1],
          2 + rand(3)
        )
      elseif r < 6 then
        sql = ("UPDATE OR REPLACE t SET id = id + 1 WHERE id %% %d = 1"):format(3 + rand(5))
      elseif r < 8 then
        sql = ("DELETE FROM t WHERE a = %d"):format(rand(8))
      elseif r < 9 then
        sql = (
          "BEGIN; DELETE FROM t WHERE id %% 2 = 0; INSERT INTO t (a, b) VALUES (%d, 'x');"
          .. " ROLLBACK"
        ):format(rand(8))
      else
        sql = "INSERT INTO t (a, b) SELECT a + 1, b FROM t WHERE a < 3 LIMIT 30"
      end
      local ok, err = db:exec(sql)
      assert(ok or (err and err.code == "CONSTRAINT"), tostring(err and err.message))
      if step % 5 == 0 then
        check(db)
      end
    end
    check(db)
    db:close()
  end)

  it("never changes a query's result, its order included", function()
    local db = assert(flatql.open(":memory:"))
    assert(db:exec([[
      CREATE TABLE t (id INTEGER PRIMARY KEY, a INTEGER, b TEXT, c);
      CREATE INDEX ta ON t (a);
      CREATE INDEX tab ON t (a, b DESC);
      CREATE INDEX tbn ON t (b COLLATE NOCASE);
      CREATE INDEX tc ON t USING hash (c);
      CREATE INDEX tca ON t (c DESC, a);
      CREATE INDEX tp ON t (b) WHERE a > 3;
      CREATE INDEX te ON t (a + 1);
    ]]))
    local seed = 11
    local function rand(n)
      seed = (seed * 1103515245 + 12345) % 2147483648
      return seed % n
    end
    local words = { "'a'", "'A'", "'b'", "'B'", "'c'", "NULL", "1", "2.5" }
    local function value()
      local r = rand(4)
      if r == 0 then
        return words[rand(#words) + 1]
      end
      return tostring(rand(8))
    end
    local rows = {}
    for k = 1, 300 do
      rows[k] = ("(%s, %s, %s)"):format(
        rand(6) == 0 and "NULL" or tostring(rand(8)),
        words[rand(#words) + 1],
        value()
      )
    end
    assert(db:exec("INSERT INTO t (a, b, c) VALUES " .. table.concat(rows, ", ")))
    local columns = { "a", "b", "c", "a + 1", "b COLLATE NOCASE" }
    local function term()
      local col = columns[rand(#columns) + 1]
      local r = rand(9)
      if r == 0 then
        return col .. " IS NULL"
      elseif r == 1 then
        return ("%s IN (%s, %s)"):format(col, value(), value())
      elseif r == 2 then
        return ("%s BETWEEN %s AND %s"):format(col, value(), value())
      elseif r == 3 then
        return ("%s IS %s"):format(col, value())
      elseif r == 4 then
        return ("%s %s %s"):format(value(), ({ "<", ">=", "=" })[rand(3) + 1], col)
      end
      return ("%s %s %s"):format(col, ({ "=", "<", "<=", ">", ">=", "=" })[rand(6) + 1], value())
    end
    local function query()
      local where = {}
      for k = 1, rand(3) do
        where[k] = term()
      end
      local r = rand(5)
      local what = "id, a, b, c"
      if r == 0 then
        what = ({ "min", "max" })[rand(2) + 1] .. "(" .. columns[rand(#columns) + 1] .. "), id"
      end
      local q = "SELECT " .. what .. " FROM t%s"
      if #where > 0 then
        q = q .. " WHERE " .. table.concat(where, " AND ")
      end
      if r ~= 0 and rand(2) == 0 then
        local order = {}
        for k = 1, 1 + rand(2) do
          order[k] = columns[rand(#columns) + 1] .. (rand(2) == 0 and " DESC" or "")
        end
        q = q .. " ORDER BY " .. table.concat(order, ", ")
        if rand(2) == 0 then
          q = q .. " LIMIT " .. rand(10)
        end
      end
      return q
    end
    local function rows_of(sql)
      local lines = {}
      local ok, err = pcall(function()
        for r in db:rows(sql) do
          local vals, text = getmetatable(r).values, {}
          for k = 1, #getmetatable(r).names do
            text[k] = vals[k] == T.NULL and "NULL" or T.totext(vals[k])
          end
          lines[#lines + 1] = table.concat(text, "|")
        end
      end)
      if not ok then
        return "error: " .. tostring(err)
      end
      return table.concat(lines, "\n")
    end
    for _ = 1, 600 do
      local q = query()
      local want = rows_of(q:format(" NOT INDEXED"))
      assert.are.equal(want, rows_of(q:format("")), q)
      if rand(4) == 0 then
        assert(db:exec(("DELETE FROM t WHERE id %% 7 = %d"):format(rand(7))))
        assert(db:exec("INSERT INTO t (a, b, c) VALUES " .. rows[rand(#rows) + 1]))
      end
    end
    db:close()
  end)

  it("reads, of indexes that serve a WHERE alike, the one with the fewest rows now", function()
    local db = assert(flatql.open(":memory:"))
    assert(db:exec([[
      CREATE TABLE t (id INTEGER PRIMARY KEY, a INTEGER, b INTEGER, c);
      CREATE INDEX ta ON t (a);
      CREATE INDEX tb ON t (b);
      CREATE INDEX tc ON t USING hash (c);
    ]]))
    local rows = {}
    for k = 1, 200 do
      rows[k] = ("(%d, %d, %d)"):format(k % 2, k, k % 5)
    end
    assert(db:exec("INSERT INTO t (a, b, c) VALUES " .. table.concat(rows, ", ")))
    local used = {}
    -- The planner calls index.scan and index.find at run time: noted here.
    local scan, find = index.scan, index.find
    rawset(index, "scan", function(st, ix, ...)
      used[#used + 1] = ix.name
      return scan(st, ix, ...)
    end)
    rawset(index, "find", function(st, ix, ...)
      used[#used + 1] = ix.name
      return find(st, ix, ...)
    end)
    local function via(sql, params)
      used = {}
      local out = {}
      for row in db:rows(sql, params) do
        out[#out + 1] = row.id
      end
      return table.concat(used, ","), table.concat(out, ",")
    end
    local ok, err = pcall(function()
      assert.are.same({ "tb", "77" }, { via("SELECT id FROM t WHERE a = 1 AND b = 77") })
      assert.are.same({ "tb", "77" }, { via("SELECT id FROM t WHERE b = 77 AND a = 1") })
      assert.are.same(
        { "tc", "5,15" },
        { via("SELECT id FROM t WHERE a = 1 AND c = 0 AND b < 20") }
      )
      -- Counted for each run's values: a parameter decides.
      local sql = "SELECT id FROM t WHERE a = ? AND c = ?"
      assert.are.same({ "ta", "" }, { via(sql, { 7, 0 }) })
      assert.are.same({ "tc", "1,11,21" }, { via(sql .. " AND b < 30", { 1, 1 }) })
      -- A tie: the first index.
      assert.are.same({ "ta", "" }, { via("SELECT id FROM t WHERE a = 3 AND b = 300") })
    end)
    rawset(index, "scan", scan)
    rawset(index, "find", find)
    db:close()
    assert(ok, err)
  end)
end)
