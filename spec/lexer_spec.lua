local L = require("flatql.lexer")

local function toks(sql)
  local out = {}
  for _, t in ipairs(L.tokenize(sql)) do
    if t.type ~= "eof" then
      out[#out + 1] = t.type .. ":" .. t.value
    end
  end
  return out
end

local function err(sql)
  local ok, e = pcall(L.tokenize, sql)
  assert.is_false(ok)
  ---@cast e flatql.Error
  return ("%s %d:%d %s"):format(e.code, e.line, e.col, e.message)
end

describe("lexer", function()
  it("splits keywords, names, literals and operators", function()
    assert.are.same(
      { "keyword:SELECT", "id:a", "op:,", "id:b", "keyword:FROM", "id:t", "op:;" },
      toks("select a, b FROM t;")
    )
  end)

  it("unquotes names in each of SQLite's three ways", function()
    assert.are.same({ "id:a b", "id:c", 'id:d"e', "id:f`g" }, toks([["a b" [c] "d""e" `f``g`]]))
    assert.are.equal('"', L.tokenize('"x"')[1].quoted)
    assert.are.equal("`", L.tokenize("`x`")[1].quoted)
    assert.are.equal("[", L.tokenize("[x]")[1].quoted)
    assert.is_nil(L.tokenize("x")[1].quoted)
  end)

  it("reads strings and blobs", function()
    assert.are.same({ "string:it's", "string:" }, toks("'it''s' ''"))
    assert.are.same({ "blob:\10\255", "blob:" }, toks("x'0aFF' X''"))
  end)

  it("reads numbers, with digit separators", function()
    assert.are.same(
      { "integer:42", "float:1.5", "float:.5", "float:1e3", "float:2.5E-3", "integer:0x1F" },
      toks("42 1.5 .5 1e3 2.5E-3 0x1F")
    )
    assert.are.same({ "integer:1000000", "float:1000.25" }, toks("1_000_000 1_000.2_5"))
    assert.are.same({ "integer:1", "id:e" }, toks("1 e"))
    assert.are.same({ "integer:1", "op:.", "id:x" }, toks("1 .x"))
  end)

  it("reads parameters", function()
    assert.are.same(
      { "variable:?", "variable:?12", "variable::a", "variable:@b", "variable:$c::d(e)" },
      toks("? ?12 :a @b $c::d(e)")
    )
  end)

  it("reads every operator", function()
    assert.are.same(
      { "op:==", "op:<=", "op:<>", "op:!=", "op:||", "op:->>", "op:->", "op:<<", "op:~", "op:&" },
      toks("== <= <> != || ->> -> << ~ &")
    )
  end)

  it("skips comments, an unterminated block comment included", function()
    assert.are.same({ "integer:1", "integer:2" }, toks("1 -- one\n/* two\n */ 2 /* open"))
  end)

  it("knows line and column", function()
    local t = L.tokenize("select\n  a,\n\tb")
    assert.are.same({ 1, 1 }, { t[1].line, t[1].col })
    assert.are.same({ 2, 3 }, { t[2].line, t[2].col })
    assert.are.same({ 3, 2 }, { t[4].line, t[4].col })
    assert.are.same({ 3, 3 }, { t[5].line, t[5].col }) -- eof
  end)

  it("keeps non-ASCII names", function()
    assert.are.same({ "id:名前", "id:café" }, toks("名前 café"))
  end)

  it("says where a token is wrong", function()
    assert.are.equal("SYNTAX 1:8 unrecognized token: 'abc", err("select 'abc"))
    assert.are.equal("SYNTAX 2:1 unrecognized token: 1a", err("select\n1a"))
    assert.are.equal("SYNTAX 1:1 unrecognized token: x'abc'", err("x'abc'"))
    assert.are.equal("SYNTAX 1:1 unrecognized token: 1__0", err("1__0"))
    assert.are.equal("SYNTAX 1:3 unrecognized token: !", err("a ! b"))
    assert.are.equal("SYNTAX 1:1 unrecognized token: [x", err("[x"))
  end)
end)
