-- One parser reads many texts (parser.lua, new_parser): what it gives for a text does not
-- depend on the texts before. A new one is made after a text that raised.
local parser = require("flatql.parser")

-- What a text gives: its trees as text, whole, or its error with the place.
local function put(v, out, seen)
  if type(v) ~= "table" then
    out[#out + 1] = type(v) == "string" and ("%q"):format(v) or tostring(v)
    return
  elseif seen[v] then
    out[#out + 1] = "@" .. seen[v] -- (a node that is there twice)
    return
  end
  seen.n = seen.n + 1
  seen[v] = seen.n
  local keys = {}
  for k in pairs(v) do
    keys[#keys + 1] = k
  end
  table.sort(keys, function(a, b)
    if type(a) == type(b) and type(a) ~= "table" then
      return a < b
    end
    return type(a) < type(b)
  end)
  out[#out + 1] = "{"
  for _, k in ipairs(keys) do
    out[#out + 1] = tostring(k) .. "="
    put(v[k], out, seen)
    out[#out + 1] = ","
  end
  out[#out + 1] = "}"
end

local function result(sql, file, dynamic)
  local ok, r = pcall(parser.parse, sql, file, dynamic)
  if not ok then
    local e = r ---@type any
    return type(e) == "table" and ("error %s"):format(tostring(e)) or "raised " .. tostring(e)
  end
  local out = {}
  put(r, out, { n = 0 })
  return table.concat(out)
end

local function anew()
  assert.is_false((pcall(parser.parse, ")")))
end

-- The statements of the record files.
local function texts()
  local list = {}
  local p = assert(io.popen("find spec/sql spec/standard -name '*.test' | sort"))
  for path in p:lines() do
    local f = assert(io.open(path, "rb"))
    local block
    for line in f:lines() do
      line = line:gsub("\r$", "")
      if line:match("^statement ") or line:match("^query ") then
        block = {}
      elseif block and (line == "" or line == "----") then
        list[#list + 1] = table.concat(block, "\n")
        block = nil
      elseif block then
        block[#block + 1] = line
      end
    end
    if block then
      list[#list + 1] = table.concat(block, "\n")
    end
    f:close()
  end
  p:close()
  return list
end

describe("a parser used again", function()
  it("gives for each record's text what a new one gives", function()
    local list = texts()
    assert.is_true(#list > 5000)
    local errors = 0
    for _, sql in ipairs(list) do
      local again = result(sql)
      anew()
      local first = result(sql)
      if again ~= first then
        assert.are.equal(first, again, sql)
      end
      errors = errors + (first:sub(1, 5) == "error" and 1 or 0)
    end
    assert.is_true(errors > 50)
  end)

  it("keeps nothing of a text whose parts were tried in vain", function()
    local after = {
      "SELECT xmlelement(NAME a, xmlattributes(1 AS b)), xmlelement(NAME p:a)",
      "SELECT f(TABLE t), ?1, :a, ?",
      "SELECT a FROM t WHERE a = $1",
      "CREATE TRIGGER r AFTER INSERT ON t BEGIN SELECT 1; END",
      "UPDATE t FOR PORTION OF p FROM 1 TO 2 SET a = 1",
      [[SELECT * FROM t MATCH_RECOGNIZE (ORDER BY a ALL ROWS PER MATCH WITH UNMATCHED ROWS
        PATTERN (x y) DEFINE x AS a > 1)]],
      "(SELECT 1) UNION SELECT 2",
      "SELECT * FROM ((SELECT 1) UNION SELECT 2)",
      "SELECT x'1', $",
    }
    local before = {
      "SELECT xmlelement(WITH XMLNAMESPACES('u' AS p), XMLBINARY HEX NAME p:a, x'00')",
      "SELECT (WITH XMLNAMESPACES('u' AS p) x)",
      "CREATE FUNCTION f(a integer) RETURNS integer LANGUAGE SQL AS 'SELECT a + ?1'",
      [[SELECT * FROM t MATCH_RECOGNIZE (ORDER BY a ALL ROWS PER MATCH
        PATTERN (x {- y -}) DEFINE x AS a > 1)]],
      "SELECT ((((SELECT 1) + 1)))",
      "SELECT :a, ?7, ?",
      "SELECT * FROM ((SELECT 1) AS a JOIN t)",
    }
    for _, sql in ipairs(after) do
      anew()
      local want = result(sql)
      for _, was in ipairs(before) do
        anew()
        result(was)
        assert.are.equal(want, result(sql), was)
      end
    end
  end)

  it("names the file of each text, and reads one inside another", function()
    assert.is_truthy(result("SELECT 1", "one"):find("select", 1, true))
    assert.are.equal(
      'error flatql: two:1:8: near "FROM": syntax error (SYNTAX)',
      result("SELECT FROM", "two")
    )
    result("SELECT $1", "one", true)
    assert.is_truthy(result("SELECT ,", "three"):find("three:1:8", 1, true))
    local body = "CREATE FUNCTION f() RETURNS integer LANGUAGE SQL AS 'SELECT 1'; SELECT 2"
    assert.are.equal(2, #parser.parse(body))
    assert.are.equal(2, #parser.parse(body))
    local bad = result("SELECT 1; CREATE FUNCTION f() RETURNS integer LANGUAGE SQL AS 'SELEC 1'")
    assert.are.equal("error", bad:sub(1, 5))
    assert.are.equal(2, #parser.parse(body))
  end)

  it("does not change trees given before", function()
    local first = parser.parse("SELECT a, ? FROM t WHERE (SELECT 1) = 2")
    local out, again = {}, {}
    put(first, out, { n = 0 })
    parser.parse("SELECT xmlelement(NAME b) FROM u")
    put(first, again, { n = 0 })
    assert.are.equal(table.concat(out), table.concat(again))
  end)
end)
