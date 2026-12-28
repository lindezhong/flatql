-- The quick readers of YAML and CSV (yaml.lua quick, csv.lua quick) against the scanner, which
-- parse uses: the same columns, values and messages for every text, whichever of them reads it;
-- and the ways to values that spare a string or a column (ctx.integers, ctx.wanted).
local jsonvalue = require("flatql.jsonvalue")
local T = require("flatql.types")
require("flatql")

local function show(v)
  if v == T.NULL then
    return "NULL"
  elseif type(v) == "table" and getmetatable(v) then -- (a value of SQL's: check_wanted)
    return T.typeof(v) .. " " .. T.totext(v)
  elseif type(v) == "table" then
    return "tree " .. jsonvalue.encode(v, true)
  end
  return type(v) .. " " .. string.format("%q", tostring(v))
end

-- A table's text of its columns and rows (rows(t): t.rows unless given), or its error's.
local function shown(ok, t, rows)
  if not ok then
    return "error: " .. tostring(t)
  end
  local out = { table.concat(t.columns, "|") }
  for i, row in ipairs(rows and rows(t) or t.rows) do
    local line = {}
    for k, c in ipairs(t.columns) do
      line[k] = row[c] == nil and "-" or show(row[c])
    end
    out[#out + 1] = i .. ": " .. table.concat(line, ", ")
  end
  if t.schema then
    out[#out + 1] = "schema " .. jsonvalue.encode(t.schema, true)
    out[#out + 1] = string.format("head %q tail %q", t.head, t.tail)
  end
  return table.concat(out, "\n")
end

local CTX = {
  file = "f",
  number = function(lit, kind)
    return kind .. ":" .. lit
  end,
  nested = function(raw, kind, tree)
    return kind .. ":" .. raw .. "=" .. jsonvalue.encode(tree, true)
  end,
}

-- What the values of a document are, as decode gives them.
local function values(doc)
  local rows = {}
  for i, rec in ipairs(doc.records) do
    rows[i] = {}
    for _, f in ipairs(rec.fields) do
      local v = f.value
      if v.type == "int" or v.type == "float" then
        rows[i][f.key] = CTX.number(v.data, v.type)
      elseif v.kind == "flow" or v.kind == "nested" then
        rows[i][f.key] = CTX.nested(v.text, v.kind, v.data)
      else
        rows[i][f.key] = v.data
      end
    end
  end
  return rows
end

local function check(ext, text, name)
  local codec = require("flatql.codec." .. ext)
  local a = shown(pcall(codec.decode, text, CTX))
  local ok, doc = pcall(codec.parse, text, CTX)
  local b = shown(ok, doc, values)
  assert.are.equal(b, a, name or text)
  return ok
end

-- A generator of its own: the same texts on every machine and interpreter.
local seed = 20261228
local function rand(n)
  seed = seed * 16807 % 2147483647 -- (exact in a double)
  return math.floor(seed / 64) % n + 1
end
local function pick(list)
  return list[rand(#list)]
end

local function words(text)
  local list = {}
  for w in (text .. "\0"):gmatch("(.-)%z") do
    list[#list + 1] = w
  end
  return list
end

-- stylua: ignore
local YAML_VALUES = words(table.concat({
  "1", "-5", "+7", "007", "1.5", ".5", "1e3", "0x1F", "0o17", ".inf", "-.inf", ".nan", "~", "null",
  "Null", "nullx", "true", "FALSE", "yes", "abc", "a b  c", "a  ", "a\t", "é 中", "12:30", "a:b",
  "http://x/y", "a#b", "a # c", "1 # c", "# c", "", " ", "'q'", "'it''s'", "'a' # c", "'a' b",
  '"q"', '"a\\nb"', '"\\u00e9"', '"a\\"b"', '"a" x', "[1, 'a']", "{a: 1, b: [x]}", "[1", "- x",
  "-", "-x", "?x", "? x", "a: b", "a:", "a: ", "&x 1", "*x", "!t 1", "> x", "|", "%x", "@x", "`x",
  ",x", "]", "}", '"', "'", "1 2", "2020-01-01", "a\rb", "\11x", "a'b", 'a"b', "--- x", "...",
  "-0", "0", "00", "42", "-42x", "123456789012345", "1234567890123456",
}, "\0"))
local KEYS =
  { "a", "b", "c", "d_1", "é", "x-y", "1", "true", "$k", "a b", '"q"', "'s'", "a ", "a:b" }

local BELOW =
  { "  text", "  k: 1", "  k: 1", "- 1", "- 1", "  - 1", "", "# c", "  # c", "   x", "   " }

local function yaml_text()
  local eol = pick({ "\n", "\n", "\n", "\r\n" })
  local dash = pick({ "- ", "- ", "- ", "  - ", "-   " })
  local inner = (" "):rep(#dash)
  local odd = rand(4) == 1 -- else nothing but what the quick reader takes, mostly
  local out = {}
  local object = rand(3) == 1
  if rand(4) == 1 then
    out[#out + 1] = pick({ "# head", "", "---", "--- # x", "\239\187\191# bom", "%Y" })
  end
  if object then
    out[#out + 1] = pick({ "$schema: x", "$schema: x", "t: {a: 1}", "rows: []" })
    out[#out + 1] = pick({ "rows:", "rows:", "rows:  ", "rows: # c", "rows: []", " rows:" })
  end
  for _ = 1, rand(4) - (rand(8) == 1 and 1 or 0) do
    for f = 1, rand(4) do
      local key = odd and pick(KEYS) or KEYS[f]
      local value = (odd or rand(6) == 1) and pick(YAML_VALUES) or YAML_VALUES[rand(24)]
      local space = value == "" and "" or pick({ " ", " ", " ", "  ", odd and "\t" or " " })
      local before = f == 1 and dash or inner
      if odd and rand(8) == 1 then
        before = pick({ dash, inner, "", " ", inner .. " ", "\t", "- - ", inner .. "- " })
      end
      out[#out + 1] = before .. key .. ":" .. space .. value
      if rand(12) == 1 then
        out[#out] = before .. key .. ":" .. pick({ " |", " |-", " |+", " |2", "", "", " # c" })
        for _ = 1, rand(4) - 1 do
          out[#out + 1] = inner .. pick(BELOW)
        end
      end
    end
    if rand(12) == 1 then
      out[#out + 1] = dash .. pick({ "{a: 1}", "{b: x, a: [1]} # c", "", "a", "-", "{a: 1" })
    end
    if rand(5) == 1 then
      out[#out + 1] = pick({ "", "# c", "    # c", "  ", "\t", "...", "x", "z: 1", "$schema: y" })
    end
  end
  if object and rand(2) == 1 then
    out[#out + 1] = pick({ "$schema: z", "z: 1", "z:\n  - 1\n  - 2", "rows: 1", "# end" })
  end
  return table.concat(out, eol) .. pick({ eol, eol, "", eol .. eol, "  " })
end

-- stylua: ignore
local CSV_VALUES = words(table.concat({
  "1", "a", "", "a b", " a ", "é", '"q"', '""', '"a,b"', '"a\nb"', '"a""b"', '"a" ', 'a"b', '"a',
  "a\rb", "a\r", ";", "x,y", '"a\r\nb"', "\r", '"a"\r',
  "1.5", "007", "0", "12x", "2 ", "-5", "1e3", "123456789012345", "1234567890123456", "42",
}, "\0"))

local function csv_text()
  local eol = pick({ "\n", "\r\n" })
  local n = rand(3)
  local out = { table.concat({ "a", pick({ "b", '"b"', '"b,\n"' }), "c" }, ",", 1, n) }
  for _ = 1, rand(5) - 1 do
    local line = {}
    for k = 1, rand(12) == 1 and rand(4) or n do
      line[k] = rand(3) == 1 and pick(CSV_VALUES) or CSV_VALUES[rand(9)]
    end
    out[#out + 1] = rand(15) == 1 and "" or table.concat(line, ",")
  end
  return (rand(9) == 1 and "\239\187\191" or "")
    .. table.concat(out, rand(9) == 1 and pick({ "\n", "\r\n", "\r" }) or eol)
    .. pick({ eol, eol, "", eol .. eol })
end

-- stylua: ignore
local JSON_VALUES = words(table.concat({
  "1", "0", "-5", "42", "123456789012345", "1234567890123456", "-0", "007", "-", "1.5", "0.5", "10e2",
  "1E-3", "9007199254740993", "true", "false", "null", '""', '"a"', '"a b, c: d"', '"é 中"',
  '"a\\"b"', '"\\u00e9\\n"', '"a longer text, more than sixteen bytes"',
  '"a longer text with an \\"escape\\""', '"a\tb"', '"open', "[1, {\"a\": 2}]", "{}", "[", "1 2",
}, "\0"))

local function json_text()
  local out = {}
  for i = 1, rand(5) - 1 do
    local fields = {}
    for f = 1, rand(4) do
      local value = rand(5) == 1 and pick(JSON_VALUES) or JSON_VALUES[rand(5)]
      local space = pick({ " ", " ", "", "  ", "\n", " /* c */ " })
      fields[f] = ('"%s"%s:%s%s'):format(
        rand(30) == 1 and "a" or KEYS[f],
        pick({ "", "", " " }),
        space,
        value
      )
    end
    out[i] = "{" .. table.concat(fields, pick({ ", ", ",", " , ", ",\n// c\n" })) .. "}"
  end
  return pick({ "[", "[\n", " [ " })
    .. table.concat(out, pick({ ",\n", ", ", "\n,", ",\r\n" }))
    .. "]\n"
end

-- A text decoded for storage: each number through ctx.number, and as storage has it (the short
-- integers from the bytes); then again as a stream does, for some of its columns only.
local function check_wanted(ext, text)
  local storage, codec = require("flatql.storage"), require("flatql.codec." .. ext)
  local ctx = storage.decoding({ name = ext }, { file = "f" })
  local one = {}
  for k, v in pairs(ctx) do
    one[k] = v
  end
  one.integers = nil
  local ok, t = pcall(codec.decode, text, one)
  local a = shown(ok, t)
  assert.are.equal(a, shown(pcall(codec.decode, text, ctx)), text)
  if not ok then
    return false
  end
  ctx.checked, ctx.wanted = true, {}
  for _, c in ipairs(t.columns) do
    ctx.wanted[c] = pick({ false, true, ext == "csv" and "integer" or true }) or nil
  end
  local got = codec.decode(text, ctx)
  assert.are.equal(#t.rows, #got.rows, text)
  for i, row in ipairs(t.rows) do
    for c, how in pairs(ctx.wanted) do
      local v, w = row[c], got.rows[i][c]
      if how == "integer" and type(w) == "number" then
        w = ("%.0f"):format(w)
      end
      assert.are.equal(v == nil and "-" or show(v), w == nil and "-" or show(w), text)
    end
  end
  return true
end

describe("the quick readers", function()
  for _, x in ipairs({ { "yaml", yaml_text }, { "csv", csv_text }, { "json", json_text } }) do
    it("give the same " .. x[1] .. " values for storage, and of the columns wanted", function()
      local good = 0
      for _ = 1, 10000 do
        good = good + (check_wanted(x[1], x[2]()) and 1 or 0)
      end
      assert.is_true(good > 2000 and good < 9800)
    end)
  end

  it("read the files of spec/ and example/ as the scanner does", function()
    local p = assert(io.popen("find spec example -name '*.yaml' -o -name '*.yml' -o -name '*.csv'"))
    local n = 0
    for path in p:lines() do
      local f = assert(io.open(path, "rb"))
      local text = f:read("*a")
      f:close()
      check(path:match("%.csv$") and "csv" or "yaml", text, path)
      n = n + 1
    end
    p:close()
    assert.is_true(n > 10)
  end)

  for _, x in ipairs({ { "yaml", yaml_text }, { "csv", csv_text } }) do
    local ext, make = x[1], x[2]
    it("read random " .. ext .. " texts as the scanner does", function()
      local good = 0
      for _ = 1, 20000 do
        good = good + (check(ext, make()) and 1 or 0)
      end
      -- (enough of both kinds)
      assert.is_true(good > 5000 and good < 19000)
    end)
  end
end)
