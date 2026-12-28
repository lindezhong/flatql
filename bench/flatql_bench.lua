-- flatql's own costs (design 14.8): a table of 1k and 10k rows (100k: tag #large) in each
-- format, its data generated once in deps/bench/data/ and declared with CREATE TABLE
-- (adopted); every case that writes works on a copy in deps/bench/work/.
--   open + count       a new handle, the file read and decoded (values only)
--   cached sum         a query on a handle that has the rows
--   pk lookup          WHERE id = ? through the PRIMARY KEY's hash index
--   update 1 row       an UPDATE and its commit (the file rewritten, journal and all)
--   insert 1k: txn / autocommit   1000 INSERTs in one transaction, or each its own commit
--   retained           the memory a handle keeps for the table (kb; ns not measured)
--   join: hash / index / left / nested loop   three tables of 10k rows in :memory:,
--                      joined on a plain column (a hash), on an INTEGER PRIMARY KEY (its
--                      index), by LEFT JOIN; 300 x 300 rows on `<` (no key); two 10k
--                      tables and one of 100 rows written last in FROM (joined first)
--   1k lookups: prepared / same SQL / SQL each time   1000 lookups by PRIMARY KEY through
--                      db:prepare, db:rows with one SQL text, a new text each (parsed each)
--   update 1 row in 2 databases   json 1k: an UPDATE in main and one in an attached
--                      directory, committed together (two journals and a super-journal)
--   subquery: correlated / IN / union   10k rows: a scalar subquery and EXISTS per row
--                      through a PRIMARY KEY, IN (SELECT ...) as a hash set, UNION of two
--   function 10k: built-in / extension   sum(abs(v)) over 10k rows in :memory:, abs
--                      built-in and the same in an extension (pcall, values converted)
--   txt 1k / 10k: open + count, update 1 row   textkit's txt format (an extension's cst
--                      format) read, and a line changed and committed
--   upgrade 10k        opening a directory of a 10k-line txt table declared with textkit
--                      1.0 with a textkit 1.1 whose step changes every line: the rows
--                      through the hook, checked, the file edited, its backup, the commit
--   window 10k: row_number / running sum / ROWS / RANGE   window functions over 10k rows
--                      in :memory: (a partitioned running sum; an 11-row sliding avg; a
--                      RANGE offset frame on a value)
--   recursive 10k: count / tree   WITH RECURSIVE counting to 10k; the depth of a binary
--                      tree of 10k rows walked from its root (a join per level)
--   upsert 1k          1000 INSERT ... ON CONFLICT DO UPDATE through db:prepare in one
--                      transaction (rolled back), half new keys and half updates
--   update 10k / with RETURNING   one UPDATE of 10k rows (rolled back), and the same
--                      returning two columns of each
--   insert 1k: plain / trigger / foreign key / keys off   1000 INSERTs through db:prepare in
--                      one transaction (rolled back) in :memory:: into a plain table, one
--                      with an AFTER INSERT trigger writing a log row, a child table whose
--                      key finds its parent among 10k, the same with PRAGMA foreign_keys off
--   delete 1k parents, CASCADE   1000 parents of 10k, each with a child deleted with it
--   generated 10k: VIRTUAL / STORED   sum() of a column computed from two others, 10k rows
--   json_each 1k x 10 / generate_series 100k   a row per element of 1k JSON arrays of 10;
--                      counting to 100k
--   index 10k / 100k: = / range / ORDER BY LIMIT / two indexes, scan or index   a query
--                      on a plain column of 10k rows in :memory: (100k: #large) with NOT
--                      INDEXED and through an ordered index: = (10 rows), a range (1% of
--                      the rows), the 10 smallest; = on two indexed columns, the first
--                      index of half the rows, the second of 10 (counted: the second read)
--   index 10k: create ordered / hash   CREATE INDEX on 10k rows (dropped again)
--   index 10k: insert 1k, 0 / 3 indexes; update 10k, indexed column   the writes kept in
--                      the indexes (rolled back)
--   json 10k: rename column / vacuum, yaml 10k: vacuum   ALTER TABLE RENAME COLUMN and
--                      VACUUM of a file of 10k rows and their commit (every line written)
--   xlsx 1k / 10k: open + count, update 1 row, delete 1 row   a workbook of one sheet
--   semver 10k: ORDER BY, = / text 10k: ORDER BY   10k versions in :memory: in a column
--                      of textkit's semver type (its compare, its input on the constant)
--                      and the same in a TEXT column
--   trigram 10k: LIKE, scan / index   LIKE '%...%' on 10k lines in :memory:, NOT INDEXED
--                      and through textkit's trigram index type (an extension's lookup)
--   cache 10 x 1k: no limit / cache_size   a count of each of 10 JSON tables of 1k rows in
--                      turn, every table held, or with a cache_size of three tables (each
--                      read again from its file)
local flatql = require("flatql")
local measure = require("bench.helpers").measure
local report = require("bench.report")

