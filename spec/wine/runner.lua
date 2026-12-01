-- A small busted for `make test-wine` (scripts/test_wine.lua): runs spec files under the
-- Windows LuaJIT in Wine, where busted itself (its C modules) is not available. It has
-- describe, it, pending, before_each and after_each, and busted's assertions (luassert,
-- pure Lua, from deps/rocks/jit/). Not a spec itself (no _spec suffix).
--   wine luajit.exe spec/wine/runner.lua spec/fs/backend_spec.lua ...
local assert_ = require("luassert")

local root = { name = "", children = {}, before = {}, after = {} }
local current = root

local function add(kind, name, fn)
  current.children[#current.children + 1] = { kind = kind, name = name, fn = fn }
end

function _G.describe(name, fn)
  local block = { kind = "describe", name = name, children = {}, before = {}, after = {} }
  current.children[#current.children + 1] = block
  local parent = current
  block.parent = parent
  current = block
  fn()
  current = parent
end

function _G.it(name, fn)
  add("it", name, fn)
end

function _G.pending(name)
  add("pending", name)
end

function _G.before_each(fn)
  current.before[#current.before + 1] = fn
end

function _G.after_each(fn)
  current.after[#current.after + 1] = fn
end

_G.assert = assert_

local passed, failed, skipped = 0, 0, 0
local failures = {}

local function chain(block, field, out)
  if block.parent then
    chain(block.parent, field, out)
  end
  for _, f in ipairs(block[field]) do
    out[#out + 1] = f
  end
  return out
end

local function run(block, prefix)
  for _, c in ipairs(block.children) do
    local name = prefix == "" and c.name or (prefix .. " " .. c.name)
    if c.kind == "describe" then
      run(c, name)
    elseif c.kind == "pending" then
      skipped = skipped + 1
      io.write("-")
    else
      local ok, err = true, nil
      for _, f in ipairs(chain(block, "before", {})) do
        if ok then
          ok, err = xpcall(f, debug.traceback)
        end
      end
      if ok then
        ok, err = xpcall(c.fn, debug.traceback)
      end
      local afters = chain(block, "after", {})
      for i = #afters, 1, -1 do
        local aok, aerr = xpcall(afters[i], debug.traceback)
        if ok and not aok then
          ok, err = false, aerr
        end
      end
      if ok then
        passed = passed + 1
        io.write("+")
      else
        failed = failed + 1
        failures[#failures + 1] = name .. "\n" .. tostring(err)
        io.write("x")
      end
    end
    io.flush()
  end
end

for i = 1, #arg do
  local chunk = assert(loadfile(arg[i]))
  chunk()
end
run(root, "")
io.write("\n")
for _, f in ipairs(failures) do
  io.write("\nFailure -> ", f, "\n")
end
io.write(("%d successes / %d failures / %d pending\n"):format(passed, failed, skipped))
os.exit(failed == 0 and 0 or 1)
