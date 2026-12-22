-- flatql.types against SQLite's own results (spec/golden/sqlite/, written by make golden).
-- Differences accepted here, each for a reason:
--   * an INTEGER result beyond +-(2^53-1) is a decimal in flatql, of the same digits; past
--     2^63, where SQLite's is a REAL, flatql's is exact: its nearest double must be that REAL;
--   * the remainder of a REAL beyond that range: flatql takes its exact integer part, SQLite
--     saturates it at 2^63-1 (design 13.4): skipped here, checked against exact values in
--     types_spec;
--   * a REAL's text: flatql rounds the digits correctly where SQLite rounds its own
--     approximate digits (design 13.4): where they differ, flatql's must be the same double
--     and the correctly rounded 17 digits (same_real), for at most 5% of the values;
--   * 'inf' / '-Inf' are numbers since SQLite trunk 732a2f0d97 (after the pinned 3.54.1,
--     which reads them as 0): flatql follows trunk (KNOWN below).
local KNOWN = { ["'inf'"] = true, ["'-Inf'"] = true }
local T = require("flatql.types")
local NULL = T.NULL

-- The text of a double correctly rounded to 17 significant digits, trailing zeros gone.
local function rounded17(x)
  local m, e = ("%.16e"):format(x):match("^(-?[%d.]+)e(.*)$")
  return m:gsub("0+$", ""):gsub("%.$", ""), tonumber(e)
end

-- Whether ours may stand for SQLite's text of x: equal, or the same double with ours the
-- correctly rounded 17 digits.
local real_diffs = 0
local function same_real(x, ours, theirs)
  if ours == theirs then
    return true
  end
  if tonumber(ours) ~= x or tonumber(theirs) ~= x then
    return false
  end
  local m1, e1 = rounded17(x)
  local m2, e2 = ours:match("^(-?[%d.]+)e?(.*)$")
  local digits = function(m)
    return (m:gsub("[-.]", ""):gsub("^0+", ""):gsub("0+$", ""))
  end
  if digits(m1) ~= digits(m2) then
    return false
  end
  real_diffs = real_diffs + 1
  return e2 == "" or tonumber(e2) == e1
end

local function rows(name)
  local out = {}
  for line in io.lines("spec/golden/sqlite/" .. name) do
    if line:sub(1, 1) ~= "#" then
      local r = {}
      for field in (line .. "\t"):gmatch("([^\t]*)\t") do
        r[#r + 1] = field
      end
      out[#out + 1] = r
    end
  end
  return out
end

-- A SQL literal of the golden files as a flatql value.
local function literal(s)
  if s == "NULL" then
    return NULL
  end
  local text = s:match("^'(.*)'$")
  if text then
    return (text:gsub("''", "'"):gsub("\\t", "\t"):gsub("\\n", "\n"))
  end
  local hex = s:match("^x'(.*)'$")
  if hex then
    return T.blob((hex:gsub("%x%x", function(h)
      return string.char(tonumber(h, 16))
    end)))
  end
  if s:find("[%.eE]") then
    return T.real(assert(tonumber(s)))
  end
  return tonumber(s)
end

-- "" when v is what SQLite gave (typeof t, text r), else what differs; nil to skip.
local function check(v, t, r)
  local ours = T.typeof(v)
  if ours == "decimal" and v.e == 0 and math.abs(v.n) > T.MAXINT then
    local same = t == "integer" and v.s == r or t == "real" and v.n == tonumber(r)
    return same and "" or ("%s, SQLite %s"):format(v.s, r)
  end
  if ours ~= t then
    return ("typeof %s, SQLite %s (%s)"):format(ours, t, r)
  end
  if t == "integer" then
    return v == tonumber(r) and "" or ("%s, SQLite %s"):format(T.format_integer(v), r)
  elseif t == "real" then
    local text = T.format_real(v.n)
    return same_real(v.n, text, r) and "" or ("%s, SQLite %s"):format(text, r)
  elseif t == "text" then
    return v == r and "" or ("%q, SQLite %q"):format(v, r)
  end
  return ""
end

local function run(name, eval)
  local bad, skipped, total = {}, 0, 0
  for _, r in ipairs(rows(name)) do
    total = total + 1
    local diff = eval(r)
    if diff == nil then
      skipped = skipped + 1
    elseif diff ~= "" then
      bad[#bad + 1] = table.concat(r, " ", 1, 3) .. ": " .. diff
    end
  end
  assert.is_true(total > 0)
  assert.are.same({}, bad)
  return skipped
end

describe("types against SQLite", function()
  it("arithmetic (arith.tsv)", function()
    local skipped = run("arith.tsv", function(r)
      local a, b = literal(r[1]), literal(r[3])
      if r[2] == "%" then
        for _, v in ipairs({ a, b }) do
          if T.is_real(v) and math.abs(v.n) > T.MAXINT then
            return nil
          end
        end
      end
      local ok, v = pcall(T.arith, r[2], a, b)
      if not ok then
        -- Where SQLite has NULL (golden: a zero divisor), flatql has the standard's error.
        local want = v.message == "division by zero" and r[4] == "null"
        return want and "" or tostring(v)
      end
      return check(v, r[4], r[5])
    end)
    assert(skipped < 100, "too many remainders beyond 2^53: " .. skipped)
  end)

  it("bitwise operators (bitwise.tsv)", function()
    run("bitwise.tsv", function(r)
      local b = literal(r[3])
      return check(r[2] == "~" and T.bitnot(b) or T.bitwise(r[2], literal(r[1]), b), r[4], r[5])
    end)
  end)

  it("comparison (compare.tsv)", function()
    run("compare.tsv", function(r)
      local a, b = literal(r[1]), literal(r[3])
      local want = r[4]
      if a == NULL or b == NULL then
        return want == "NULL" and "" or ("NULL, SQLite " .. want)
      end
      local c = T.compare(a, b)
      local ok = (r[2] == "<" and c < 0) or (r[2] == "=" and c == 0) or (r[2] == ">" and c > 0)
      return (ok and "1" or "0") == want and "" or (("%d, SQLite %s"):format(c, want))
    end)
  end)

  it("text to numbers (numeric.tsv)", function()
    run("numeric.tsv", function(r)
      if KNOWN[r[1]] then
        return nil
      end
      local v = T.arith("+", literal(r[1]), 0)
      if T.is_real(v) and r[2] == "integer" and math.abs(v.n) > T.MAXINT then
        return v.n == tonumber(r[3]) and "" or T.totext(v) -- text beyond +-(2^53-1) is a REAL
      end
      return check(v, r[2], r[3])
    end)
  end)

  it("REAL to text (format_real.tsv)", function()
    run("format_real.tsv", function(r)
      local x = assert(tonumber(r[1]))
      local text = T.format_real(x)
      return same_real(x, text, r[2]) and "" or ("%s, SQLite %s"):format(text, r[2])
    end)
    assert(real_diffs < 0.05 * 2033, "too many REAL texts differ from SQLite: " .. real_diffs)
  end)
end)