local function sh(cmd)
  local a, _, c = os.execute(cmd)
  if type(a) == "number" then
    return a == 0
  end
  return a == true and (c == nil or c == 0)
end

local function exists(path)
  local f = io.open(path, "rb")
  if f then
    f:close()
    return true
  end
  return false
end

local function write(path, text)
  local f = assert(io.open(path, "wb"))
  f:write(text)
  f:close()
end

-- Row i of the table: id, name, price (REAL), qty, done, note (sometimes missing / NULL).
local function row(i)
  local price = ("%d.%02d"):format(i % 1000, i % 100)
  local note = i % 5 == 0 and "" or ("note " .. i)
  return i, "item " .. i, price, i % 97, i % 3 == 0, note
end

local GEN = {
  json = function(n)
    local out = {}
    for i = 1, n do
      local id, name, price, qty, done, note = row(i)
      out[i] = ('  {"id": %d, "name": "%s", "price": %s, "qty": %d, "done": %s%s}'):format(
        id,
        name,
        price,
        qty,
        tostring(done),
        note ~= "" and (', "note": "' .. note .. '"') or ""
      )
    end
    return "[\n" .. table.concat(out, ",\n") .. "\n]\n"
  end,
  csv = function(n)
    local out = { "id,name,price,qty,done,note" }
    for i = 1, n do
      local id, name, price, qty, done, note = row(i)
      out[i + 1] = ("%d,%s,%s,%d,%s,%s"):format(id, name, price, qty, tostring(done), note)
    end
    return table.concat(out, "\r\n") .. "\r\n"
  end,
  yaml = function(n)
    local out = {}
    for i = 1, n do
      local id, name, price, qty, done, note = row(i)
      out[i] = ("- id: %d\n  name: %s\n  price: %s\n  qty: %d\n  done: %s\n%s"):format(
        id,
        name,
        price,
        qty,
        tostring(done),
        note ~= "" and ("  note: " .. note .. "\n") or ""
      )
    end
    return table.concat(out)
  end,
}

local DECL = "CREATE TABLE items (id INTEGER PRIMARY KEY, name TEXT NOT NULL, price REAL, "
  .. "qty INTEGER, done BOOLEAN, note TEXT) USING %s"

-- The data directory of a format and size, made once.
local function data(fmt, n)
  local dir = ("deps/bench/data/%s-%d"):format(fmt, n)
  if not exists(dir .. "/.flatql/tables.json") then
    assert(sh("rm -rf '" .. dir .. "' && mkdir -p '" .. dir .. "'"))
    write(dir .. "/items." .. fmt, GEN[fmt](n))
    local db = assert(flatql.open(dir))
    assert(db:exec(DECL:format(fmt)))
    db:close()
  end
  return dir
end

-- A fresh copy of it to write to.
local function work(fmt, n)
  local dir = ("deps/bench/work/%s-%d"):format(fmt, n)
  assert(
    sh(
      "rm -rf '"
        .. dir
        .. "' && mkdir -p deps/bench/work && cp -R '"
        .. data(fmt, n)
        .. "' '"
        .. dir
        .. "'"
    )
  )
  return dir
end

local function first(db, sql, params)
  local it = db:rows(sql, params)
  local r = it()
  return r and r[1]
end

local SIZES = { { 1000, "1k", "" }, { 10000, "10k", "" }, { 100000, "100k", " #large" } }

for _, size in ipairs(SIZES) do
  local n, label, tag = size[1], size[2], size[3]
  -- The large ones once each: a sample is seconds long.
  local opts = n >= 100000 and { samples = 1, warmup = 0, min_time = 0 } or { samples = 5 }
  for _, fmt in ipairs({ "json", "csv", "yaml" }) do
    local name = ("%s %s"):format(fmt, label)
    describe(name .. " #" .. fmt .. tag, function()
      local dir = data(fmt, n)

      it("open + count", function()
        measure(name .. ": open + count", function()
          local db = assert(flatql.open(dir, { readonly = true }))
          assert(first(db, "SELECT count(*) FROM items") == n)
        end, opts)
      end)

      it("queries on an open handle", function()
        local db = assert(flatql.open(dir, { readonly = true }))
        first(db, "SELECT count(*) FROM items")
        measure(name .. ": cached sum", function()
          first(db, "SELECT sum(price) FROM items")
        end, opts)
        local k = 0
        measure(name .. ": pk lookup", function()
          k = k % n + 1
          assert(first(db, "SELECT name FROM items WHERE id = ?", { k }))
        end)
      end)

      it("keeps the table in memory", function()
        collectgarbage("collect")
        collectgarbage("collect")
        local before = collectgarbage("count")
        local db = assert(flatql.open(dir, { readonly = true }))
        first(db, "SELECT count(*) FROM items")
        collectgarbage("collect")
        collectgarbage("collect")
        report.add({
          name = name .. ": retained",
          ns = 0,
          kb = collectgarbage("count") - before,
          samples = 1,
          ops = 1,
        })
        assert(db)
      end)

      it("updates a row and commits", function()
        local db = assert(flatql.open(work(fmt, n)))
        local k = 0
        measure(name .. ": update 1 row", function()
          k = k % n + 1
          assert(db:exec("UPDATE items SET qty = qty + 1 WHERE id = ?", { k }))
        end, opts)
      end)
    end)
  end
