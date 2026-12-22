-- XQuery's regular expressions (regex.lua, unicode.lua). The syntax and the examples are those
-- of W3C XPath and XQuery Functions 3.1, 5.6.
local E = require("flatql.error")
local U = require("flatql.unicode")
local regex = require("flatql.regex")

local function test(pattern, s, flags)
  return regex.test(regex.compile(pattern, flags), s)
end

-- The first match and its groups as texts: "match|group 1|..." (- a group that is not there).
local function found(pattern, s, flags)
  local re = regex.compile(pattern, flags)
  local from, after, groups = regex.find(re, s, 1, true)
  if not from or not groups then
    return nil
  end
  local out = { s:sub(from, after - 1) }
  for k = 1, re.groups do
    local a, b = groups[2 * k], groups[2 * k + 1]
    out[k + 1] = a and b and s:sub(a, b - 1) or "-"
  end
  return table.concat(out, "|")
end

local function err(pattern, flags)
  local ok, e = pcall(regex.compile, pattern, flags)
  assert.is_false(ok)
  assert.is_true(E.is(e))
  return e.message
end

describe("regular expressions", function()
  it("match what W3C's examples say", function()
    assert.is_true(test("bra", "abracadabra"))
    assert.is_true(test("^a.*a$", "abracadabra"))
    assert.is_false(test("^bra", "abracadabra"))
    local poem = "Kaum hat dies der Hahn gesehen,\nF\195\164ngt er auch schon an zu kr\195\164hen:"
    assert.is_false(test("Kaum.*kr\195\164hen", poem))
    assert.is_true(test("Kaum.*kr\195\164hen", poem, "s"))
    assert.is_true(test("^Kaum.*gesehen,$", poem, "m"))
    assert.is_false(test("^Kaum.*gesehen,$", poem))
    assert.is_true(test("kaum", poem, "i"))
    assert.is_true(test("hello world", "helloworld", "x"))
    assert.is_false(test("hello[ ]world", "helloworld", "x"))
    assert.is_true(test("hello\\ sworld", "hello world", "x"))
    assert.is_false(test("hello world", "hello world", "x"))
    assert.is_false(test(".*", "abcd", "q"))
    assert.is_true(test("B. OBAMA", "Mr. B. Obama", "iq"))
    assert.are.equal("'a'|'", found("('|\").*\\1", "x'a'\""))
    for _, s in ipairs({ "Mum", "mom", "Dad", "DUD" }) do
      assert.is_true(test("^([md])[aeiou]\\1$", s, "i"))
    end
    local s = "ABCDEFGH(x"
    assert.are.equal("ABCDEFGH(|BCDEFGH(|EFGH(|GH(", found("A(BC(?:D(EF(GH[()]))))", s))
  end)

  it("take the first alternative, the most or the least a quantifier can", function()
    local cases = { -- pattern, text, match and groups
      { "a|ab", "ab", "a" },
      { "ab|a", "ab", "ab" },
      { "a*", "aaa", "aaa" },
      { "a*?", "aaa", "" },
      { "a+?", "aaa", "a" },
      { "a??b", "ab", "ab" },
      { "a{2}", "aaa", "aa" },
      { "a{2,}", "aaaa", "aaaa" },
      { "a{1,2}?", "aaa", "a" },
      { "<(.+)>", "<a><b>", "<a><b>|a><b" },
      { "<(.+?)>", "<a><b>", "<a>|a" },
      { "(a|b)*", "abc", "ab|b" }, -- the group's last text
      { "(a)|(b)", "b", "b|-|b" },
      { "(\\d+)-(\\d+)", "x12-34", "12-34|12|34" },
      { "(a)(b)(c)(d)(e)(f)(g)(h)(i)(j)\\10", "abcdefghijj", "abcdefghijj|a|b|c|d|e|f|g|h|i|j" },
      { "(a)\\10", "aa0", "aa0|a" }, -- \1 and a 0
      { "(x)?\\1a", "a", "a|-" }, -- a group without a text: the empty one
      { "(a*)*", "aa", "aa|aa" },
      { "(a*)+b\\1", "aab", "aab|" },
      { "^(a*)*b\\1$", "aaba", "aaba|a" }, -- the loop in two rounds
      { "", "a", "" },
      { "a||b", "b", "" },
      { "x^y", "xy", nil },
    }
    for _, c in ipairs(cases) do
      assert.are.equal(c[3], found(c[1], c[2]), c[1] .. " on " .. c[2])
    end
  end)

  it("have the classes of XML Schema, by Unicode", function()
    local cases = { -- pattern, text, flags, whether all of it matches
      { "\\d", "\217\163", nil, true }, -- an Arabic 3
      { "\\D", "\217\163", nil, false },
      { "\\w+", "a\195\1599+$", nil, true }, -- symbols are in \w,
      { "\\w", "_", nil, false }, -- punctuation is not
      { "\\W+", "_-. ", nil, true },
      { "\\i\\c*", ":a-1.\194\183", nil, true },
      { "\\i", "1", nil, false },
      { "\\I", "1", nil, true },
      { "\\C", " ", nil, true },
      { "\\p{L}+", "a\195\137\208\150", nil, true },
      { "\\p{Lu}", "a", "i", false }, -- a class has no case variants
      { "\\P{Lu}", "a", nil, true },
      { "\\p{IsBasicLatin}", "\195\137", nil, false },
      { "\\p{IsLatin-1Supplement}", "\195\137", nil, true },
      { "\\p{IsGreek}\\p{IsGreekandCoptic}", "\206\169\207\137", nil, true },
      { "[a-c]+", "abc", nil, true },
      { "[^a-c]", "b", nil, false },
      { "[a-z-[aeiou]]", "e", nil, false },
      { "[a-z-[aeiou]]", "k", nil, true },
      { "[^a-c-[x]]", "x", nil, false },
      { "[^a-c-[x]]", "y", nil, true },
      { "[\\d\\-x]+", "1-x", nil, true },
      { "[-a]+", "a-", nil, true },
      { "[a-]+", "a-", nil, true },
      { "[a^]+", "a^", nil, true },
      { "[\\]\\[]+", "[]", nil, true },
      { "[\\p{Nd}\\n]+", "1\n", nil, true },
      { "[A-Z]", "\226\132\170", "i", true }, -- the Kelvin sign: k's variant
      { "[A-Z-[IO]]", "i", "i", false },
      { "[^Q]", "q", "i", false },
      { "\207\131", "\207\130", "i", true }, -- the two small sigmas
      { "\\.\\\\\\?\\*\\+\\(\\)\\{\\}\\$\\-\\^\\|", ".\\?*+(){}$-^|", nil, true },
    }
    for _, c in ipairs(cases) do
      assert.are.equal(c[4], test("^(?:" .. c[1] .. ")$", c[2], c[3]), c[1] .. " on " .. c[2])
    end
  end)

  it("know SQL's newlines, \\r\\n as one", function()
    for _, nl in ipairs({ "\n", "\r", "\r\n", "\194\133", "\226\128\168", "\226\128\169" }) do
      assert.is_false(test("a.+b", "a" .. nl .. "b"))
      assert.is_true(test("^a.b$", "a" .. nl .. "b", "s"))
      assert.is_true(test("^a\\sb$", "a" .. nl .. "b"))
      assert.is_true(test("a$", "a" .. nl .. "b", "m"))
      assert.is_true(test("^b", "a" .. nl .. "b", "m"))
      assert.is_false(test("b$", "a" .. nl .. "b" .. nl))
      assert.is_true(test("b$", "a" .. nl .. "b" .. nl, "m"))
    end
    assert.is_true(test("^a\\r\\nb$", "a\r\nb"))
    assert.is_false(test("\\r$", "a\r\nb", "m"))
    assert.is_false(test("^\\n", "a\r\nb", "m"))
    assert.is_false(test("^$", "a\n", "m")) -- no line after the last newline
    assert.is_true(test("^$", "a\n\nb", "m"))
  end)

  it("are found from a place on", function()
    local re = regex.compile("a(b?)")
    assert.are.same({ 1, 3 }, { regex.find(re, "abxa", 1) })
    assert.are.same({ 4, 5 }, { regex.find(re, "abxa", 2) })
    assert.is_nil(regex.find(re, "abxa", 5))
    assert.are.same({ 5, 5 }, { regex.find(regex.compile("b*"), "abxa", 5) })
    assert.is_nil(regex.find(regex.compile("^a"), "aa", 2))
    assert.are.same({ 3, 4 }, { regex.find(regex.compile("^a", "m"), "a\na", 2) })
    assert.are.same({ 3, 5 }, { regex.find(regex.compile("(a)\\1"), "xbaa", 2) })
  end)

  it("take time linear in the text without back-references, else a limit of steps", function()
    local s = string.rep("a", 3000)
    local t = os.clock()
    assert.is_false(test("(a*)*b", s))
    assert.is_false(test("(a|aa)+$", s .. "b"))
    assert.is_false(test("(a|a|b)*c", s))
    assert.is_true(os.clock() - t < 5)
    ---@type boolean, any
    local ok, e = pcall(test, "^(a*)*(b)\\2$", s)
    assert.is_false(ok)
    assert.are.equal("a regular expression with back-references takes too many steps", e.message)
  end)

  it("are refused when wrong", function()
    local cases = {
      { "a(", "a ( without its )" },
      { "a)", "a ) without its (" },
      { "(?=a)", "(? without :" },
      { "[a", "a [ without its ]" },
      { "[]", "nothing between [ and ]" },
      { "[a[b]", "a [ in brackets must be escaped" },
      { "[z-a]", "a range in brackets" },
      { "[a-\\d]", "a range in brackets" },
      { "[[:alpha:]]", "a [ in brackets must be escaped" },
      { "a]", "a ] must be escaped" },
      { "a}", "a } must be escaped" },
      { "*a", "a quantifier with nothing before it" },
      { "a**", "a quantifier with nothing before it" },
      { "a{2,1}", "a quantifier" },
      { "a{,2}", "a quantifier" },
      { "a{x", "a quantifier" },
      { "a\\", "a \\ at the end" },
      { "\\b", "the escape \\b" },
      { "[\\1]", "the escape \\1" },
      { "\\1(a)", "no group for \\1 before it" },
      { "(a\\1)", "no group for \\1 before it" },
      { "\\pL", "\\p without a name in braces" },
      { "\\p{L", "\\p{ without its }" },
      { "\\p{Xx}", "no category or block Xx" },
      { "\\p{IsNowhere}", "no category or block IsNowhere" },
      { "((a{300}){300}){300}", "too complex" },
      { string.rep("(", 1000) .. string.rep(")", 1000), "too complex" },
    }
    for _, c in ipairs(cases) do
      assert.are.equal("invalid regular expression: " .. c[2], err(c[1]), c[1])
    end
    assert.are.equal('invalid regular expression flag: "g"', err("a", "ig"))
    assert.are.equal('invalid regular expression flag: "\195\169"', err("a", "\195\169"))
    assert.is_true(test("(", "a(", "q")) -- no metacharacters with q
  end)
end)

