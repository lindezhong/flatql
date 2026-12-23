-- flatql.types: values and SQLite's rules for them. The exhaustive comparison with SQLite
-- is spec/golden_types_spec.lua (make golden); these are the cases worth reading.
local T = require("flatql.types")
local NULL = T.NULL

local function show(v)
  local t = T.typeof(v)
  if t == "null" then
    return "NULL"
  elseif t == "integer" then
    return T.format_integer(v)
  elseif t == "real" then
    return T.format_real(v.n) .. "r"
  elseif t == "text" then
    return "'" .. v .. "'"
  elseif t == "boolean" then
    return tostring(v)
  end
  return tostring(v)
end

describe("values", function()
  it("tells types apart", function()
    assert.are.equal("null", T.typeof(NULL))
    assert.are.equal("integer", T.typeof(1))
    assert.are.equal("real", T.typeof(T.real(1)))
    assert.are.equal("text", T.typeof("1"))
    assert.are.equal("blob", T.typeof(T.blob("1")))
    assert.are.equal("boolean", T.typeof(false))
    assert.has_error(function()
      T.typeof({})
    end)
  end)
end)

describe("text to numbers", function()
  it("parses like sqlite3AtoF", function()
    local function f(s)
      return { T.atof(s) }
    end
    assert.are.same({ 42, true, true, false }, f(" 42 "))
    assert.are.same({ 1.5, true, true, true }, f("1.5"))
    assert.are.same({ 1000, true, true, true }, f("1e3"))
    assert.are.same({ 1, true, true, true }, f("1."))
    assert.are.same({ 0.5, true, true, true }, f(".5"))
    assert.are.same({ 12, false, true, false }, f("12abc"))
    assert.are.same({ 1, false, true, false }, f("1e"))
    assert.are.same({ 0, false, false, false }, f("abc"))
    assert.are.same({ 0, false, false, false }, f("."))
    assert.are.same({ 0, false, false, false }, f(""))
    assert.are.same({ math.huge, true, true, true }, f("inf"))
    assert.are.same({ -math.huge, true, true, true }, f("-Inf"))
    assert.are.same({ 0, false, true, false }, f("0x10"))
  end)

  it("parses integers like sqlite3Atoi64, in flatql's range", function()
    assert.are.same({ 42, 0 }, { T.atoi("  42 ") })
    assert.are.same({ -7, 1 }, { T.atoi("-7x") })
    assert.are.same({ 0, -1 }, { T.atoi("x") })
    assert.are.same({ T.MAXINT, 0 }, { T.atoi("9007199254740991") })
    assert.are.same({ T.MAXINT, 2 }, { T.atoi("9007199254740992") })
    assert.are.same({ -T.MAXINT, 2 }, { T.atoi("-99999999999999999999") })
    assert.are.same({ 5, 0 }, { T.atoi("0005") })
  end)

  it("gives the numeric kind of text as numericType does", function()
    assert.are.same({ "int", 3 }, { T.numeric("3") })
    assert.are.same({ "real", 3.5 }, { T.numeric("3.5") })
    assert.are.same({ "int", 12 }, { T.numeric("12abc") })
    assert.are.same({ "int", 0 }, { T.numeric("abc") })
    assert.are.same({ "real", 9007199254740992 }, { T.numeric("9007199254740992") })
    assert.are.same({ "int", 1 }, { T.numeric(true) })
    assert.are.same({ "null" }, { T.numeric(NULL) })
  end)
end)