end

describe("a workbook #xlsx", function()
  for _, size in ipairs({ SIZES[1], SIZES[2] }) do
    local n, label = size[1], size[2]
    local path = ("deps/bench/work/items-%d.xlsx"):format(n)
    local opts = { samples = 3, warmup = 1, min_time = 0 }
    it("of " .. label .. " rows: opened, a row updated, one deleted", function()
      assert(sh("rm -rf deps/bench/work/*items-" .. n .. ".xlsx* && mkdir -p deps/bench/work"))
      local meta = "deps/bench/work/.items-" .. n .. ".xlsx.flatql"
      assert(sh("rm -rf " .. meta .. " && mkdir -p " .. meta))
      local db = assert(flatql.open(path))
      assert(db:exec((DECL:format("xlsx"):gsub(" USING.*", ""))))
      db:transaction(function()
        for i = 1, n do
          local id, name, price, qty, done, note = row(i)
          price = flatql.real(assert(tonumber(price)))
          assert(
            db:exec(
              "INSERT INTO items VALUES (?, ?, ?, ?, ?, ?)",
              { id, name, price, qty, done, note }
            )
          )
        end
      end)
      assert(db:exec("VACUUM"))
      db:close()
      measure("xlsx " .. label .. ": open + count", function()
        db = assert(flatql.open(path, { readonly = true }))
        assert(first(db, "SELECT count(*) FROM items") == n)
      end, opts)
      db = assert(flatql.open(path))
      local k = 0
      measure("xlsx " .. label .. ": update 1 row", function()
        k = k + 1
        assert(db:exec("UPDATE items SET qty = qty + 1 WHERE id = ?", { k }))
      end, opts)
      measure("xlsx " .. label .. ": delete 1 row", function()
        k = k + 1
        assert(db:exec("DELETE FROM items WHERE id = ?", { k }))
      end, opts)
    end)
  end
end)

describe("a commit to two databases #json", function()
  it("updates a row in each", function()
    local a, b = "deps/bench/work/two-a", "deps/bench/work/two-b"
    for _, d in ipairs({ a, b }) do
      assert(
        sh(
          "rm -rf '"
            .. d
            .. "' && mkdir -p deps/bench/work && cp -R '"
            .. data("json", 1000)
            .. "' '"
            .. d
            .. "'"
        )
      )
    end
    local db = assert(flatql.open(a))
    assert(db:exec("ATTACH ? AS other", { b }))
    local k = 0
    measure("json 1k: update 1 row in 2 databases", function()
      k = k % 1000 + 1
      db:transaction(function()
        assert(db:exec("UPDATE items SET qty = qty + 1 WHERE id = ?", { k }))
        assert(db:exec("UPDATE other.items SET qty = qty + 1 WHERE id = ?", { k }))
      end)
    end, { samples = 5 })
  end)
end)