describe("unicode", function()
  it("has a category for every character, in order and without gaps", function()
    local total = 0
    for _, name in ipairs({ "L", "M", "N", "P", "S", "Z", "C" }) do
      local ranges = U.category(name) ---@cast ranges integer[]
      for i = 1, #ranges, 2 do
        assert.is_true(ranges[i] <= ranges[i + 1])
        assert.is_true(i == 1 or ranges[i] > ranges[i - 1] + 1)
        total = total + ranges[i + 1] - ranges[i] + 1
      end
    end
    assert.are.equal(U.MAX + 1, total)
    assert.is_nil(U.category("X"))
  end)

  it("has blocks and simple case mappings", function()
    assert.are.same({ 0, 127 }, { U.block("BasicLatin") })
    assert.are.same({ 0x370, 0x3FF }, { U.block("Greek") })
    assert.is_nil(U.block("basiclatin"))
    assert.are.equal(0xC9, U.upper(0xE9))
    assert.are.equal(0x450, U.lower(0x400))
    assert.are.equal(0x1E921, U.upper(0x1E943))
    assert.are.equal(48, U.upper(48))
    assert.are.same({ 0x4B, 0x6B, 0x212A }, U.variants()[0x6B])
  end)

  -- upper() and lower(): PostgreSQL's pg_unicode_fast gives the same.
  it("has full case mappings", function()
    assert.are.equal("STRASSE É ʼN FI X\0", U.to_upper("straße é ŉ ﬁ x\0"))
    assert.are.equal("i̇ é ǆ 𞤣", U.to_lower("İ É Ǆ 𞤁"))
    assert.are.equal("abc 1", U.to_lower("ABC 1"))
    -- twice the same: a mapping's result has none of its own
    for _, s in ipairs({ "ß ΐ ᾳ ﬃ ɐ ⱥ", "İ Ⱥ ẞ K Å" }) do
      assert.are.equal(U.to_upper(s), U.to_upper(U.to_upper(s)))
      assert.are.equal(U.to_lower(s), U.to_lower(U.to_lower(s)))
    end
  end)

  it("ends a word with a final sigma", function()
    assert.are.equal("σας σ ας. ασ'α α.ς", U.to_lower("ΣΑΣ Σ ΑΣ. ΑΣ'Α Α.Σ"))
    assert.are.equal(
      "éας\204\129 ʰσ aςʰ 1σ aς1",
      U.to_lower("ÉΑΣ\204\129 ʰΣ aΣʰ 1Σ aΣ1")
    )
  end)

  it("leaves bytes that are no character as they are", function()
    assert.are.equal("É\128SS\195", U.to_upper("é\128ß\195"))
    assert.are.equal("\195σ\255", U.to_lower("\195Σ\255"))
  end)
end)
