-- ARCHITECTURE.md#conventions, on every module of lua/flatql/, and the checker itself.
local conventions = require("spec.meta.conventions")

local function modules()
  local out = {}
  local p = assert(io.popen("find lua/flatql -name '*.lua' -type f"))
  for line in p:lines() do
    out[#out + 1] = line
  end
  p:close()
  table.sort(out)
  return out
end

local function read(path)
  local f = assert(io.open(path, "rb"))
  local s = f:read("*a")
  f:close()
  return s
end

describe("library conventions", function()
  local files = modules()

  it("finds the modules", function()
    assert.is_true(#files > 0)
  end)

  for _, path in ipairs(files) do
    it(path, function()
      local problems = {}
      for _, p in ipairs(conventions.check(path, read(path))) do
        problems[#problems + 1] = ("%s:%d: %s"):format(path, p[1], p[2])
      end
      assert.are.same({}, problems)
    end)
  end
end)

describe("the conventions checker", function()
  local function messages(src, path)
    local out = {}
    for _, p in ipairs(conventions.check(path or "lua/flatql/x.lua", src)) do
      out[#out + 1] = p[2]
    end
    return out
  end
  local ok = "-- a module\nlocal M = {}\n%s\nreturn M\n"

  it("accepts a clean module", function()
    assert.are.same({}, messages(ok:format("local x = a ~= b and #t or 1")))
  end)

  it("ignores strings and comments", function()
    local src = ok:format('local s = "a // b | vim goto" -- io.popen ~ x\nlocal t = [[ & << ]]')
    assert.are.same({}, messages(src))
  end)

  it("finds Lua 5.2+ syntax", function()
    assert.are.same({ "goto (not in Lua 5.1)" }, messages(ok:format("goto done")))
    assert.are.same({ "// integer division (not in Lua 5.1)" }, messages(ok:format("x = a // b")))
    assert.are.same({ "| bitwise or (not in Lua 5.1)" }, messages(ok:format("x = a | b")))
    assert.are.same({ "~ bitwise not / xor (not in Lua 5.1)" }, messages(ok:format("x = ~a")))
    assert.are.same({ "<< shift (not in Lua 5.1)" }, messages(ok:format("x = a << 1")))
    assert.are.same(
      { "the utf8 library (not in Lua 5.1)" },
      messages(ok:format("x = utf8.char(1)"))
    )
  end)

  it("finds Lua 5.1 functions that Lua 5.2+ removed", function()
    assert.are.same({ "table.maxn (not in Lua 5.2+)" }, messages(ok:format("x = table.maxn(t)")))
    assert.are.same({ "setfenv (not in Lua 5.2+)" }, messages(ok:format("setfenv(1, {})")))
    assert.are.same(
      { "unpack without `local unpack = unpack or table.unpack`" },
      messages(ok:format("f(unpack(t))"))
    )
    assert.are.same({}, messages(ok:format("local unpack = unpack or table.unpack\nf(unpack(t))")))
  end)

  it("finds vim, external programs and ffi", function()
    assert.are.same({ "vim (flatql has no Neovim code)" }, messages(ok:format("x = vim.fn")))
    assert.are.same({ "io.popen (no external programs)" }, messages(ok:format("io.popen('ls')")))
    assert.are.same(
      { "os.execute (no external programs)" },
      messages(ok:format("os.execute('ls')"))
    )
    assert.are.same({ "ffi outside fs/ffi_*.lua" }, messages(ok:format("local f = require('ffi')")))
    assert.are.same(
      {},
      messages(ok:format("local f = require('ffi')"), "lua/flatql/fs/ffi_posix.lua")
    )
  end)

  it("wants a header comment and `return M` last", function()
    assert.are.same(
      { "no header comment (what the module does)" },
      messages("local M = {}\nreturn M\n")
    )
    assert.are.same(
      { "does not end with `return M`" },
      messages("-- a module\nlocal M = {}\nreturn M, 1\n")
    )
  end)

  it("wants a descriptor to return its table", function()
    local f = "lua/flatql/functions/f.lua"
    assert.are.same({}, messages("-- f\nreturn {\n  nargs = 1,\n}\n", f))
    assert.are.same({}, messages('-- g\nreturn require("flatql.functions.f")\n', f))
    assert.are.same(
      { "a descriptor does not end with `return { ... }`" },
      messages("-- f\nlocal M = {}\nreturn M\n", f)
    )
  end)
end)