describe("joins and subqueries #join", function()
  it("joins, subqueries and a compound", function()
    local db = assert(flatql.open(":memory:"))
    assert(db:exec([[
      CREATE TABLE a (id INTEGER PRIMARY KEY, b_id INTEGER, v INTEGER);
      CREATE TABLE b (id INTEGER PRIMARY KEY, c_id INTEGER, v INTEGER);
      CREATE TABLE c (id INTEGER PRIMARY KEY, v INTEGER, name TEXT);
      CREATE TABLE s (id INTEGER PRIMARY KEY, name TEXT)]]))
    db:transaction(function()
      for i = 1, 10000 do
        assert(db:exec("INSERT INTO a VALUES (?, ?, ?)", { i, (i * 7) % 10000 + 1, i % 5000 }))
        assert(db:exec("INSERT INTO b VALUES (?, ?, ?)", { i, (i * 3) % 10000 + 1, i % 5000 }))
        assert(db:exec("INSERT INTO c VALUES (?, ?, ?)", { i, i % 5000, "c" .. i }))
      end
      for i = 1, 100 do
        assert(db:exec("INSERT INTO s VALUES (?, ?)", { i * 97, "s" .. i }))
      end
    end)
    local opts = { samples = 3 }
    measure("join 10k: hash, 3 tables", function()
      first(db, "SELECT count(*) FROM a JOIN b ON a.v = b.v + 1 JOIN c ON c.v = b.v")
    end, opts)
    measure("join 10k: index, 3 tables", function()
      first(db, "SELECT count(*) FROM a JOIN b ON b.id = a.b_id JOIN c ON c.id = b.c_id")
    end, opts)
    measure("join 10k: left", function()
      first(db, "SELECT count(c.id) FROM a LEFT JOIN c ON c.v = a.v + 2500")
    end, opts)
    measure("join 10k: small table last in FROM", function()
      first(db, "SELECT count(*) FROM a JOIN b ON b.v = a.v JOIN s ON s.id = a.id")
    end, opts)
    measure("join 300: nested loop", function()
      first(db, "SELECT count(*) FROM a JOIN b ON a.id < b.id WHERE a.id <= 300 AND b.id <= 300")
    end, opts)
    measure("subquery 10k: correlated scalar", function()
      first(db, "SELECT count((SELECT c.name FROM c WHERE c.id = a.b_id)) FROM a")
    end, opts)
    measure("subquery 10k: correlated EXISTS", function()
      first(db, "SELECT count(*) FROM a WHERE EXISTS (SELECT 1 FROM b WHERE b.id = a.b_id)")
    end, opts)
    measure("subquery 10k: IN (SELECT)", function()
      first(db, "SELECT count(*) FROM a WHERE v IN (SELECT v FROM c)")
    end, opts)
    measure("compound 10k: UNION", function()
      first(db, "SELECT count(*) FROM (SELECT v FROM a UNION SELECT v FROM b)")
    end, opts)
    -- 1000 primary-key lookups: a prepared statement, the same SQL through db:rows (its
    -- cache of parsed statements), and new SQL text each time (parsed and planned each).
    local sql = "SELECT name FROM c WHERE id = ?"
    local st = assert(db:prepare(sql))
    measure("1k lookups: prepared", function()
      for i = 1, 1000 do
        st:rows({ i })()
      end
    end, opts)
    measure("1k lookups: same SQL", function()
      for i = 1, 1000 do
        db:rows(sql, { i })()
      end
    end, opts)
    measure("1k lookups: SQL each time", function()
      for i = 1, 1000 do
        db:rows("SELECT name FROM c WHERE id = " .. i)()
      end
    end, opts)
  end)
end)

describe("windows, recursive CTEs, UPSERT, RETURNING #sql3", function()
  it("runs the queries and writes of 3a", function()
    local db = assert(flatql.open(":memory:"))
    assert(db:exec([[
      CREATE TABLE w (id INTEGER PRIMARY KEY, g INTEGER, v INTEGER);
      CREATE TABLE tree (id INTEGER PRIMARY KEY, parent INTEGER);
      CREATE TABLE kv (k INTEGER PRIMARY KEY, n INTEGER)]]))
    db:transaction(function()
      for i = 1, 10000 do
        assert(db:exec("INSERT INTO w VALUES (?, ?, ?)", { i, i % 100, (i * 37) % 1000 }))
        assert(db:exec("INSERT INTO tree VALUES (?, ?)", { i, i > 1 and math.floor(i / 2) or nil }))
      end
      for i = 1, 1000, 2 do
        assert(db:exec("INSERT INTO kv VALUES (?, 1)", { i }))
      end
    end)
    local opts = { samples = 3 }
    measure("window 10k: row_number", function()
      first(db, "SELECT count(r) FROM (SELECT row_number() OVER (ORDER BY v) AS r FROM w)")
    end, opts)
    measure("window 10k: running sum", function()
      first(db, "SELECT max(s) FROM (SELECT sum(v) OVER (PARTITION BY g ORDER BY id) AS s FROM w)")
    end, opts)
    measure("window 10k: ROWS sliding avg", function()
      first(
        db,
        "SELECT max(a) FROM (SELECT avg(v) OVER (ORDER BY id ROWS BETWEEN 5 PRECEDING AND 5 FOLLOWING) AS a FROM w)"
      )
    end, opts)
    measure("window 10k: RANGE offset", function()
      first(
        db,
        "SELECT max(s) FROM (SELECT sum(id) OVER (ORDER BY v RANGE BETWEEN 10 PRECEDING AND CURRENT ROW) AS s FROM w)"
      )
    end, opts)
    measure("recursive 10k: count", function()
      first(
        db,
        "WITH RECURSIVE c(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM c WHERE i < 10000) SELECT count(*) FROM c"
      )
    end, opts)
    measure("recursive 10k: tree", function()
      first(
        db,
        "WITH RECURSIVE t(id, d) AS (SELECT 1, 0 UNION ALL SELECT tree.id, t.d + 1 FROM tree JOIN t ON tree.parent = t.id) SELECT max(d) FROM t"
      )
    end, opts)
    local up =
      assert(db:prepare("INSERT INTO kv VALUES (?, 1) ON CONFLICT (k) DO UPDATE SET n = n + 1"))
    measure("upsert 1k", function()
      assert(db:exec("BEGIN"))
      for i = 1, 1000 do
        assert(up:exec({ i }))
      end
      assert(db:exec("ROLLBACK"))
    end, opts)
    measure("update 10k", function()
      assert(db:exec("BEGIN"))
      assert(db:exec("UPDATE w SET v = v + 1"))
      assert(db:exec("ROLLBACK"))
    end, opts)
    measure("update 10k with RETURNING", function()
      assert(db:exec("BEGIN"))
      assert(db:exec("UPDATE w SET v = v + 1 RETURNING id, v"))
      assert(db:exec("ROLLBACK"))
    end, opts)
  end)
end)