describe("arithmetic", function()
  local function a(op, x, y)
    return show(T.arith(op, x, y))
  end

  it("keeps integers integers and goes to decimals past 2^53", function()
    assert.are.equal("5", a("+", 2, 3))
    assert.are.equal("2", a("/", 5, 2))
    assert.are.equal("-2", a("/", -5, 2))
    assert.are.equal("2.5r", a("/", T.real(5), 2))
    assert.are.equal("9007199254740991", a("+", T.MAXINT - 1, 1))
    assert.are.equal("9007199254740992", a("+", T.MAXINT, 1))
    assert.are.equal("1208925819614629174706176", a("*", 2 ^ 40, 2 ^ 40))
  end)

  it("is NULL for NULL and NaN, an error for a zero divisor", function()
    assert.are.equal("NULL", a("+", NULL, 1))
    assert.are.equal("NULL", a("/", NULL, 0))
    for _, op in ipairs({ "/", "%" }) do
      for _, zero in ipairs({ 0, false, T.real(0), "abc" }) do
        for _, x in ipairs({ 1, T.real(1) }) do
          local ok, e = pcall(a, op, x, zero)
          assert.is_false(ok)
          assert.are.equal("division by zero", e.message)
        end
      end
    end
    assert.are.equal("NULL", a("-", T.real(math.huge), T.real(math.huge)))
  end)

  it("takes % of REALs on their integer parts", function()
    assert.are.equal("1.0r", a("%", T.real(5.5), 2))
    assert.are.equal("-1", a("%", -7, 3))
    assert.are.equal("1", a("%", 7, -3))
    assert.are.equal("0", a("%", 7, -1))
  end)

  it("takes the exact remainder of operands beyond 2^53 (expected values from Python)", function()
    assert.are.equal("1.0r", a("%", T.real(1e300), 7))
    assert.are.equal("-1.0r", a("%", T.real(-1e300), 7))
    assert.are.equal("0.0r", a("%", T.real(1e300), 10))
    assert.are.equal("3630557584031773.0r", a("%", T.real(1e300), T.MAXINT))
    assert.are.equal("9007199254740991.0r", a("%", T.MAXINT, T.real(1e300)))
    assert.are.equal("0.0r", a("%", T.real(1e300), T.real(1e299)))
    assert.are.equal("1.0r", a("%", "12345678901234567890", T.real(7)))
    assert.are.equal("-300008.0r", a("%", "-99999999999999999999999", T.real(1000003)))
    assert.are.equal("128.0r", a("%", T.real(2 ^ 60), T.real(T.MAXINT)))
    assert.are.equal(
      "5008937431883668.0r",
      a("%", T.real(1.7976931348623157e308), T.real(9007199254740881))
    )
    assert.are.equal("NULL", a("%", T.real(math.huge), 7))
    assert.are.equal("1.0r", a("%", "1e300", T.real(7))) -- text: its integer prefix, 1
  end)

  it("reads text as SQLite does and booleans as 1 / 0", function()
    assert.are.equal("4", a("+", "3", 1))
    assert.are.equal("4.5r", a("+", "3.5", 1))
    assert.are.equal("1", a("+", "abc", 1))
    assert.are.equal("2", a("+", true, 1))
    assert.are.equal("-1", show(T.negate(true)))
  end)

  it("divides large integers exactly", function()
    assert.are.equal("1", a("/", T.MAXINT, T.MAXINT))
    assert.are.equal("3002399751580330", a("/", T.MAXINT, 3))
    assert.are.equal("-3002399751580330", a("/", -T.MAXINT, 3))
  end)
end)

describe("format_real", function()
  local cases = {
    { 0.1, "0.1" },
    { 0.1 + 0.2, "0.30000000000000004" },
    { 49.47, "49.47" },
    { 1, "1.0" },
    { -2.5, "-2.5" },
    { 100, "100.0" },
    { 1e16, "10000000000000000.0" },
    { 1e17, "1.0e+17" },
    { 1e-4, "0.0001" },
    { 1e-5, "1.0e-05" },
    { 1.5e300, "1.5e+300" },
    { -0.0, "0.0" },
    { math.huge, "Inf" },
    { -math.huge, "-Inf" },
    { 123456.789, "123456.789" },
    -- Correctly rounded (SQLite prints 0.33333333333333332, its approximate digits).
    { 1 / 3, "0.33333333333333331" },
    { 10.841890484299554, "10.841890484299554" },
  }
  for _, c in ipairs(cases) do
    it(("%.17g -> %s"):format(c[1], c[2]), function()
      assert.are.equal(c[2], T.format_real(c[1]))
    end)
  end

  it("round-trips", function()
    math.randomseed(1)
    for _ = 1, 2000 do
      local x = (math.random() - 0.5) * 10 ^ math.random(-40, 40)
      assert.are.equal(x, tonumber(T.format_real(x)))
    end
  end)
end)

