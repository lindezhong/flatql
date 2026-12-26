-- Row pattern recognition where a script cannot show it: long matches, and the time a pattern
-- that does not match takes (spec/sql/match_recognize.test has the statements).
local flatql = require("flatql")
local lexer = require("flatql.lexer")

local function kinds(sql)
  local out = {}
  for i, t in ipairs(lexer.tokenize(sql)) do
    out[i] = t.type == "op" and t.value or t.type
  end
  return table.concat(out, " ")
end

describe("a row pattern", function()
  local db

  local function one(sql, params)
    local n
    for row in db:rows(sql, params) do
      n = n or row.n
    end
    return n
  end

  setup(function()
    db = assert(flatql.open(":memory:"))
    assert(db:exec("CREATE TABLE t (i INTEGER PRIMARY KEY, v INTEGER)"))
    assert(
      db:exec([[WITH RECURSIVE c (i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM c WHERE i < 20000)
      INSERT INTO t SELECT i, i % 7 FROM c]])
    )
  end)

  teardown(function()
    db:close()
  end)

  it("matches as many rows as there are", function()
    local sql = "SELECT n FROM t MATCH_RECOGNIZE (ORDER BY i MEASURES count(*) AS n "
      .. "PATTERN (%s) DEFINE a AS %s)"
    assert.equal(20000, one(sql:format("a+", "TRUE")))
    assert.equal(20000, one(sql:format("(a | b)*", "v > 3")))
    -- a running aggregate goes on from the row before
    assert.equal(20000, one(sql:format("a+", "count(*) > 0 AND sum(v) >= 0")))
  end)

  -- Without the memory of failed places these take a time that grows with the square of the rows,
  -- or doubles with each: the test would not end.
  it("fails in a time that grows with the rows", function()
    local sql = "SELECT count(*) AS n FROM t MATCH_RECOGNIZE (ORDER BY i MEASURES 1 AS x "
      .. "PATTERN (%s) DEFINE z AS v < 0, b AS b.v >= 0 AND PREV(b.v) IS NOT NULL)"
    assert.equal(0, one(sql:format("a* b z")))
    assert.equal(0, one(sql:format("(a | b)* (b | c)+ z")))
  end)

  it("looks from each row of a window on, in a time that grows with the rows", function()
    local sql = "SELECT sum(k) AS n FROM (SELECT count(*) OVER w AS k FROM t WINDOW w AS (ORDER BY i "
      .. "ROWS BETWEEN CURRENT ROW AND %s AFTER MATCH SKIP %s PATTERN (%s) DEFINE %s))"
    assert.equal(0, one(sql:format("UNBOUNDED FOLLOWING", "TO NEXT ROW", "a* b z", "z AS v < 0")))
    assert.equal(
      20000,
      one(sql:format("UNBOUNDED FOLLOWING", "PAST LAST ROW", "a+", "a AS v >= 0"))
    )
    assert.equal(199955, one(sql:format("9 FOLLOWING", "TO NEXT ROW", "(a | b)*", "a AS v > 3")))
  end)

  it("counts parameters without its question marks", function()
    local sql = "SELECT i + ? AS n FROM t AS q MATCH_RECOGNIZE (ORDER BY i MEASURES last(i) AS i "
      .. "PATTERN (a? b?? c) DEFINE a AS v = ?) WHERE i > ? LIMIT 1"
    assert.equal(1002, one(sql, { 1000, 1, 1 }))
  end)

  it("has tokens of its own in PATTERN only", function()
    assert.equal("id ( ^ id { integer , } $ ) eof", kinds("pattern (^ a{2,} $)"))
    assert.equal("id ( id $ { - id - } ) eof", kinds("PATTERN (a$ {- b -})"))
    assert.equal("id ( ( id ) id ) id eof", kinds("pattern ((a) b) a$"))
    for _, sql in ipairs({ "a {", "pattern (a) {", "pattern ^" }) do
      assert.has_error(function()
        lexer.tokenize(sql)
      end)
    end
  end)
end)