describe("triggers, foreign keys, generated columns, table functions #sql6", function()
  it("runs the writes and queries of 0.6.0", function()
    local db = assert(flatql.open(":memory:"))
    assert(db:exec([[
      CREATE TABLE plain (id INTEGER PRIMARY KEY, v INTEGER);
      CREATE TABLE trig (id INTEGER PRIMARY KEY, v INTEGER);
      CREATE TABLE log (id INTEGER PRIMARY KEY, tid INTEGER, at INTEGER);
      CREATE TRIGGER trig_log AFTER INSERT ON trig BEGIN
        INSERT INTO log (tid, at) VALUES (NEW.id, NEW.v);
      END;
      CREATE TABLE p (id INTEGER PRIMARY KEY, name TEXT);
      CREATE TABLE c (id INTEGER PRIMARY KEY, pid INTEGER REFERENCES p ON DELETE CASCADE);
      CREATE INDEX cpid ON c (pid);
      CREATE TABLE gv (a INTEGER, b INTEGER, s INTEGER AS (a * 3 + b));
      CREATE TABLE gs (a INTEGER, b INTEGER, s INTEGER AS (a * 3 + b) STORED);
      CREATE TABLE docs (id INTEGER PRIMARY KEY, arr JSON)]]))
    db:transaction(function()
      local ip = assert(db:prepare("INSERT INTO p VALUES (?, ?)"))
      local ic = assert(db:prepare("INSERT INTO c (pid) VALUES (?)"))
      local iv = assert(db:prepare("INSERT INTO gv (a, b) VALUES (?, ?)"))
      local is = assert(db:prepare("INSERT INTO gs (a, b) VALUES (?, ?)"))
      for i = 1, 10000 do
        assert(ip:exec({ i, "p" .. i }))
        assert(ic:exec({ i }))
        assert(iv:exec({ i, i % 7 }))
        assert(is:exec({ i, i % 7 }))
      end
      local id = assert(db:prepare("INSERT INTO docs VALUES (?, ?)"))
      for i = 1, 1000 do
        assert(id:exec({ i, ("[%d,1,2,3,4,5,6,7,8,9]"):format(i) }))
      end
    end)
    local opts = { samples = 3 }
    local function inserts(label, sql, pragma)
      local ins = assert(db:prepare(sql))
      measure("insert 1k: " .. label, function()
        if pragma then
          assert(db:exec("PRAGMA foreign_keys = off"))
        end
        assert(db:exec("BEGIN"))
        for i = 1, 1000 do
          assert(ins:exec({ (i * 7) % 10000 + 1 }))
        end
        assert(db:exec("ROLLBACK"))
        if pragma then
          assert(db:exec("PRAGMA foreign_keys = on"))
        end
      end, opts)
    end
    inserts("plain", "INSERT INTO plain (v) VALUES (?)")
    inserts("trigger", "INSERT INTO trig (v) VALUES (?)")
    inserts("foreign key", "INSERT INTO c (pid) VALUES (?)")
    inserts("keys off", "INSERT INTO c (pid) VALUES (?)", true)
    measure("delete 1k parents, CASCADE", function()
      assert(db:exec("BEGIN"))
      assert(db:exec("DELETE FROM p WHERE id <= 1000"))
      assert(db:exec("ROLLBACK"))
    end, opts)
    assert(first(db, "SELECT sum(s) FROM gv") == first(db, "SELECT sum(s) FROM gs"))
    measure("generated 10k: VIRTUAL", function()
      first(db, "SELECT sum(s) FROM gv")
    end, opts)
    measure("generated 10k: STORED", function()
      first(db, "SELECT sum(s) FROM gs")
    end, opts)
    assert(first(db, "SELECT count(*) FROM docs, json_each(docs.arr)") == 10000)
    measure("json_each 1k x 10", function()
      first(db, "SELECT count(*) FROM docs, json_each(docs.arr)")
    end, opts)
    measure("generate_series 100k", function()
      first(db, "SELECT count(*) FROM generate_series(1, 100000)")
    end, opts)
  end)
end)