describe("comparison and keys", function()
  it("orders NULL < numbers < text < blobs", function()
    assert.are.equal(-1, T.compare(NULL, 0))
    assert.are.equal(-1, T.compare(99, "1"))
    assert.are.equal(-1, T.compare("z", T.blob("a")))
    assert.are.equal(0, T.compare(1, T.real(1)))
    assert.are.equal(0, T.compare(true, 1))
    assert.are.equal(1, T.compare(T.real(1.5), 1))
    assert.are.equal(-1, T.compare("B", "a"))
    assert.are.equal(-1, T.compare("a", "a\0"))
  end)

  it("compares strings by bytes", function()
    assert.are.equal(-1, T.strcmp("abc", "abd"))
    assert.are.equal(1, T.strcmp("\200", "a"))
    assert.are.equal(-1, T.strcmp(("x"):rep(100) .. "a", ("x"):rep(100) .. "b"))
    assert.are.equal(-1, T.strcmp("ab", "abc"))
  end)

  it("gives equal values one key", function()
    assert.are.equal(T.key(1), T.key(T.real(1)))
    assert.are.equal(T.key(1), T.key(true))
    assert.are_not.equal(T.key(1), T.key("1"))
    assert.are_not.equal(T.key("x"), T.key(T.blob("x")))
    assert.are_not.equal(T.key("\255b" .. "x"), T.key(T.blob("x")))
    assert.are.equal(T.key(NULL), T.key(NULL))
  end)

  it("knows truth", function()
    assert.is_true(T.truth(2))
    assert.is_false(T.truth(0))
    assert.is_nil(T.truth(NULL))
    assert.is_true(T.truth("1.5"))
    assert.is_false(T.truth("abc"))
  end)
end)

describe("declared types", function()
  it("maps type names as SQLite's affinity rules, BOOLEAN first", function()
    assert.are.equal("INTEGER", T.affinity("BIGINT"))
    assert.are.equal("TEXT", T.affinity("VARCHAR(20)"))
    assert.are.equal("REAL", T.affinity("DOUBLE PRECISION"))
    assert.are.equal("BLOB", T.affinity("blob"))
    assert.are.equal("BOOLEAN", T.affinity("bool"))
    assert.are.equal("ANY", T.affinity(nil))
    assert.are.equal("DECIMAL", T.affinity("DECIMAL(10,2)"))
    assert.are.equal("DATE", T.affinity("date"))
    assert.are.equal("TIMESTAMPTZ", T.affinity("timestamp(3) with time zone"))
    assert.are.equal("TIME", T.affinity("TIME WITHOUT TIME ZONE"))
    assert.are.equal("NUMERIC", T.affinity("DATETIME")) -- SQLite's, not PostgreSQL's
    assert.are.equal("TIMETZ", T.affinity("timetz"))
    assert.are.equal("TIMETZ", T.affinity("time(3) with time zone"))
    assert.are.equal("DECIMAL", T.affinity("NUMERIC"))
    assert.are.equal("INTEGER", T.affinity("POINT")) -- SQLite's rule 1, as is
  end)

  it("converts without loss or refuses", function()
    local function c(v, d)
      local r = T.coerce(v, d)
      return r == nil and "nil" or show(r)
    end
    assert.are.equal("42", c("42", "INTEGER"))
    assert.are.equal("1", c(T.real(1), "INTEGER"))
    assert.are.equal("1", c(" 1.0 ", "INTEGER"))
    assert.are.equal("nil", c("1.5", "INTEGER"))
    assert.are.equal("nil", c("abc", "INTEGER"))
    assert.are.equal("1", c(true, "INTEGER"))
    assert.are.equal("2.0r", c(2, "REAL"))
    assert.are.equal("'2'", c(2, "TEXT"))
    assert.are.equal("'2.5'", c(T.real(2.5), "TEXT"))
    assert.are.equal("'true'", c(true, "TEXT"))
    assert.are.equal("nil", c(T.blob("x"), "TEXT"))
    assert.are.equal("nil", c("x", "BLOB"))
    assert.are.equal("true", c(1, "BOOLEAN"))
    assert.are.equal("false", c("FALSE", "BOOLEAN"))
    assert.are.equal("nil", c(2, "BOOLEAN"))
    assert.are.equal("nil", c("yes", "BOOLEAN"))
    assert.are.equal("NULL", c(NULL, "INTEGER"))
    assert.are.equal("300000", c("3.0e+5", "NUMERIC"))
    assert.are.equal("1.5r", c(" 1.5 ", "NUMERIC"))
    assert.are.equal("3", c(T.real(3), "NUMERIC"))
    assert.are.equal("3.5r", c(T.real(3.5), "NUMERIC"))
    assert.are.equal("1", c(true, "NUMERIC"))
    assert.are.equal("9007199254740992.0r", c("9007199254740992", "NUMERIC"))
    assert.are.equal("nil", c("abc", "NUMERIC"))
    assert.are.equal("nil", c(T.blob("1"), "NUMERIC"))
  end)
end)

