-- Backups of upgrades and their restore (design 16.8, 2b X6): the files an upgrade
-- rewrites kept beside them by the upgrade's own commit, flatql.backups, backup_keep,
-- db:restore_backup and what opening does after one; a crash anywhere in an upgrade's or
-- a restore's commit leaves the files, the backups and their records before or after it.
-- The extension is spec/fixtures/versions' vkit (key:value lines in 1.0, key=value in 2.0).
local flatql = require("flatql")
local F = require("flatql.fs")
local commit = require("flatql.commit")
local helpers = require("spec.helpers")

local unpack = rawget(table, "unpack") or rawget(_G, "unpack")

local V = "spec/fixtures/versions"
local CRASH = "crash (spec)"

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

local function messages(db)
  local out = {}
  for i, ev in ipairs(db:events()) do
    out[i] = ev.kind .. ": " .. ev.message
  end
  return out
end

-- db:restore_backup's error.
local function refused(db, id)
  local ok, err = db:restore_backup(id)
  assert.is_nil(ok)
  ---@cast err flatql.Error
  return err
end

-- 2026-12-08 12:00:00 UTC
local function clock()
  return 1796731200000
end

describe("backups", function()
  local dir
  before_each(function()
    dir = helpers.tmpdir()
  end)
  after_each(function()
    helpers.rmdir(dir)
  end)

  local function open(code, opts)
    opts = opts or {}
    opts.extension_path = { V .. "/" .. code }
    opts.clock = clock
    return assert(flatql.open(dir, opts))
  end

  local function setup()
    write(dir .. "/data.vk", "a:x\ndrop:y\n")
    local db = open("v1")
    assert(db:exec("CREATE EXTENSION vkit"))
    assert(db:exec("CREATE TABLE kv (k TEXT, v TEXT) USING vk"))
    assert(db:exec("INSERT INTO kv VALUES ('q', 'w')"))
    db:close()
  end

  it("keeps the files an upgrade rewrote, recorded in flatql.backups", function()
    setup()
    local db = open("v2")
    assert.are.equal("a=X\n", read(dir .. "/data.vk"))
    assert.are.equal("a:x\ndrop:y\n", read(dir .. "/.flatql/backup/.data.vk.flatql-backup-1"))
    assert.are.equal("q:w\n", read(dir .. "/.flatql/backup/.kv.vk.flatql-backup-1"))
    assert.are.same({
      '1|vkit|1.0|2.0|2026-12-08 12:00:00|[{"file": "data.vk", "bytes": 11}, {"file": "kv.vk", '
        .. '"bytes": 4}]|false',
    }, all(db, "SELECT * FROM flatql.backups"))
    -- Not tables.
    assert.are.same(
      { "data", "kv" },
      all(db, "SELECT name FROM flatql.table_list WHERE schema = 'main'")
    )
  end)

  it("keeps a subdirectory database's under its path, a single file's in its own", function()
    setup()
    local db = open("v1")
    assert(db:exec("CREATE DATABASE sub"))
    assert(db:exec("CREATE TABLE sub.t (k TEXT, v TEXT) USING vk"))
    assert(db:exec("INSERT INTO sub.t VALUES ('s', 'u')"))
    db:close()
    open("v2"):close()
    assert.are.equal("s:u\n", read(dir .. "/.flatql/backup/sub/.t.vk.flatql-backup-1"))
    assert.are.equal("s=U\n", read(dir .. "/sub/t.vk"))
    -- A single file with its own declarations.
    local one = helpers.tmpdir()
    write(one .. "/f.vk", "a:b\n")
    helpers.mkdir(one .. "/.f.vk.flatql")
    write(one .. "/.f.vk.flatql/extensions.json", '[{"extname": "vkit", "extversion": "1.0"}]\n')
    assert(flatql.open(one .. "/f.vk", { extension_path = { V .. "/v2" } })):close()
    assert.are.equal("a=B\n", read(one .. "/f.vk"))
    assert.are.equal("a:b\n", read(one .. "/.f.vk.flatql/backup/.f.vk.flatql-backup-1"))
    helpers.rmdir(one)
  end)

  it("keeps them beside the files where backup/ cannot be made", function()
    setup()
    local db = assert(flatql.open(dir, { fs = "stdlib", extension_path = { V .. "/v2" } }))
    assert.are.same({ "q|W" }, all(db, "SELECT * FROM kv"))
    assert.are.equal("q:w\n", read(dir .. "/.kv.vk.flatql-backup-1"))
    assert(db:restore_backup(1))
    assert.are.equal("q:w\n", read(dir .. "/kv.vk"))
  end)

  it("writes none when the upgrade rolls back", function()
    setup()
    local db = open("v2", { extension_upgrade = "manual" })
    assert(db:exec("BEGIN; ALTER EXTENSION vkit UPDATE; ROLLBACK"))
    assert.is_nil(read(dir .. "/.flatql/backup/.data.vk.flatql-backup-1"))
    assert.are.same({}, all(db, "SELECT * FROM flatql.backups"))
  end)

  it(
    "restores one: the files as they were, the version back, no automatic upgrade again",
    function()
      setup()
      local db = open("v2")
      assert(db:exec("INSERT INTO kv VALUES ('later', 'gone')"))
      messages(db)
      assert(db:restore_backup(1))
      assert.are.same({
        "notice: backup 1 restored: extension vkit's data is of version 1.0 again (data.vk, kv.vk)",
      }, messages(db))
      assert.are.equal("a:x\ndrop:y\n", read(dir .. "/data.vk"))
      assert.are.equal("q:w\n", read(dir .. "/kv.vk"))
      assert.are.same({ "1|true" }, all(db, "SELECT id, restored FROM flatql.backups"))
      local why = "extension vkit: its upgrade from 1.0 to 2.0 was undone (backup 1 restored), so "
        .. "it is not upgraded again by itself (ALTER EXTENSION vkit UPDATE)"
      local ok, err = db:exec("SELECT * FROM kv")
      assert.is_nil(ok)
      ---@cast err flatql.Error
      assert.are.equal("table kv needs extension vkit: " .. why, err.message)
      assert.are.equal("backup 1 was restored already", refused(db, 1).message)
      db:close()
      -- Opened again with the same code: it waits.
      local db2 = open("v2")
      assert.are.same({}, messages(db2))
      assert.are.equal("a:x\ndrop:y\n", read(dir .. "/data.vk"))
      assert.are.same(
        { "vkit|1.0|pending_upgrade" },
        all(db2, "SELECT extname, extversion, state FROM flatql.extension_status")
      )
      db2:close()
      -- With the old code, as before the upgrade.
      assert.are.same({ "a|x", "drop|y" }, all(open("v1"), "SELECT * FROM data"))
      -- Asked for, the upgrade runs again (and is backed up again).
      local db3 = open("v2")
      assert(db3:exec("ALTER EXTENSION vkit UPDATE"))
      assert.are.same({ "q|W" }, all(db3, "SELECT * FROM kv"))
      assert.are.same({ "1|true", "2|false" }, all(db3, "SELECT id, restored FROM flatql.backups"))
    end
  )

  it("refuses a backup that does not match the data", function()
    setup()
    local db = open("v2")
    assert.are.equal("no such backup: 7", refused(db, 7).message)
    os.remove(dir .. "/.flatql/backup/.kv.vk.flatql-backup-1")
    local err = refused(db, 1)
    assert.are.equal("IOERR", err.code)
    assert.are.equal("backup 1: .flatql/backup/.kv.vk.flatql-backup-1 is missing", err.message)
    assert.are.equal("a=X\n", read(dir .. "/data.vk")) -- nothing restored
    db:close()
    -- Back to 1.0 through the downgrade (backup 2): backup 1 is of data now gone.
    local old = open("v1")
    assert(old:exec("ALTER EXTENSION vkit UPDATE"))
    assert.are.equal(
      "backup 1 is of extension vkit's data of version 1.0, before its upgrade to 2.0; the data "
        .. "is now of version 1.0",
      refused(old, 1).message
    )
    local ro = open("v1", { readonly = true })
    assert.are.equal("READONLY", refused(ro, 2).code)
  end)

  it("keeps backup_keep backups per extension", function()
    setup()
    local db = open("v1")
    assert(db:exec("PRAGMA backup_keep = 1"))
    assert.are.same({ "1" }, all(db, "PRAGMA backup_keep"))
    db:close()
    open("v2"):close() -- backup 1
    local old = open("v1")
    assert(old:exec("ALTER EXTENSION vkit UPDATE")) -- backup 2; 1 goes
    assert.are.same(
      { "2|2.0|1.0" },
      all(old, "SELECT id, from_version, to_version FROM flatql.backups")
    )
    assert.is_nil(read(dir .. "/.flatql/backup/.data.vk.flatql-backup-1"))
    assert.are.equal("a=X\n", read(dir .. "/.flatql/backup/.data.vk.flatql-backup-2"))
    assert(old:exec("PRAGMA backup_keep = 0"))
    old:close()
    local db2 = open("v2") -- no backup
    assert.are.same({ "2" }, all(db2, "SELECT id FROM flatql.backups"))
    assert.are.same(
      { "notice: extension vkit upgraded from 1.0 to 2.0 (tables: kv, data)" },
      messages(db2)
    )
  end)
end)