for _, size in ipairs({ { 10000, "10k", "" }, { 100000, "100k", " #large" } }) do
  local n, label, tag = size[1], size[2], size[3]
  describe("indexes " .. label .. " #index" .. tag, function()
    it("queries with an index and without", function()
      local db = assert(flatql.open(":memory:"))
      assert(db:exec("CREATE TABLE x (id INTEGER PRIMARY KEY, g INTEGER, v INTEGER, k INTEGER)"))
      db:transaction(function()
        local ins = assert(db:prepare("INSERT INTO x VALUES (?, ?, ?, ?)"))
        for i = 1, n do
          assert(ins:exec({ i, i % (n / 10), (i * 7919) % n, i % 2 }))
        end
      end)
      assert(
        db:exec("CREATE INDEX xk ON x (k); CREATE INDEX xg ON x (g); CREATE INDEX xv ON x (v)")
      )
      local opts = n >= 100000 and { samples = 3, warmup = 1 } or { samples = 5 }
      local cases = {
        { "=", "SELECT count(*) FROM x %s WHERE g = 7" },
        { "range", "SELECT count(*) FROM x %s WHERE v BETWEEN 100 AND " .. (100 + n / 100 - 1) },
        { "ORDER BY LIMIT", "SELECT sum(v) FROM (SELECT v FROM x %s ORDER BY v LIMIT 10)" },
        { "two indexes", "SELECT count(*) FROM x %s WHERE k = 1 AND g = 7" },
      }
      for _, c in ipairs(cases) do
        local scan, through = c[2]:format("NOT INDEXED"), c[2]:format("")
        assert(first(db, scan) == first(db, through))
        measure(("index %s: %s, scan"):format(label, c[1]), function()
          first(db, scan)
        end, opts)
        measure(("index %s: %s, index"):format(label, c[1]), function()
          first(db, through)
        end, opts)
      end
    end)
  end)
end

describe("indexes, ALTER TABLE, VACUUM #sql3b", function()
  it("builds and keeps indexes", function()
    local db = assert(flatql.open(":memory:"))
    assert(db:exec("CREATE TABLE x (id INTEGER PRIMARY KEY, g INTEGER, v INTEGER, s TEXT)"))
    assert(db:exec("CREATE TABLE y (id INTEGER PRIMARY KEY, g INTEGER, v INTEGER, s TEXT)"))
    db:transaction(function()
      for i = 1, 10000 do
        assert(
          db:exec(
            "INSERT INTO x VALUES (?, ?, ?, ?)",
            { i, i % 1000, (i * 7919) % 10000, "s" .. i }
          )
        )
        assert(
          db:exec(
            "INSERT INTO y VALUES (?, ?, ?, ?)",
            { i, i % 1000, (i * 7919) % 10000, "s" .. i }
          )
        )
      end
    end)
    local opts = { samples = 5 }
    measure("index 10k: create ordered", function()
      assert(db:exec("CREATE INDEX t1 ON x (v, g)"))
      assert(db:exec("DROP INDEX t1"))
    end, opts)
    measure("index 10k: create hash", function()
      assert(db:exec("CREATE INDEX t1 ON x USING hash (v, g)"))
      assert(db:exec("DROP INDEX t1"))
    end, opts)
    assert(
      db:exec("CREATE INDEX yg ON y (g); CREATE UNIQUE INDEX yv ON y (v); CREATE INDEX ys ON y (s)")
    )
    for _, t in ipairs({ { "x", "0" }, { "y", "3" } }) do
      local ins = assert(db:prepare("INSERT INTO " .. t[1] .. " VALUES (?, ?, ?, ?)"))
      measure(("index 10k: insert 1k, %s indexes"):format(t[2]), function()
        assert(db:exec("BEGIN"))
        for i = 10001, 11000 do
          assert(ins:exec({ i, i % 1000, i, "s" .. i }))
        end
        assert(db:exec("ROLLBACK"))
      end, opts)
    end
    measure("index 10k: update 10k, indexed column", function()
      assert(db:exec("BEGIN"))
      assert(db:exec("UPDATE y SET g = g + 1"))
      assert(db:exec("ROLLBACK"))
    end, opts)
  end)

  it("rewrites files", function()
    local opts = { samples = 3, warmup = 1 }
    local jdb = assert(flatql.open(work("json", 10000)))
    local k = 0
    measure("json 10k: rename column", function()
      k = k + 1
      local from, to = k % 2 == 1 and "qty" or "q2", k % 2 == 1 and "q2" or "qty"
      assert(jdb:exec(("ALTER TABLE items RENAME COLUMN %s TO %s"):format(from, to)))
    end, opts)
    for _, fmt in ipairs({ "json", "yaml" }) do
      local db = assert(flatql.open(work(fmt, 10000)))
      measure(fmt .. " 10k: vacuum", function()
        assert(db:exec("VACUUM"))
      end, opts)
    end
  end)
end)

