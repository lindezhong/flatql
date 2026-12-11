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
end)