-- A crash after any file operation (commit_spec's crashing fs).
local function crashing(base, n)
  local w = {}
  for k, v in pairs(base) do
    w[k] = v
  end
  local count = 0
  for _, op in ipairs({ "write", "remove", "rename", "replace", "mkdir", "rmdir" }) do
    local f = base[op]
    w[op] = function(path, ...)
      if count >= n then
        return nil, "crashed", "io"
      end
      local r = { f(path, ...) }
      count = count + 1
      if count == n then
        error(CRASH, 0)
      end
      return unpack(r, 1, 3)
    end
  end
  w.changes = function()
    return count
  end
  return w
end

local backends = {}
for _, name in ipairs(F.ORDER) do
  local forced = helpers.fs_backend()
  if
    (not forced or forced == name)
    and F.available(name)
    and F.open({ fs = name }).capabilities().listdir
  then
    backends[#backends + 1] = name
  end
end

local FILES = {
  "data.vk",
  "kv.vk",
  ".flatql/extensions.json",
  ".flatql/backups.json",
  ".flatql/backup/.data.vk.flatql-backup-1",
  ".flatql/backup/.kv.vk.flatql-backup-1",
}

for _, backend in ipairs(backends) do
  describe("an upgrade's backup and its restore (" .. backend .. ")", function()
    local dirs = {}
    after_each(function()
      commit.now = os.time
      for _, d in ipairs(dirs) do
        helpers.rmdir(d)
      end
      dirs = {}
    end)
    local function snapshot(d)
      local s = {}
      for _, f in ipairs(FILES) do
        s[f] = read(d .. "/" .. f) or false
      end
      return s
    end
    local function open(d, code, fs)
      return flatql.open(d, { fs = fs, extension_path = { V .. "/" .. code }, clock = clock })
    end
    -- Reopen after a crash: without locks a journal is a live commit for 30 seconds.
    local function reopen(d, base)
      commit.now = function()
        return os.time() + 60
      end
      local db, err = open(d, "v1", base)
      commit.now = os.time
      return assert(db, err and err.message)
    end
    local function setup(base)
      local d = helpers.tmpdir()
      dirs[#dirs + 1] = d
      write(d .. "/data.vk", "a:x\n")
      local db = assert(open(d, "v1", base))
      assert(db:exec("CREATE EXTENSION vkit"))
      assert(db:exec("CREATE TABLE kv (k TEXT, v TEXT) USING vk"))
      assert(db:exec("INSERT INTO kv VALUES ('q', 'w')"))
      db:close()
      return d
    end

    -- step(d, fs): the change, run with that fs; states: the snapshots it may leave.
    local function each_crash(prepare, step)
      local base = F.open({ fs = backend })
      local d0 = prepare(base)
      local before = snapshot(d0)
      local counter = crashing(base, math.huge)
      step(d0, counter)
      local after = snapshot(d0)
      assert.are_not.same(before, after)
      local seen = { before = 0, after = 0 }
      for k = 1, counter.changes() do
        local d = prepare(base)
        pcall(step, d, crashing(base, k))
        reopen(d, base):close()
        local now = snapshot(d)
        if not pcall(assert.are.same, before, now) then
          assert.are.same(after, now, "crash after change " .. k)
          seen.after = seen.after + 1
        else
          seen.before = seen.before + 1
        end
      end
      assert(seen.before > 0 and seen.after > 0)
    end

    it("leaves the data and its backup both before or both after an upgrade", function()
      each_crash(setup, function(d, fs)
        local db = assert(open(d, "v2", fs))
        assert(db:exec("SELECT 1")) -- the automatic upgrade ran in open
      end)
    end)

    it("leaves a restore all done or not at all", function()
      each_crash(function(base)
        local d = setup(base)
        assert(open(d, "v2", base)):close()
        return d
      end, function(d, fs)
        local db = assert(open(d, "v2", fs))
        assert(db:restore_backup(1))
      end)
    end)
  end)
end