for _, fmt in ipairs({ "json", "csv", "yaml" }) do
  describe("inserts " .. fmt .. " #" .. fmt, function()
    local function inserts(db, n)
      for i = 1, n do
        local id, nm, price, qty, done, note = row(i)
        assert(
          db:exec(
            "INSERT INTO b VALUES (?, ?, ?, ?, ?, ?)",
            { id, nm, flatql.real(assert(tonumber(price))), qty, done, note }
          )
        )
      end
    end
    it("in a transaction and one by one", function()
      local dir = ("deps/bench/work/insert-%s"):format(fmt)
      assert(sh("rm -rf '" .. dir .. "' && mkdir -p '" .. dir .. "'"))
      local db = assert(flatql.open(dir))
      local decl = DECL:gsub("items", "b"):format(fmt)
      local once = { samples = 3, warmup = 1, min_time = 0 }
      measure(fmt .. ": insert 1k, one transaction", function()
        assert(db:exec(decl))
        db:transaction(function()
          inserts(db, 1000)
        end)
        assert(db:exec("DROP TABLE b"))
      end, once)
      measure(fmt .. ": insert 1k, autocommit", function()
        assert(db:exec(decl))
        inserts(db, 1000)
        assert(db:exec("DROP TABLE b"))
      end, once)
    end)
  end)
end

describe("the cache #cache", function()
  it("reads 10 tables in turn, held or not", function()
    local dir = "deps/bench/data/cache-10x1k"
    if not exists(dir .. "/t10.json") then
      assert(sh("rm -rf '" .. dir .. "' && mkdir -p '" .. dir .. "'"))
      for t = 1, 10 do
        write(("%s/t%d.json"):format(dir, t), GEN.json(1000))
      end
    end
    local size = 0
    for t = 1, 10 do
      local f = assert(io.open(("%s/t%d.json"):format(dir, t), "rb"))
      size = size + #f:read("*a")
      f:close()
    end
    -- Three tables' estimated bytes (databases.lua: the text, 5 times it for the values).
    local kib = math.floor(size / 10 * 6 * 3 / 1024)
    for _, c in ipairs({ { "no limit", 0 }, { "cache_size", kib } }) do
      local db = assert(flatql.open(dir, { cache_size = c[2] }))
      measure("cache 10 x 1k: " .. c[1], function()
        for t = 1, 10 do
          first(db, "SELECT count(*) FROM t" .. t)
        end
      end, { samples = 5 })
      db:close()
    end
  end)
end)

-- Extensions (2b): what calling into one costs, a format of one, an upgrade.
local EXT = "deps/bench/ext"

-- A package: name/name.control and its files ({ [path] = text }), made again each run.
local function package(dir, name, control, files)
  assert(sh("rm -rf '" .. dir .. "/" .. name .. "' && mkdir -p '" .. dir .. "/" .. name .. "'"))
  write(dir .. "/" .. name .. "/" .. name .. ".control", control)
  for path, text in pairs(files) do
    local full = dir .. "/" .. name .. "/" .. path
    assert(sh("mkdir -p '" .. full:match("^(.*)/[^/]+$") .. "'"))
    write(full, text)
  end
end

