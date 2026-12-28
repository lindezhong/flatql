-- The fs backends (ARCHITECTURE.md#fs-backends): every one available here (or the one
-- FLATQL_FS names) passes the same cases; what a backend cannot do it says, as nil and
-- "unsupported", and capabilities() agrees. Locks are checked against another process
-- (POSIX locks never conflict within one).
local F = require("flatql.fs")
local helpers = require("spec.helpers")

local SEP = helpers.windows and "\\" or "/"

local backends = {}
for _, name in ipairs(F.ORDER) do
  local forced = helpers.fs_backend()
  if (not forced or forced == name) and F.available(name) then
    backends[#backends + 1] = name
  end
end

describe("fs", function()
  it("has a backend", function()
    assert.is_true(#backends > 0)
    assert.is_true(F.available("stdlib"))
    assert.has_error(function()
      F.open({ fs = "nope" })
    end)
  end)

  it("loads its FFI backend after other code declared the same C functions", function()
    if helpers.runtime() ~= "jit" or helpers.windows then
      return
    end
    local out = helpers.child([[
      local ffi = require("ffi")
      ffi.cdef("int open(const char *, int, ...); int fsync(int); struct dirent { int x; };"
        .. " typedef struct { long tv_sec; long tv_nsec; } timespec_t;")
      local fs = require("flatql.fs").open({ fs = "ffi" })
      io.write(fs.name, " ", fs.exists("README.md"), " ", tostring(fs.sync("README.md")))
    ]])
    assert.are.equal("ffi file true", out)
  end)

  it("lets a caller add mkdir and listdir", function()
    local made = {}
    local fs = F.open({
      fs = "stdlib",
      mkdir = function(p)
        made[#made + 1] = p
        return true
      end,
      listdir = function()
        return nil, "cannot"
      end,
    })
    assert.is_true(fs.capabilities().mkdir)
    assert.is_true(fs.mkdir("x"))
    assert.are.same({ "x" }, made)
    local ok, err, kind = fs.listdir(".")
    assert.is_nil(ok)
    assert.are.equal("cannot", err)
    assert.are.equal("io", kind)
  end)
end)

for _, name in ipairs(backends) do
  describe("fs backend " .. name, function()
    local fs, dir, caps
    before_each(function()
      fs = F.open({ fs = name })
      caps = fs.capabilities()
      dir = helpers.tmpdir()
    end)
    after_each(function()
      helpers.rmdir(dir)
    end)
    local function p(...)
      return table.concat({ dir, ... }, SEP)
    end

    it("reads and writes files whole, bytes as they are", function()
      local data = "line 1\r\nline 2\n\0\255 end"
      assert.is_true(fs.write(p("a.txt"), data))
      assert.are.equal(data, fs.read(p("a.txt")))
      assert.is_true(fs.write(p("a.txt"), ""))
      assert.are.equal("", fs.read(p("a.txt")))
      local ok, _, kind = fs.read(p("missing"))
      assert.is_nil(ok)
      assert.are.equal("notfound", kind)
    end)

    it("makes a temporary file, read and written anywhere, of which nothing is left", function()
      local f, err = fs.tempfile()
      if not f and helpers.windows and name ~= "ffi" then
        return -- (C's tmpfile() may want to write to the root directory there)
      end
      f = assert(f, err)
      local g = assert(fs.tempfile())
      local data = "line 1\r\nline 2\n\0\255\26 end"
      assert.is_true(f.append(data))
      assert.is_true(g.append("other"))
      assert.are.equal("line 2", f.read(8, 6))
      assert.is_true(f.append(("x"):rep(100000)))
      assert.are.equal(data .. "xx", f.read(0, #data + 2))
      assert.are.equal("xxx", f.read(#data + 99997, 10))
      assert.are.equal("other", g.read(0, 5))
      f.close()
      g.close()
    end)

    it("knows files from directories", function()
      fs.write(p("f"), "x")
      assert.are.equal("file", fs.exists(p("f")))
      assert.are.equal("directory", fs.exists(dir))
      assert.is_nil(fs.exists(p("missing")))
      assert.is_nil(fs.exists(p("missing", "deeper")))
    end)

    it("renames, replaces and removes", function()
      fs.write(p("a"), "A")
      assert.is_true(fs.rename(p("a"), p("b")))
      assert.is_nil(fs.exists(p("a")))
      assert.are.equal("A", fs.read(p("b")))
      fs.write(p("tmp"), "new")
      if caps.atomic_replace then
        assert.is_true(fs.replace(p("tmp"), p("b")))
        assert.are.equal("new", fs.read(p("b")))
        assert.is_nil(fs.exists(p("tmp")))
      else
        local ok, _, kind = fs.replace(p("tmp"), p("b"))
        assert.is_nil(ok)
        assert.are.equal("unsupported", kind)
      end
      assert.is_true(fs.remove(p("b")))
      assert.is_nil(fs.exists(p("b")))
      local ok, _, kind = fs.remove(p("b"))
      assert.is_nil(ok)
      assert.are.equal("notfound", kind)
    end)

    it("keeps non-ASCII names", function()
      local name_ = "笔记 café.json"
      assert.is_true(fs.write(p(name_), "{}"))
      assert.are.equal("file", fs.exists(p(name_)))
      assert.are.equal("{}", fs.read(p(name_)))
      if caps.listdir then
        assert.are.same({ name_ }, fs.listdir(dir))
      end
    end)

    it("makes, lists and removes directories, or says it cannot", function()
      if caps.mkdir then
        assert.is_true(fs.mkdir(p("sub")))
        assert.are.equal("directory", fs.exists(p("sub")))
        local ok, _, kind = fs.mkdir(p("sub"))
        assert.is_nil(ok)
        assert.are.equal("exists", kind)
      else
        local ok, _, kind = fs.mkdir(p("sub"))
        assert.is_nil(ok)
        assert.are.equal("unsupported", kind)
        os.execute((helpers.windows and 'mkdir "%s"' or "mkdir '%s'"):format(p("sub")))
      end
      fs.write(p("b.csv"), "")
      fs.write(p("a.json"), "")
      fs.write(p(".hidden"), "")
      if caps.listdir then
        assert.are.same({ ".hidden", "a.json", "b.csv", "sub" }, fs.listdir(dir))
        local ok, _, kind = fs.listdir(p("missing"))
        assert.is_nil(ok)
        assert.are.equal("notfound", kind)
      else
        local ok, _, kind = fs.listdir(dir)
        assert.is_nil(ok)
        assert.are.equal("unsupported", kind)
      end
      if caps.rmdir then
        assert.is_true(fs.rmdir(p("sub")))
        assert.is_nil(fs.exists(p("sub")))
      else
        local ok, _, kind = fs.rmdir(p("sub"))
        assert.is_nil(ok)
        assert.are.equal("unsupported", kind)
      end
    end)

    it("gives a file's size, time and identity", function()
      if not caps.stat then
        local ok, _, kind = fs.stat(dir)
        assert.is_nil(ok)
        assert.are.equal("unsupported", kind)
        return
      end
      fs.write(p("s"), "12345")
      local st = assert(fs.stat(p("s")))
      assert.are.equal(5, st.size)
      assert.is_true(st.mtime > 1700000000)
      assert.is_true(st.mtime_nsec >= 0 and st.mtime_nsec < 1e9)
      assert.are.equal("string", type(st.inode))
      fs.write(p("t"), "x")
      assert.are_not.equal(st.inode, fs.stat(p("t")).inode)
      local ok, _, kind = fs.stat(p("missing"))
      assert.is_nil(ok)
      assert.are.equal("notfound", kind)
    end)

    it("syncs files and directories, or says it cannot", function()
      fs.write(p("s"), "x")
      if caps.sync then
        assert.is_true(fs.sync(p("s")))
        assert.is_true(fs.sync(dir))
      else
        local _, _, kind = fs.sync(p("s"))
        assert.are.equal("unsupported", kind)
      end
    end)

    it("makes paths absolute", function()
      local a = fs.abspath(p("x"))
      if caps.abspath then
        assert.is_truthy(a:match(helpers.windows and "^%a:\\" or "^/"))
        assert.is_truthy(a:match("x$"))
        local r = fs.abspath("relative-name")
        assert.is_truthy(r:match(helpers.windows and "^%a:\\" or "^/"))
      end
      fs.sleep(1)
    end)

    it("locks a lock file at three levels, against another process", function()
      local lock = p(".flatql-lock")
      if not caps.lock then
        local ok, _, kind = fs.lock(lock, "shared")
        assert.is_nil(ok)
        assert.are.equal("unsupported", kind)
        return
      end
      local function other(mode)
        return helpers.child(([[
          local fs = require("flatql.fs").open({ fs = %q })
          local ok, err = fs.lock(%q, %q)
          io.write(ok and "ok" or tostring(err))
        ]]):format(name, lock, mode))
      end
      assert.is_true(fs.lock(lock, "shared"))
      assert.are.equal("ok", other("shared"))
      assert.are.equal("ok", other("reserved"))
      assert.are.equal("busy", other("exclusive"))
      assert.is_true(fs.lock(lock, "reserved"))
      assert.are.equal("busy", other("reserved"))
      assert.are.equal("ok", other("shared"))
      assert.is_true(fs.lock(lock, "exclusive"))
      assert.are.equal("busy", other("shared"))
      assert.is_true(fs.unlock(lock))
      assert.are.equal("ok", other("exclusive"))
      -- EXCLUSIVE straight away (a commit without a read lock), then nothing held.
      assert.is_true(fs.lock(lock, "exclusive"))
      assert.are.equal("busy", other("shared"))
      fs.unlock(lock)
      assert.are.equal("ok", other("shared"))
    end)
  end)
end
