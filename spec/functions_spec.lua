-- The built-in functions, aggregates and collations against SQLite's results
-- (spec/golden/sqlite/{functions,aggregates}.tsv, make golden). The expressions are
-- evaluated here with a small evaluator (literals, -, ||, COLLATE, calls); the executor's
-- own tests come with it.
local P = require("flatql.parser")
local T = require("flatql.types")
local realm = require("flatql.realm")

local R = realm.new()

local function eval(e, ctx)
  local k = e.kind
  if k == "literal" then
    return e.value
  elseif k == "unary" and e.op == "-" then
    return T.negate(eval(e.expr, ctx))
  elseif k == "binary" and e.op == "||" then
    local a, b = T.totext(eval(e.left, ctx)), T.totext(eval(e.right, ctx))
    if a == T.NULL or b == T.NULL then
      return T.NULL
    end
    return a .. b
  elseif k == "collate" then
    ctx.collate = R:collation(e.collation).compare
    return eval(e.expr, ctx)
  elseif k == "call" then
    local inner = {}
    local args = {}
    for i, a in ipairs(e.args) do
      args[i] = eval(a, inner)
    end
    local kind, d = R:find_function(e.name, #args)
    assert(kind == "scalar", e.name)
    return realm.call(d, { types = T, name = e.name, collate = inner.collate }, args, #args)
  end
  error("cannot evaluate " .. tostring(k))
end

local function expr(sql)
  return P.parse("SELECT " .. sql)[1].columns[1].expr
end

-- typeof and hex of a value as the golden files have them (hex of the text of a value).
local function show(v)
  local t = T.typeof(v)
  if t == "null" then
    return "null", ""
  elseif t == "blob" then
    return t, T.hex(v.s)
  end
  return t, T.hex(T.totext(v) --[[@as string]])
end

local function golden(name)
  local rows = {}
  for line in io.lines("spec/golden/sqlite/" .. name .. ".tsv") do
    if line:sub(1, 1) ~= "#" then
      local r = {}
      for field in (line .. "\t"):gmatch("(.-)\t") do
        r[#r + 1] = field == '""' and "" or field
      end
      rows[#rows + 1] = r
    end
  end
  return rows
end

-- The math functions' errors, as in the standard, and what SQLite gives.
local DOMAIN = {
  ["cannot take square root of a negative number"] = T.NULL,
  ["cannot take logarithm of zero"] = T.NULL,
  ["cannot take logarithm of a negative number"] = T.NULL,
  ["zero raised to a negative power is undefined"] = T.real(math.huge),
  ["a negative number raised to a non-integer power yields a complex result"] = T.NULL,
  ["division by zero"] = T.NULL,
  ["input is out of range"] = T.NULL,
}

describe("functions", function()
  it("give SQLite's results", function()
    local bad, n = {}, 0
    for _, r in ipairs(golden("functions")) do
      n = n + 1
      local ok, v = pcall(eval, expr(r[1]), {})
      local t, h
      if ok then
        t, h = show(v)
      elseif DOMAIN[v.message] then
        t, h = show(DOMAIN[v.message])
      else
        error(v)
      end
      if t ~= r[2] or h ~= r[3] then
        bad[#bad + 1] = ("%s: %s %s, SQLite %s %s"):format(r[1], t, h, r[2], r[3])
      end
    end
    assert.is_true(n > 100)
    assert.are.same({}, bad)
  end)

  it("treat booleans as text 'true' / 'false' and numbers as 1 / 0 (design 13.10)", function()
    local function call(name, ...)
      local args = { ... }
      local _, d = R:find_function(name, #args)
      return realm.call(d, { types = T, name = name }, args, #args)
    end
    assert.are.equal(4, call("length", true))
    assert.are.equal("TRUE", call("upper", true))
    assert.are.equal(1, call("abs", true))
    assert.are.equal("boolean", call("typeof", false))
    assert.are.equal(true, call("max", true, false))
  end)

  it("check the number of arguments and the name", function()
    local function err(name, n)
      local ok, e = pcall(R.find_function, R, name, n)
      assert.is_false(ok)
      return e.message
    end
    assert.are.equal("wrong number of arguments to function min()", err("min", 0))
    assert.are.equal("wrong number of arguments to function substr()", err("substr", 1))
    assert.are.equal("no such function: nope", err("nope", 1))
    assert.are.equal("aggregate", (R:find_function("MIN", 1)))
    assert.are.equal("scalar", (R:find_function("min", 2)))
    local ok, e = pcall(R.collation, R, "nope")
    assert.is_false(ok)
    assert.are.equal("no such collation sequence: nope", e.message)
  end)

  it("name the function in errors of non-built-in ones", function()
    local d = {
      name = "boom",
      nargs = 0,
      fn = function()
        error("bad input")
      end,
    }
    local ok, e = pcall(realm.call, d, {}, {}, 0)
    assert.is_false(ok)
    assert.are.equal("boom: bad input", e.message)
    d.fn = function()
      return 2.5
    end
    assert.are.equal("real", T.typeof(realm.call(d, {}, {}, 0)))
  end)
end)

describe("aggregates", function()
  it("give SQLite's results", function()
    local bad = {}
    for _, r in ipairs(golden("aggregates")) do
      local call = expr(r[1])
      local values = {}
      if r[2] ~= "" then
        for v in r[2]:gmatch("%((.-)%)") do
          values[#values + 1] = eval(expr(v), {})
        end
      end
      local n = call.star and 0 or #call.args
      local _, d = R:find_function(call.name, n)
      local ctx = { types = T, name = call.name }
      local st = realm.init(d, ctx)
      for _, x in ipairs(values) do
        local args = { x }
        for i = 2, n do
          args[i] = eval(call.args[i], {})
        end
        st = realm.step(d, ctx, st, args, n)
      end
      local t, h = show(realm.final(d, ctx, st))
      if t ~= r[3] or h ~= r[4] then
        bad[#bad + 1] = ("%s over %s: %s %s, SQLite %s %s"):format(r[1], r[2], t, h, r[3], r[4])
      end
    end
    assert.are.same({}, bad)
  end)

  it("go on past 2^53 as a decimal instead of failing (design 13.2)", function()
    local _, d = R:find_function("sum", 1)
    local st = realm.init(d, {})
    st = realm.step(d, {}, st, { T.MAXINT }, 1)
    st = realm.step(d, {}, st, { 2 }, 1)
    local v = realm.final(d, {}, st)
    assert.are.equal("decimal", T.typeof(v))
    assert.are.equal("9007199254740993", T.totext(v))
  end)

  it("count booleans as 1 / 0 and keep them in min / max", function()
    local _, sum = R:find_function("sum", 1)
    local st = realm.init(sum, {})
    for _, b in ipairs({ true, false, true }) do
      st = realm.step(sum, {}, st, { b }, 1)
    end
    assert.are.equal(2, realm.final(sum, {}, st))
    local _, max = R:find_function("max", 1)
    st = realm.init(max, {})
    local chosen
    st, chosen = realm.step(max, {}, st, { false }, 1)
    assert.is_true(chosen)
    st, chosen = realm.step(max, {}, st, { true }, 1)
    assert.is_true(chosen)
    st, chosen = realm.step(max, {}, st, { false }, 1)
    assert.is_false(chosen)
    assert.are.equal(true, realm.final(max, {}, st))
  end)
end)

describe("collations", function()
  it("agree with their keys (compare == 0 exactly when the keys are equal)", function()
    local chars = { "a", "A", "b", "B", " ", "z", "Z", "é", "\0", "_" }
    local seed = 7
    local function rnd(n)
      seed = (seed * 1103515245 + 12345) % 2147483648
      return seed % n + 1
    end
    for _, name in ipairs(realm.BUILTIN.collations) do
      local c = R:collation(name)
      for _ = 1, 500 do
        local a, b = {}, {}
        for i = 1, rnd(4) - 1 do
          a[i] = chars[rnd(#chars)]
        end
        for i = 1, rnd(4) - 1 do
          b[i] = chars[rnd(#chars)]
        end
        local x, y = table.concat(a), table.concat(b)
        assert.are.equal(c.compare(x, y) == 0, c.key(x) == c.key(y), name .. ": " .. x .. "|" .. y)
        assert.are.equal(c.compare(x, y), -c.compare(y, x))
      end
    end
    assert.are.equal(0, R:collation("NOCASE").compare("abc", "ABC"))
    assert.are.equal(0, R:collation("rtrim").compare("abc  ", "abc"))
    assert.are.equal(-1, R:collation("binary").compare("ABC", "abc"))
  end)
end)

describe("math functions", function()
  local M = require("flatql.mathfn")

  local function call(name, ...)
    local args = { ... }
    local _, d = R:find_function(name, #args)
    return realm.call(d, { types = T, name = name }, args, #args)
  end

  it("read booleans as 1 / 0, as numbers do", function()
    assert.are.equal(1, call("ceil", true))
    assert.are.equal(0, call("floor", false))
    assert.are.equal(1.0, call("sqrt", true).n)
    local ok, e = pcall(call, "ln", false)
    assert.is_false(ok)
    assert.are.equal("cannot take logarithm of zero", e.message)
  end)

  -- The computed sinh, cosh, tanh (for a Lua 5.3 / 5.4 built without LUA_COMPAT_MATHLIB)
  -- and acosh, asinh, atanh (for every Lua) are within a few ulps of the C library's.
  it("compute the functions Lua lacks to within a few ulps", function()
    local function near(want, got)
      local ulp = math.abs(want) * 2 ^ -52
      assert(math.abs(want - got) <= 4 * ulp + 1e-300, ("%.17g vs %.17g"):format(want, got))
    end
    local xs = { -30, -21.5, -3, -1, -0.5, -1e-3, -1e-9, 1e-12, 1e-6, 0.3, 0.75, 2, 10, 23, 40 }
    local F = M.fallback
    for _, x in ipairs(xs) do
      near((math.exp(x) + math.exp(-x)) / 2, F.cosh(x))
      if math.sinh then
        near(math.sinh(x), F.sinh(x))
        near(math.cosh(x), F.cosh(x))
        near(math.tanh(x), F.tanh(x))
      end
      near(x, M.asinh(math.sinh and math.sinh(x) or F.sinh(x)))
      if x > -1 and x < 1 then
        near(x, M.atanh(F.tanh(x)))
      end
      if x >= 0.3 then -- below, cosh(x) rounds too near 1 to invert
        near(x, M.acosh(F.cosh(x)))
      end
    end
    near(math.log(10) / math.log(2), M.log2(10))
    assert.are.equal(10, M.log2(1024))
    assert.are.equal(-3, M.log2(0.125))
    if _VERSION ~= "Lua 5.1" then -- 5.1's math.log has no base, and math.log10
      assert.are.equal(2, F.log10(100))
    end
    assert.are.equal(8, F.pow(2, 3))
    near(math.pi / 4, F.atan2(1, 1))
  end)
end)