describe("extensions #ext", function()
  it("calls a function of an extension", function()
    package(
      EXT .. "/fn",
      "benchkit",
      "version = '1.0'\nflatql_api = 1\nprovides = 'functions/xabs'\n",
      {
        ["lua/flatql/functions/xabs.lua"] = "return { nargs = 1, deterministic = true, "
          .. "returns_null_on_null = true, fn = function(_, x) return math.abs(x) end }\n",
      }
    )
    local db = assert(flatql.open(":memory:", { extension_path = { EXT .. "/fn" } }))
    assert(db:exec("LOAD benchkit; CREATE TABLE a (v INTEGER)"))
    db:transaction(function()
      for i = 1, 10000 do
        assert(db:exec("INSERT INTO a VALUES (?)", { i - 5000 }))
      end
    end)
    local opts = { samples = 5 }
    measure("function 10k: built-in", function()
      first(db, "SELECT sum(abs(v)) FROM a")
    end, opts)
    measure("function 10k: extension", function()
      first(db, "SELECT sum(xabs(v)) FROM a")
    end, opts)
  end)

  -- A directory with notes.txt of n lines, textkit declared.
  local function txt(n, dir)
    assert(sh("rm -rf '" .. dir .. "' && mkdir -p '" .. dir .. "'"))
    local out = { "# notes" }
    for i = 1, n do
      out[#out + 1] = "todo: item " .. i
    end
    write(dir .. "/notes.txt", table.concat(out, "\n") .. "\n")
    local db = assert(flatql.open(dir, { extension_path = { "example/extensions" } }))
    assert(db:exec("CREATE EXTENSION textkit"))
    db:close()
    return dir
  end

  for _, n in ipairs({ 1000, 10000 }) do
    it("reads and writes a format of an extension (" .. n .. ")", function()
      local name = ("txt %dk"):format(math.floor(n / 1000))
      local dir = txt(n, "deps/bench/work/txt-" .. n)
      local o = { extension_path = { "example/extensions" } }
      measure(name .. ": open + count", function()
        first(assert(flatql.open(dir, o)), "SELECT count(*) FROM notes")
      end, { samples = 5 })
      local db = assert(flatql.open(dir, o))
      local k = 0
      measure(name .. ": update 1 row", function()
        k = k % n + 1
        -- todo: <-> done: on line k (no key: the table is scanned)
        assert(
          db:exec(
            "UPDATE notes SET line = CASE WHEN line LIKE 'todo:%' THEN 'done:' ELSE 'todo:' END "
              .. "|| substr(line, 6) WHERE substr(line, 7) = 'item ' || ?",
            { k }
          )
        )
      end, { samples = 5 })
    end)
  end

  it("orders a data type's values and finds through an index type", function()
    local db = assert(flatql.open(":memory:", { extension_path = { "example/extensions" } }))
    assert(db:exec("CREATE EXTENSION textkit"))
    assert(db:exec("CREATE TABLE s (v semver); CREATE TABLE t (v TEXT, line TEXT)"))
    db:transaction(function()
      for i = 1, 10000 do
        local v = ("%d.%d.%d"):format(i % 7, i % 13, i % 101)
        local line = ("line %d about item %d and %s"):format(i, i * 7919 % 10000, v)
        assert(db:exec("INSERT INTO s VALUES (?)", { v }))
        assert(db:exec("INSERT INTO t VALUES (?, ?)", { v, line }))
      end
    end)
    local opts = { samples = 5 }
    measure("semver 10k: ORDER BY", function()
      first(db, "SELECT v FROM (SELECT v FROM s ORDER BY v DESC) LIMIT 1")
    end, opts)
    measure("semver 10k: =", function()
      first(db, "SELECT count(*) FROM s WHERE v = 'v3.4.5'")
    end, opts)
    measure("text 10k: ORDER BY", function()
      first(db, "SELECT v FROM (SELECT v FROM t ORDER BY v DESC) LIMIT 1")
    end, opts)
    assert(db:exec("CREATE INDEX tl ON t USING trigram (line)"))
    local q = "SELECT count(*) FROM t %s WHERE line LIKE '%%item 4242 %%'"
    assert(first(db, q:format("NOT INDEXED")) == first(db, q:format("")))
    measure("trigram 10k: LIKE, scan", function()
      first(db, q:format("NOT INDEXED"))
    end, opts)
    measure("trigram 10k: LIKE, index", function()
      first(db, q:format(""))
    end, opts)
  end)

  it("upgrades a table of 10k rows", function()
    -- textkit 1.1: its files, and a step that changes every line.
    local files = {}
    local src = "example/extensions/textkit/"
    for _, f in ipairs({
      "lua/textkit/text.lua",
      "lua/flatql/formats/txt/init.lua",
      "lua/flatql/functions/slugify.lua",
      "lua/flatql/aggregates/geomean.lua",
      "lua/flatql/collations/natural.lua",
      "lua/flatql/cli/modes/markdown.lua",
      "lua/flatql/types/semver/init.lua",
      "lua/flatql/index_types/trigram/init.lua",
      "lua/flatql/table_functions/words.lua",
      "lua/flatql/fdw/lines_fdw_handler.lua",
      "lua/flatql/fdw/lines_fdw_validator.lua",
    }) do
      local h = assert(io.open(src .. f, "rb"))
      files[f] = h:read("*a")
      h:close()
    end
    files["upgrade/1.0--1.1/init.lua"] =
      'return { row = function(r) r.line = r.line:gsub("^todo:", "TODO:") return r end }\n'
    local h = assert(io.open(src .. "textkit.control", "rb"))
    local control = h:read("*a"):gsub("version = '1.0'", "version = '1.1'")
    h:close()
    package(EXT .. "/v11", "textkit", control, files)
    local from = txt(10000, "deps/bench/data/upgrade-10k")
    local to = "deps/bench/work/upgrade-10k"
    measure("upgrade 10k", function()
      assert(sh("rm -rf '" .. to .. "' && cp -R '" .. from .. "' '" .. to .. "'"))
      local db = assert(flatql.open(to, { extension_path = { EXT .. "/v11" } }))
      assert(#db:events() == 1)
      db:close()
    end, { samples = 3, warmup = 1, min_time = 0 })
  end)
end)
