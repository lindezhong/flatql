local E = require("flatql.error")

describe("flatql.error", function()
  it("raises errors with a code and a message", function()
    local ok, e = pcall(E.raise, "CONSTRAINT", "NOT NULL constraint failed: %s", "notes.title")
    ---@cast e flatql.Error
    assert.is_false(ok)
    assert.is_true(E.is(e))
    assert.is_true(E.is(e, "CONSTRAINT"))
    assert.is_false(E.is(e, "BUSY"))
    assert.are.equal("NOT NULL constraint failed: notes.title", e.message)
    assert.are.equal("flatql: NOT NULL constraint failed: notes.title (CONSTRAINT)", tostring(e))
  end)

  it("keeps a message without arguments as it is", function()
    local _, e = pcall(E.raise, "ERROR", "100% done")
    ---@cast e flatql.Error
    assert.are.equal("100% done", e.message)
  end)

  it("says where, when it knows", function()
    local _, e =
      pcall(E.raise_at, "SYNTAX", { file = "<sql>", line = 1, col = 8 }, "near %q", "FORM")
    assert.are.equal('flatql: <sql>:1:8: near "FORM" (SYNTAX)', tostring(e))
  end)

  it("refuses unknown codes", function()
    assert.has_error(function()
      E.new("NOPE", "x")
    end)
  end)

  it("turns any other error into an ERROR", function()
    local ok, e = E.pcall(function()
      error("boom", 0)
    end)
    assert.is_false(ok)
    assert.are.equal("ERROR", e.code)
    assert.are.equal("boom", e.message)
    local ok2, a, b = E.pcall(function(x)
      return x, nil
    end, 1)
    assert.are.same({ true, 1 }, { ok2, a, b })
  end)

  it("has a SQLSTATE, of its message or else of its code", function()
    local states = require("flatql.sqlstate")
    local function state(...)
      local _, e = pcall(E.raise, ...)
      ---@cast e flatql.Error
      return e.sqlstate
    end
    assert.are.equal("23502", state("CONSTRAINT", "NOT NULL constraint failed: %s", "t.a"))
    assert.are.equal("23000", state("CONSTRAINT", "a trigger's own words"))
    assert.are.equal("22012", state("ERROR", "division by zero"))
    assert.are.equal("42P01", state("ERROR", "no such table: %s", "t"))
    assert.are.equal("42000", state("ERROR", "something else"))
    assert.are.equal("42601", state("SYNTAX", 'near "x": syntax error'))
    assert.are.equal("40001", state("BUSY_SNAPSHOT", "changed"))
    for code in pairs(E.codes) do
      assert.are.equal(5, #states.of(code, ""), code)
    end
    local _, given = pcall(E.raise_state, "ERROR", "2201S", "bad %s", "pattern")
    ---@cast given flatql.Error
    assert.are.equal("2201S", given.sqlstate)
    assert.are.equal("bad pattern", given.message)
    local _, inner = E.pcall(function()
      error("boom", 0)
    end)
    assert.are.equal("XX000", inner.sqlstate)
  end)

  -- A message that is changed must not lose its SQLSTATE: each rule is of a text of the code.
  it("has no rule of a SQLSTATE without its message", function()
    local texts = {}
    for path in assert(io.popen("find lua -name '*.lua'")):lines() do
      if not path:find("sqlstate.lua", 1, true) then
        local f = assert(io.open(path, "rb"))
        local s = f:read("*a"):gsub('"%s*%.%.%s*"', "")
        f:close()
        for _, quote in ipairs({ '"', "'" }) do
          for x in s:gmatch(quote .. "([^\n" .. quote .. "]*)" .. quote) do
            texts[#texts + 1] = x
            texts[#texts + 1] = x:gsub("%%%d*[sd]", "x"):gsub("%%%%", "%%")
          end
        end
      end
    end
    local all, missing = table.concat(texts, "\n"), {}
    for code, rules in pairs(require("flatql.sqlstate").RULES) do
      for _, rule in ipairs(rules) do
        -- As lines of one text: ^ and $ are a line's ends, . any character of a line.
        local p = ("\n" .. rule[1]):gsub("^\n%^", "\n"):gsub("^\n([^\n])", function(c)
          return rule[1]:sub(1, 1) == "^" and "\n" .. c or c
        end)
        p = p:gsub("%$$", "\n"):gsub("%.%-", "[^\n]-")
        if not ("\n" .. all .. "\n"):find(p) then
          missing[#missing + 1] = code .. ": " .. rule[1]
        end
      end
    end
    assert.are.same({}, missing)
  end)
end)
