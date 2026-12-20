-- Sequences on disk (sequence.lua): a value nextval hands out is committed at once, in
-- .flatql/sequence_values.json alone, whatever the transaction around it does; two handles
-- never get the same value; the lock a transaction holds is kept.
local flatql = require("flatql")
local F = require("flatql.fs")
local lockfile = require("flatql.fs.lockfile")
local helpers = require("spec.helpers")

local function read(path)
  local f = io.open(path, "rb")
  if not f then
    return nil
  end
  local s = f:read("*a")
  f:close()
  return s
end

local function one(db, sql)
  local row = db:rows(sql)()
  return row and row[1]
end

local function mkdir(path)
  assert(os.execute((helpers.windows and 'mkdir "%s"' or "mkdir -p '%s'"):format(path)))
end

local backends = {}
for _, name in ipairs(F.ORDER) do
  local forced = helpers.fs_backend()
  if (not forced or forced == name) and F.available(name) then
    backends[#backends + 1] = name
  end
end

for _, backend in ipairs(backends) do
  describe("sequences on disk (" .. backend .. ")", function()
    local dir, opts
    before_each(function()
      dir = helpers.tmpdir()
      opts = { fs = backend }
      if backend == "stdlib" then
        opts.mkdir = function(p)
          mkdir(p)
          return true
        end
      end
    end)
    after_each(function()
      helpers.rmdir(dir)
    end)

    it("keeps a value nextval gave when the transaction rolls back", function()
      local db = assert(flatql.open(dir, opts))
      assert(db:exec("CREATE TABLE t (a); CREATE SEQUENCE s"))
      assert(db:exec("BEGIN; INSERT INTO t VALUES (1)"))
      assert.are.equal(1, one(db, "SELECT nextval('s')"))
      -- Committed already: another handle sees it, before the transaction ends.
      local other = assert(flatql.open(dir, opts))
      assert.are.equal(2, one(other, "SELECT nextval('s')"))
      assert(db:exec("ROLLBACK"))
      assert.are.equal(0, one(db, "SELECT count(*) FROM t"))
      assert.are.equal(3, one(db, "SELECT nextval('s')"))
      assert.matches(
        '"last_value": 3, "is_called": true',
        assert(read(dir .. "/.flatql/sequence_values.json")),
        1,
        true
      )
      -- The definition is the transaction's: a sequence made in one rolled back is gone.
      assert(db:exec("BEGIN; CREATE SEQUENCE u"))
      assert.are.equal(1, one(db, "SELECT nextval('u')"))
      assert(db:exec("ROLLBACK"))
      assert.has_error(function()
        one(db, "SELECT nextval('u')")
      end)
    end)

    it("gives two handles different values, a cache a block of them each", function()
      local a = assert(flatql.open(dir, opts))
      assert(a:exec("CREATE SEQUENCE s CACHE 3"))
      local b = assert(flatql.open(dir, opts))
      local got = {
        one(a, "SELECT nextval('s')"),
        one(b, "SELECT nextval('s')"),
        one(a, "SELECT nextval('s')"),
        one(b, "SELECT nextval('s')"),
      }
      assert.are.same({ 1, 4, 2, 5 }, got)
      assert.are.equal(2, one(a, "SELECT currval('s')"))
      -- ALTER ... RESTART, committed, makes a new entry: every handle's cache of the old
      -- one goes (PostgreSQL's init_sequence on a new relfilenumber, sequence.c:1181).
      assert(a:exec("ALTER SEQUENCE s RESTART WITH 10"))
      assert.are.equal(10, one(a, "SELECT nextval('s')"))
      assert.are.equal(13, one(b, "SELECT nextval('s')"))
      assert.are.equal(11, one(a, "SELECT nextval('s')"))
      assert.are.equal(11, one(a, "SELECT currval('s')"))
    end)

    it("keeps a value from a database that is opened again", function()
      local db = assert(flatql.open(dir, opts))
      assert(db:exec("CREATE SEQUENCE s INCREMENT BY 10"))
      assert.are.equal(1, one(db, "SELECT nextval('s')"))
      db:close()
      db = assert(flatql.open(dir, opts))
      assert.are.equal(11, one(db, "SELECT nextval('s')"))
      assert.are.equal(11, one(db, "SELECT last_value FROM flatql.sequence_list"))
    end)
  end)
end

describe("a commit inside a transaction (lockfile.downgrade)", function()
  -- Locks of a fake backend: byte ranges taken and released.
  local function prim()
    local held = {}
    return {
      held = held,
      open = function()
        return {}
      end,
      lock = function(_, exclusive, start)
        held[start] = exclusive and "x" or "s"
        return true
      end,
      unlock = function(_, start)
        held[start] = nil
      end,
    }
  end

  it("goes back from EXCLUSIVE to the level held before", function()
    local p = prim()
    local lm = lockfile.new(p)
    assert(lm.lock("k", "k", "reserved"))
    assert(lm.lock("k", "k", "exclusive"))
    assert(lm.downgrade("k", "reserved"))
    assert.are.same({ shared = true, reserved = true, exclusive = false }, lm.held("k"))
    assert.are.same({ [1] = "x", [2] = "s" }, p.held) -- RESERVED, SHARED; PENDING gone
    assert(lm.lock("k", "k", "exclusive"))
    assert(lm.downgrade("k", "shared"))
    assert.are.same({ shared = true, reserved = false, exclusive = false }, lm.held("k"))
    assert(lm.lock("k", "k", "exclusive"))
    assert(lm.downgrade("k", nil))
    assert.are.same({ shared = false, reserved = false, exclusive = false }, lm.held("k"))
    assert.are.same({}, p.held)
  end)
end)