describe("the API boundary", function()
  it("unboxes values for Lua", function()
    assert.are.equal(1.5, T.tolua(T.real(1.5)))
    assert.are.equal("ab", T.tolua(T.blob("ab")))
    local mtype = rawget(math, "type")
    if mtype then
      assert.are.equal("integer", mtype(T.tolua(3.0)))
    end
  end)

  it("takes Lua values", function()
    assert.are.equal("integer", T.typeof(T.fromlua(3)))
    assert.are.equal("real", T.typeof(T.fromlua(1.5)))
    assert.are.equal("real", T.typeof(T.fromlua(T.real(1))))
    assert.are.equal("integer", T.typeof(T.fromlua(9007199254740991)))
    -- A table is JSON (design 13.11); what JSON cannot hold raises.
    local j = T.fromlua({ 1, "a", { k = true } })
    assert.are.equal("json", T.typeof(j))
    assert.are.equal('[1,"a",{"k":true}]', T.tolua(j))
    assert.are.equal("[]", T.tolua(T.fromlua({})))
    assert.has_error(function()
      T.fromlua({ [true] = 1 })
    end)
    assert.has_error(function()
      T.fromlua(print)
    end)
  end)

  it("keeps JSON as its text and compares it as jsonb", function()
    local a = T.json('{"b": [1.50, true], "a": 1}')
    local b = T.json('{"a":1e0,"b":[1.5,true]}')
    assert.are.equal("json", T.typeof(a))
    assert.are.equal('{"b": [1.50, true], "a": 1}', T.totext(a))
    assert.are.equal(0, T.compare(a, b))
    assert.are.equal(T.key(a), T.key(b))
    assert.are.equal(1, T.compare(a, T.blob("\0"))) -- after BLOB in the order of kinds
    assert.are.equal("JSON", T.affinity("jsonb"))
    assert.are.equal("json", T.typeof(assert(T.coerce('{"x": 1}', "JSON"))))
    assert.is_nil(T.coerce("{nope", "JSON"))
    assert.are.equal("5", T.tolua(assert(T.coerce(5, "JSON"))))
    assert.are.equal('{"x": 1}', T.coerce(T.json('{"x": 1}'), "TEXT"))
    assert.is_nil(T.coerce(T.json("1"), "INTEGER"))
  end)
end)
