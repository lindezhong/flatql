-- LIKE and GLOB against SQLite's results (spec/golden/sqlite/pattern.tsv, make golden);
-- SIMILAR TO's matcher (PostgreSQL's meaning; spec/sql/standard.test has its SQL).
local pattern = require("flatql.pattern")

local function unquote(s)
  return (s:match("^'(.*)'$"):gsub("''", "'"))
end

describe("pattern", function()
  it("matches as SQLite's LIKE, LIKE ... ESCAPE and GLOB", function()
    local bad, n = {}, 0
    for line in io.lines("spec/golden/sqlite/pattern.tsv") do
      if line:sub(1, 1) ~= "#" then
        n = n + 1
        local p, s, like, esc, glob = line:match("^(.-)\t(.-)\t(.-)\t(.-)\t(.-)$")
        p, s = unquote(p), unquote(s)
        local got = {
          pattern.like(p, s) and "1" or "0",
          pattern.like(p, s, 92) and "1" or "0",
          pattern.glob(p, s) and "1" or "0",
        }
        local want = { like, esc, glob }
        for k = 1, 3 do
          if got[k] ~= want[k] then
            bad[#bad + 1] = ("%q vs %q: %s got %s, SQLite %s"):format(
              p,
              s,
              ({ "LIKE", "LIKE ESCAPE", "GLOB" })[k],
              got[k],
              want[k]
            )
          end
        end
      end
    end
    assert.is_true(n > 300)
    assert.are.same({}, bad)
  end)

  it("matches SIMILAR TO patterns", function()
    local cases = {
      { 'a|b#"bc#"', "abc", 35, true }, -- the parts' | are their own: (a|b)(bc)
      { 'a|b#"bc#"', "bbc", 35, true },
      { "(ab|a)(bc|c)", "abc", nil, true },
      { "a{0}b", "b", nil, true },
      { "a{1,}", "", nil, false },
      { "()*a", "a", nil, true },
      { "[a-c[:digit:]]+", "a1b2c3", nil, true },
      { "[^a-c]", "d", nil, true },
      { "[^a-c]", "b", nil, false },
      { "\\D\\s\\w", "x 1", nil, true }, -- \D \s \w (the escape \)
      { "#d", "7", 35, true }, -- any escape character gives the ARE's escapes
      { "a\\", "a", nil, true }, -- a last escape: nothing
      { "a{", "a{", nil, true }, -- { not before a digit: itself
      { "%", "", nil, true },
      { "", "", nil, true },
      { "", "a", nil, false },
    }
    for _, c in ipairs(cases) do
      assert.are.equal(c[4], pattern.similar(c[1], c[2], c[3]), c[1] .. " on " .. c[2])
    end
  end)

  it("runs SIMILAR TO in time linear in the text (no backtracking)", function()
    local s = string.rep("a", 2000)
    local t = os.clock()
    assert.is_false(pattern.similar("(a*)*(a|aa)*b", s))
    assert.is_false(pattern.similar("(a|a)*c", s))
    assert.is_true(pattern.similar("(a{1,10}){1,200}", s))
    assert.is_true(os.clock() - t < 5)
  end)

  it("takes the middle of a SUBSTRING pattern: shortest first part, longest middle", function()
    local cases = { -- pattern, text, result (PostgreSQL's)
      { 'a#"%#"g', "abcdefg", "bcdef" },
      { '%#"%#"%', "abcdefg", "abcdefg" },
      { 'a+#"a*#"a*', "aaaa", "aaa" },
      { '(a|ab)#"(c|bcd|b)*#"c?', "abc", "bc" },
      { 'a#"%g', "abcdefg", "bcdefg" }, -- one separator
      { "a%", "abc", "abc" }, -- none
      { "b%", "abc", nil },
      { '#"#"', "", "" },
      { 'a#"_#"c', "a\195\177c", "\195\177" },
    }
    for _, c in ipairs(cases) do
      assert.are.equal(c[3], pattern.similar_substring(c[1], c[2], 35), c[1] .. " on " .. c[2])
    end
    local t = os.clock()
    local s = string.rep("a", 5000)
    assert.are.equal(s:sub(2), pattern.similar_substring('(a|aa)+#"(a*)*#"(a|a)*', s, 35))
    assert.is_nil(pattern.similar_substring('(a*)*#"(a|a)*#"b', s, 35))
    assert.is_true(os.clock() - t < 5)
  end)

  it("refuses bad SIMILAR TO patterns with PostgreSQL's messages", function()
    local function err(p, esc)
      local ok, e = pcall(pattern.similar, p, "x", esc)
      assert.is_false(ok)
      return type(e) == "table" and e.message or tostring(e)
    end
    assert.are.equal("invalid regular expression: brackets [] not balanced", err("[a"))
    assert.are.equal("invalid regular expression: invalid repetition count(s)", err("a{3,2}"))
    assert.are.equal("invalid regular expression: invalid repetition count(s)", err("a{256}"))
    assert.are.equal("invalid regular expression: invalid escape \\ sequence", err("\\q"))
    assert.are.equal("invalid regular expression: invalid character class", err("[[:foo:]]"))
    assert.are.equal("invalid regular expression: invalid character range", err("[z-a]"))
    assert.are.equal("invalid regular expression: parentheses () not balanced", err("a)"))
  end)
end)
