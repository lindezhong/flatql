-- The commit protocol and concurrency (design 7.8, 7.10): a crash after any file operation
-- of a commit leaves, once the database is opened again, the files as they were before or
-- as they are after it (both protocols: rename, and Windows' three phases forced here);
-- a failed 4a is undone; a cut tmp stops recovery; read-only handles; snapshots checked at
-- commit (BUSY_SNAPSHOT), READ COMMITTED and REPEATABLE READ; the commit lock and journals
-- of live and dead processes. On every fs backend available.
local flatql = require("flatql")
local F = require("flatql.fs")
local commit = require("flatql.commit")
local helpers = require("spec.helpers")
local workbook = require("spec.xlsxbook")

local unpack = rawget(table, "unpack") or rawget(_G, "unpack")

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

local function mkdir(path)
  assert(os.execute((helpers.windows and 'mkdir "%s"' or "mkdir -p '%s'"):format(path)))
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

local function fails(f)
  local ok, err = pcall(f)
  assert(not ok, "no error")
  return err
end

-- The files a scenario can touch, and flatql's own beside them.
local TABLES = {
  "notes.json",
  "orders.csv",
  "gone.yaml",
  "fresh.json",
  "shop.xlsx",
  "made.xlsx",
  ".flatql/tables.json",
  ".flatql/columns.json",
  ".flatql/indexes.json",
  ".flatql/index_columns.json",
  ".flatql/constraints.json",
  ".flatql/settings.json",
  ".flatql/databases.json",
  ".flatql/extensions.json",
  ".flatql/backups.json",
  ".flatql/foreign_data_wrappers.json",
  ".flatql/foreign_servers.json",
  ".flatql/user_mappings.json",
  ".flatql/comments.json",
  ".flatql/sequences.json",
  ".flatql/domains.json",
  ".flatql/domain_constraints.json",
  ".flatql/routines.json",
  ".flatql/assertions.json",
  ".flatql/types.json",
  ".flatql/casts.json",
  ".flatql/collations.json",
  ".flatql/xmlschemas.json",
  ".flatql/character_sets.json",
  ".flatql/translations.json",
  ".flatql/periods.json",
}
local INTERNAL = { ".flatql-journal", ".flatql-rollback" }
for _, t in ipairs(TABLES) do
  INTERNAL[#INTERNAL + 1] = commit.old_of(t)
end

local CRASH = { crash = true }

-- An fs that dies after its n-th change (the change made, then nothing more happens:
-- every later change fails, as in a process that is gone). fail(op, path) -> true makes
-- one operation fail instead (a file held open by another program).
local function crashing(base, n, fail)
  local w = {}
  for k, v in pairs(base) do
    w[k] = v
  end
  local count, dead, log = 0, false, {}
  for _, op in ipairs({ "write", "remove", "rename", "replace", "mkdir", "rmdir" }) do
    local f = base[op]
    w[op] = function(path, ...)
      if dead then
        return nil, "crashed", "io"
      end
      if fail and fail(op, path) then
        return nil, path .. ": in use", "busy"
      end
      local r = { f(path, ...) }
      count = count + 1
      log[count] = path
      if count == n then
        dead = true
        error(CRASH, 0)
      end
      return unpack(r, 1, 3)
    end
  end
  w.changes = function()
    return count, log
  end
  return w
end

local backends = {}
for _, name in ipairs(F.ORDER) do
  local forced = helpers.fs_backend()
  if (not forced or forced == name) and F.available(name) then
    backends[#backends + 1] = name
  end
end

for _, backend in ipairs(backends) do
  describe("commit (" .. backend .. ")", function()
    local dirs = {}
    local base
    before_each(function()
      base = F.open({
        fs = backend,
        mkdir = function(p)
          mkdir(p)
          return true
        end,
      })
    end)
    -- Reopen after a crash: without locks a journal is a live commit for 30 seconds.
    local function reopen(d)
      commit.now = function()
        return os.time() + 60
      end
      local db, err = flatql.open(d, { fs = base })
      commit.now = os.time
      return db, err
    end
    after_each(function()
      commit.now = os.time
      for _, d in ipairs(dirs) do
        helpers.rmdir(d)
      end
      dirs = {}
    end)
    local function newdir()
      local d = helpers.tmpdir()
      dirs[#dirs + 1] = d
      return d
    end
    local function p(dir, name)
      return dir .. "/" .. name
    end
    local function snapshot(dir)
      local s = {}
      for _, t in ipairs(TABLES) do
        s[t] = read(p(dir, t)) or false
      end
      return s
    end
    local function leftovers(dir)
      local out = {}
      for _, t in ipairs(INTERNAL) do
        if read(p(dir, t)) then
          out[#out + 1] = t
        end
      end
      return out
    end
    local function restore(dir, snap)
      mkdir(p(dir, ".flatql"))
      for t, text in pairs(snap) do
        if text then
          write(p(dir, t), text)
        end
      end
    end
    local function same(a, b)
      for _, t in ipairs(TABLES) do
        if a[t] ~= b[t] then
          return false
        end
      end
      return true
    end

    -- A database with three tables, and a transaction changing, dropping and creating.
    local function setup(dir)
      write(p(dir, "notes.json"), '// mine\n[\n  {"id": 1, "t": "a"},\n  {"id": 2, "t": "b"}\n]\n')
      write(p(dir, "orders.csv"), "id,amount\r\n1,10\r\n")
      local items = { name = "items", rows = { { "id", "n" }, { 1, 5 } } }
      write(p(dir, "shop.xlsx"), workbook.make({ sheets = { items } }))
      local db = assert(flatql.open(dir, { fs = base }))
      assert(db:exec("CREATE TABLE gone (id INTEGER PRIMARY KEY, v TEXT) USING yaml"))
      assert(db:exec("INSERT INTO gone VALUES (1, 'x')"))
      db:close()
    end
    local function change(db)
      db:transaction(function()
        assert(db:exec("UPDATE notes SET t = 'A' WHERE id = 1"))
        assert(db:exec("INSERT INTO orders VALUES (2, 7)"))
        assert(db:exec("INSERT INTO shop.items VALUES (2, 6)"))
        assert(db:exec("CREATE TABLE shop.extra (v TEXT)"))
        assert(db:exec("CREATE DATABASE made USING xlsx"))
        assert(db:exec("CREATE TABLE made.t (v INTEGER)"))
        assert(db:exec("INSERT INTO made.t VALUES (1)"))
        assert(db:exec("DROP TABLE gone"))
        assert(db:exec("CREATE TABLE fresh (id INTEGER PRIMARY KEY, v TEXT)"))
        assert(db:exec("INSERT INTO fresh VALUES (1, 'new')"))
      end)
    end

    for _, three in ipairs({ false, true }) do
      local protocol = three and "three phases" or "rename"
      it(
        "leaves the files before or after a commit, wherever it crashes (" .. protocol .. ")",
        function()
          local dir = newdir()
          setup(dir)
          local before = snapshot(dir)
          local counter = crashing(base, math.huge)
          change(assert(flatql.open(dir, { fs = counter, three_phase = three })))
          local after = snapshot(dir)
          assert.is_false(same(before, after))
          assert.are.same({}, leftovers(dir))
          local n = counter.changes()
          assert(n >= 6, "changes: " .. n)
          local seen = { before = 0, after = 0 }
          for k = 1, n do
            local d = newdir()
            restore(d, before)
            local db = assert(flatql.open(d, { fs = crashing(base, k), three_phase = three }))
            local err = fails(function()
              change(db)
            end)
            assert(err == CRASH or type(err) == "table", tostring(err))
            local db2, oerr = reopen(d)
            assert(db2, oerr and oerr.message)
            local now = snapshot(d)
            if same(now, before) then
              seen.before = seen.before + 1
            else
              assert.are.same(after, now, "crash after change " .. k)
              seen.after = seen.after + 1
            end
            assert.are.same({}, leftovers(d), "crash after change " .. k)
            local t = same(now, after) and "A" or "a"
            assert.are.same({ "1|" .. t, "2|b" }, all(db2, "SELECT * FROM notes"))
          end
          assert(seen.before > 0 and seen.after > 0)
        end
      )
    end

    -- The super-journals left in a directory (none when the backend cannot list).
    local function supers(dir)
      local out = {}
      if base.capabilities().listdir then
        for _, n in ipairs(base.listdir(dir) or {}) do
          if n:find("^%.flatql%-super%-") then
            out[#out + 1] = n
          end
        end
      end
      return out
    end

    for _, three in ipairs({ false, true }) do
      local protocol = three and "three phases" or "rename"
      it(
        "commits two units together, wherever it crashes (super-journal, " .. protocol .. ")",
        function()
          local a, b = newdir(), newdir()
          setup(a)
          write(p(b, "notes.json"), '[\n  {"id": 1, "t": "x"}\n]\n')
          mkdir(p(b, ".flatql")) -- as restore() makes it: the same file operations each run
          local function change2(db)
            assert(db:exec("ATTACH '" .. b .. "' AS b"))
            db:transaction(function()
              assert(db:exec("UPDATE notes SET t = 'A' WHERE id = 1"))
              assert(db:exec("DROP TABLE gone"))
              assert(db:exec("INSERT INTO b.notes VALUES (2, 'y')"))
              assert(db:exec("CREATE TABLE b.fresh (id INTEGER PRIMARY KEY, v TEXT)"))
              assert(db:exec("INSERT INTO b.fresh VALUES (1, 'new')"))
            end)
          end
          local before_a, before_b = snapshot(a), snapshot(b)
          local counter = crashing(base, math.huge)
          change2(assert(flatql.open(a, { fs = counter, three_phase = three })))
          local after_a, after_b = snapshot(a), snapshot(b)
          assert.is_false(same(before_a, after_a))
          assert.is_false(same(before_b, after_b))
          assert.are.same({}, leftovers(a))
          assert.are.same({}, leftovers(b))
          assert.are.same({}, supers(a))
          local n = counter.changes()
          local seen = { before = 0, after = 0 }
          for k = 1, n do
            local da, db_ = newdir(), newdir()
            restore(da, before_a)
            restore(db_, before_b)
            local h = assert(flatql.open(da, { fs = crashing(base, k), three_phase = three }))
            local err = fails(function()
              assert(h:exec("ATTACH '" .. db_ .. "' AS b"))
              h:transaction(function()
                assert(h:exec("UPDATE notes SET t = 'A' WHERE id = 1"))
                assert(h:exec("DROP TABLE gone"))
                assert(h:exec("INSERT INTO b.notes VALUES (2, 'y')"))
                assert(h:exec("CREATE TABLE b.fresh (id INTEGER PRIMARY KEY, v TEXT)"))
                assert(h:exec("INSERT INTO b.fresh VALUES (1, 'new')"))
              end)
            end)
            assert(err == CRASH or type(err) == "table", tostring(err))
            -- Each unit recovers alone, in either order.
            local first, second = da, db_
            if k % 2 == 0 then
              first, second = db_, da
            end
            local r1, e1 = reopen(first)
            assert(r1, e1 and e1.message)
            local r2, e2 = reopen(second)
            assert(r2, e2 and e2.message)
            local now_a, now_b = snapshot(da), snapshot(db_)
            if same(now_a, before_a) then
              assert(same(now_b, before_b), "only one unit committed after change " .. k)
              seen.before = seen.before + 1
            else
              assert.are.same(after_a, now_a, "crash after change " .. k)
              assert.are.same(after_b, now_b, "crash after change " .. k)
              seen.after = seen.after + 1
            end
            assert.are.same({}, leftovers(da), "crash after change " .. k)
            assert.are.same({}, leftovers(db_), "crash after change " .. k)
            assert.are.same({}, supers(da), "crash after change " .. k)
          end
          assert(seen.before > 0 and seen.after > 0)
        end
      )
    end

    -- flatql_fdw (SQL/MED): a server's database is one more unit of the commit. Its path is
    -- in the catalog: the remote directory is the same each run, put back as it was.
    it("commits a flatql_fdw server's database with the rest, wherever it crashes", function()
      local a, b = newdir(), newdir()
      setup(a)
      write(p(b, "notes.json"), '[\n  {"id": 1, "t": "x"}\n]\n')
      mkdir(p(b, ".flatql"))
      do
        local db = assert(flatql.open(a, { fs = base }))
        assert(
          db:exec(
            "CREATE FOREIGN DATA WRAPPER f HANDLER flatql_fdw_handler;"
              .. "CREATE SERVER s FOREIGN DATA WRAPPER f OPTIONS (path '"
              .. b
              .. "');"
              .. "CREATE FOREIGN TABLE rnotes (id INTEGER, t TEXT) SERVER s"
              .. " OPTIONS (table_name 'notes')"
          )
        )
        db:close()
      end
      local function reset(dir, snap)
        restore(dir, snap)
        for t, text in pairs(snap) do
          if not text then
            os.remove(p(dir, t))
          end
        end
      end
      local function change3(h)
        h:transaction(function()
          assert(h:exec("UPDATE notes SET t = 'A' WHERE id = 1"))
          assert(h:exec("INSERT INTO rnotes VALUES (2, 'y')"))
          assert(h:exec("UPDATE rnotes SET t = 'X' WHERE id = 1"))
        end)
      end
      local before_a, before_b = snapshot(a), snapshot(b)
      local counter = crashing(base, math.huge)
      change3(assert(flatql.open(a, { fs = counter })))
      local after_a, after_b = snapshot(a), snapshot(b)
      assert.is_false(same(before_a, after_a))
      assert.is_false(same(before_b, after_b))
      assert.are.same({}, leftovers(b))
      local n = counter.changes()
      local seen = { before = 0, after = 0 }
      for k = 1, n do
        local da = newdir()
        restore(da, before_a)
        reset(b, before_b)
        local h = assert(flatql.open(da, { fs = crashing(base, k) }))
        local err = fails(function()
          change3(h)
        end)
        assert(err == CRASH or type(err) == "table", tostring(err))
        local first, second = da, b
        if k % 2 == 0 then
          first, second = b, da
        end
        local r1, e1 = reopen(first)
        assert(r1, e1 and e1.message)
        local r2, e2 = reopen(second)
        assert(r2, e2 and e2.message)
        local now_a, now_b = snapshot(da), snapshot(b)
        if same(now_a, before_a) then
          assert(same(now_b, before_b), "only one unit committed after change " .. k)
          seen.before = seen.before + 1
        else
          assert.are.same(after_a, now_a, "crash after change " .. k)
          assert.are.same(after_b, now_b, "crash after change " .. k)
          seen.after = seen.after + 1
        end
        assert.are.same({}, leftovers(da), "crash after change " .. k)
        assert.are.same({}, leftovers(b), "crash after change " .. k)
      end
      assert(seen.before > 0 and seen.after > 0)
    end)

    it("undoes every unit of a commit when one unit's 4a fails", function()
      local a, b = newdir(), newdir()
      setup(a)
      write(p(b, "orders.csv"), "id\r\n1\r\n")
      local before_a, before_b = snapshot(a), snapshot(b)
      local function held(op, path)
        return op == "rename" and path == p(b, "orders.csv")
      end
      local db =
        assert(flatql.open(a, { fs = crashing(base, math.huge, held), three_phase = true }))
      assert(db:exec("ATTACH '" .. b .. "' AS b"))
      local err = fails(function()
        db:transaction(function()
          assert(db:exec("UPDATE notes SET t = 'A' WHERE id = 1"))
          assert(db:exec("INSERT INTO b.orders VALUES (2)"))
        end)
      end)
      assert.are.equal("BUSY", err.code)
      assert.is_true(same(before_a, snapshot(a)))
      assert.is_true(same(before_b, snapshot(b)))
      assert.are.same({}, leftovers(a))
      assert.are.same({}, leftovers(b))
      assert.are.same({}, supers(a))
      assert.are.same({ "1|a", "2|b" }, all(db, "SELECT * FROM notes"))
      assert.are.same({ "1" }, all(db, "SELECT * FROM b.orders"))
    end)

    it("undoes a three-phase commit whose 4a fails, and one that crashed while undoing", function()
      local dir = newdir()
      setup(dir)
      local before = snapshot(dir)
      local function held(op, path)
        return op == "rename" and path:find("orders%.csv$") ~= nil
      end
      local db =
        assert(flatql.open(dir, { fs = crashing(base, math.huge, held), three_phase = true }))
      local err = fails(function()
        change(db)
      end)
      assert.are.equal("BUSY", err.code)
      assert.truthy(err.message:find("in use by another program", 1, true))
      assert.is_true(same(before, snapshot(dir)))
      assert.are.same({}, leftovers(dir))
      assert.are.same({ "1|a", "2|b" }, all(db, "SELECT * FROM notes"))
      -- Crash while moving the files back: the marker says to undo, not to finish.
      local counter = crashing(base, math.huge, held)
      local db2 = assert(flatql.open(dir, { fs = counter, three_phase = true }))
      fails(function()
        change(db2)
      end)
      -- tmps, journal, 4a until orders.csv, the marker, the moves back, ...: a crash
      -- before the marker is a commit that had not failed yet, finished by recovery.
      local undoing, log = counter.changes()
      local marker
      for k, path in ipairs(log) do
        if path:find("%.flatql%-rollback$") and not marker then
          marker = k
        end
      end
      assert(marker, "no rollback marker written")
      for k = marker, undoing do
        local d = newdir()
        restore(d, before)
        local db3 = assert(flatql.open(d, { fs = crashing(base, k, held), three_phase = true }))
        fails(function()
          change(db3)
        end)
        assert(reopen(d))
        assert(same(before, snapshot(d)), "crash after change " .. k)
        assert.are.same({}, leftovers(d), "crash after change " .. k)
      end
    end)

    local function journal(dir, files, time)
      local out = {}
      for i, f in ipairs(files) do
        out[i] = ('{"op": "%s", "path": "%s"%s}'):format(
          f[1],
          f[2],
          f[3] and (', "size": ' .. f[3]) or ""
        )
      end
      write(
        p(dir, ".flatql-journal"),
        ('{"flatql": "journal", "version": 1, "time": %d, "files": [%s], "end": true}'):format(
          time or 0,
          table.concat(out, ", ")
        )
      )
    end

    it("finishes a journal's commit; stops at a tmp of the wrong size", function()
      local dir = newdir()
      write(p(dir, "t.json"), '[{"a": 1}]')
      write(p(dir, ".t.json.flatql-tmp"), '[{"a": 2}]')
      journal(dir, { { "write", "t.json", 10 } })
      local db = assert(flatql.open(dir, { fs = base }))
      assert.are.same({ "2" }, all(db, "SELECT a FROM t"))
      assert.is_nil(read(p(dir, ".flatql-journal")))
      write(p(dir, ".t.json.flatql-tmp"), '[{"a": 3}')
      journal(dir, { { "write", "t.json", 10 } })
      local _, err = flatql.open(dir, { fs = base })
      err = assert(err)
      assert.are.equal("CORRUPT", err.code)
      assert.truthy(err.message:find("power loss", 1, true))
      assert.are.equal('[{"a": 2}]', read(p(dir, "t.json")))
    end)

    it("drops a journal cut short while written: nothing was applied", function()
      local dir = newdir()
      write(p(dir, "t.json"), '[{"a": 1}]')
      write(p(dir, ".t.json.flatql-tmp"), '[{"a": 2}]')
      write(p(dir, ".flatql-journal"), '{"flatql": "journal", "version": 1, "files": [{"op": "wr')
      local db = assert(flatql.open(dir, { fs = base }))
      assert.are.same({ "1" }, all(db, "SELECT a FROM t"))
      assert.is_nil(read(p(dir, ".flatql-journal")))
    end)

    it("refuses to recover with a read-only handle", function()
      local dir = newdir()
      write(p(dir, "t.json"), '[{"a": 1}]')
      journal(dir, { { "remove", "t.json" } })
      local _, err = flatql.open(dir, { fs = base, readonly = true })
      err = assert(err)
      assert.are.equal("READONLY_RECOVERY", err.code)
      assert.is_nil(read(p(dir, ".flatql-lock")))
      assert(flatql.open(dir, { fs = base }))
      assert.is_nil(read(p(dir, "t.json")))
    end)

    it("takes a fresh journal for a live commit without locks", function()
      local dir = newdir()
      write(p(dir, "t.json"), '[{"a": 1}]')
      journal(dir, {}, os.time())
      local db, err = flatql.open(dir, { fs = base })
      if base.capabilities().lock then
        assert(db, err and err.message) -- nobody holds the lock: a crashed commit
      else
        assert.are.equal("BUSY", assert(err).code)
      end
    end)

    describe("concurrency", function()
      local dir
      before_each(function()
        dir = newdir()
        write(p(dir, "notes.json"), '[\n  {"id": 1, "t": "a"}\n]\n')
        write(p(dir, "orders.csv"), "id\r\n1\r\n")
      end)

      it(
        "REPEATABLE READ: what a transaction read must not have changed (BUSY_SNAPSHOT)",
        function()
          local db1 = assert(flatql.open(dir, { fs = base }))
          local db2 = assert(flatql.open(dir, { fs = base }))
          local err = fails(function()
            db1:transaction(function()
              assert.are.same({ "1" }, all(db1, "SELECT count(*) FROM notes"))
              assert(db2:exec("INSERT INTO notes VALUES (2, 'b')"))
              assert.are.same({ "1" }, all(db1, "SELECT count(*) FROM notes")) -- fixed
              assert(db1:exec("INSERT INTO orders VALUES (2)"))
            end)
          end)
          assert.are.equal("BUSY_SNAPSHOT", err.code)
          assert.are.equal(
            "notes.json was changed by another process since this transaction read it: retry",
            err.message
          )
          assert.are.equal("id\r\n1\r\n", read(p(dir, "orders.csv")))
          local tries = 0
          db1:transaction(function()
            tries = tries + 1
            local n = all(db1, "SELECT count(*) FROM notes")[1]
            if tries == 1 then
              assert(db2:exec("INSERT INTO notes VALUES (3, 'c')"))
            end
            assert(db1:exec("INSERT INTO orders VALUES (?)", { tonumber(n) + 10 }))
          end, { retry = 1 })
          assert.are.equal(2, tries)
          assert.are.same({ "1", "13" }, all(db1, "SELECT id FROM orders"))
        end
      )

      it("READ COMMITTED: each statement reads what is committed; writes still checked", function()
        local db1 = assert(flatql.open(dir, { fs = base, isolation_level = "read committed" }))
        local db2 = assert(flatql.open(dir, { fs = base }))
        db1:transaction(function()
          assert.are.same({ "1" }, all(db1, "SELECT count(*) FROM notes"))
          assert(db2:exec("INSERT INTO notes VALUES (2, 'b')"))
          assert.are.same({ "2" }, all(db1, "SELECT count(*) FROM notes"))
          assert(db1:exec("INSERT INTO orders VALUES (2)"))
        end)
        assert.are.equal("id\r\n1\r\n2\r\n", read(p(dir, "orders.csv")))
        local err = fails(function()
          db1:transaction(function()
            assert(db1:exec("INSERT INTO orders VALUES (3)"))
            assert(db2:exec("INSERT INTO orders VALUES (4)"))
          end)
        end)
        assert.are.equal("BUSY_SNAPSHOT", err.code)
        assert.are.same({ "1", "2", "4" }, all(db1, "SELECT id FROM orders"))
        if not F.open({ fs = backend }).capabilities().lock then
          -- SERIALIZABLE locks: without locks it reads, and refuses to write.
          local db3 = assert(flatql.open(dir, { fs = base, isolation_level = "serializable" }))
          assert.are.same({ "3" }, all(db3, "SELECT count(*) FROM orders"))
          local _, werr = db3:exec("INSERT INTO orders VALUES (9)")
          werr = assert(werr)
          assert.truthy(werr.message:find("serializable", 1, true))
        end
      end)

      it("sees an editor's change, and does not write over it", function()
        local db = assert(flatql.open(dir, { fs = base }))
        assert.are.same({ "a" }, all(db, "SELECT t FROM notes"))
        write(p(dir, "notes.json"), '[\n  {"id": 1, "t": "edited"}\n]\n')
        assert.are.same({ "edited" }, all(db, "SELECT t FROM notes"))
        local err = fails(function()
          db:transaction(function()
            assert(db:exec("UPDATE notes SET t = 'mine'"))
            write(p(dir, "notes.json"), '[\n  {"id": 1, "t": "edited again"}\n]\n')
          end)
        end)
        assert.are.equal("BUSY_SNAPSHOT", err.code)
        assert.are.equal('[\n  {"id": 1, "t": "edited again"}\n]\n', read(p(dir, "notes.json")))
      end)

      do
        it("waits for another process's commit lock (busy_timeout), else BUSY", function()
          if not F.open({ fs = backend }).capabilities().lock then
            return
          end
          local lockpath = p(dir, ".flatql-lock")
          local child = helpers.spawn(([[
            local fs = require("flatql.fs").open({ fs = %q })
            assert(fs.lock(%q, "exclusive"))
            print("locked")
            io.stdout:flush()
            fs.sleep(400)
            fs.unlock(%q)
          ]]):format(backend, lockpath, lockpath))
          assert.are.equal("locked", child.line())
          local db = assert(flatql.open(dir, { fs = base }))
          local ok, err = db:exec("INSERT INTO orders VALUES (2)")
          assert.is_nil(ok)
          err = assert(err)
          assert.are.equal("BUSY", err.code)
          assert.are.equal("database is locked", err.message)
          local db2 = assert(flatql.open(dir, { fs = base, busy_timeout = 10000 }))
          assert(db2:exec("INSERT INTO orders VALUES (3)"))
          child.close()
          assert.are.equal("id\r\n1\r\n3\r\n", read(p(dir, "orders.csv")))
        end)

        -- A child that opens the database, runs sql (a transaction it leaves open), says
        -- "ready" and ends the transaction after ms.
        local function holder(sql, ms)
          return helpers.spawn(([[
            local flatql = require("flatql")
            local db = assert(flatql.open(%q, { fs = %q }))
            for stmt in (%q):gmatch("[^;]+") do
              assert(db:exec(stmt))
            end
            print("ready")
            io.stdout:flush()
            require("flatql.fs").open({ fs = %q }).sleep(%d)
            assert(db:exec("COMMIT"))
          ]]):format(dir, backend, sql, backend, ms))
        end

        it("SERIALIZABLE: a reader's SHARED lock holds a commit back until it ends", function()
          if not F.open({ fs = backend }).capabilities().lock then
            return
          end
          local child =
            holder("BEGIN ISOLATION LEVEL SERIALIZABLE; SELECT count(*) FROM notes", 400)
          assert.are.equal("ready", child.line())
          local db = assert(flatql.open(dir, { fs = base }))
          local _, err = db:exec("INSERT INTO orders VALUES (2)")
          assert.are.equal("BUSY", assert(err).code)
          assert.are.equal("id\r\n1\r\n", read(p(dir, "orders.csv")))
          local db2 = assert(flatql.open(dir, { fs = base, busy_timeout = 10000 }))
          assert(db2:exec("INSERT INTO orders VALUES (3)"))
          child.close()
          assert.are.equal("id\r\n1\r\n3\r\n", read(p(dir, "orders.csv")))
        end)

        it("SERIALIZABLE: one writer (RESERVED) at a time; readers go on", function()
          if not F.open({ fs = backend }).capabilities().lock then
            return
          end
          local child = holder("BEGIN IMMEDIATE; INSERT INTO orders VALUES (5)", 400)
          assert.are.equal("ready", child.line())
          local db = assert(flatql.open(dir, { fs = base, isolation_level = "serializable" }))
          assert(db:exec("BEGIN"))
          assert.are.same({ "1" }, all(db, "SELECT count(*) FROM orders"))
          local _, err = db:exec("INSERT INTO notes VALUES (2, 'b')")
          assert.are.equal("BUSY", assert(err).code)
          assert(db:exec("ROLLBACK"))
          child.close()
          assert.are.equal("id\r\n1\r\n5\r\n", read(p(dir, "orders.csv")))
          -- Now nobody holds a lock: a SERIALIZABLE transaction writes and commits.
          assert(db:exec("BEGIN; INSERT INTO notes VALUES (2, 'b'); COMMIT"))
          assert.are.same({ "2" }, all(db, "SELECT count(*) FROM notes"))
        end)

        it("tells a live commit's journal from a crashed one's", function()
          if not F.open({ fs = backend }).capabilities().lock then
            return
          end
          local lockpath = p(dir, ".flatql-lock")
          write(p(dir, ".orders.csv.flatql-tmp"), "id\r\n9\r\n")
          journal(dir, { { "write", "orders.csv", 7 } }, os.time())
          local child = helpers.spawn(([[
            local fs = require("flatql.fs").open({ fs = %q })
            assert(fs.lock(%q, "exclusive"))
            print("locked")
            io.stdout:flush()
            fs.sleep(500)
          ]]):format(backend, lockpath))
          assert.are.equal("locked", child.line())
          local _, err = flatql.open(dir, { fs = base })
          assert.are.equal("BUSY", assert(err).code)
          child.close() -- the process ends without finishing: its lock goes with it
          local db = assert(flatql.open(dir, { fs = base }))
          assert.are.same({ "9" }, all(db, "SELECT id FROM orders"))
        end)
      end
    end)
  end)
end
