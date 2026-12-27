-- XML in the Lua API and in files (doc/sql.md#xml, doc/lua-api.md#values): its text, in both; and
-- the limits of what is read (xmlparse.lua).
local flatql = require("flatql")
local helpers = require("spec.helpers")
local parse = require("flatql.xmlparse")
local write = require("flatql.xmlwrite")

local NULL = flatql.NULL

local function one(db, sql, params)
  local row = db:rows(sql, params)()
  local v = {}
  for i = 1, #getmetatable(row).values do
    v[i] = row[i]
  end
  return v, row
end

local function with_dir(fn)
  local dir = helpers.tmpdir()
  fn(dir)
  helpers.rmdir(dir)
end

local function file(path, text)
  local f = assert(io.open(path, text and "wb" or "rb"))
  local had = text and f:write(text) or f:read("*a")
  f:close()
  return had
end

local function message(...)
  local ok, e = pcall(...)
  assert.is_false(ok)
  return type(e) == "table" and e.message or e
end

describe("XML in Lua", function()
  it("is its text, as it was written", function()
    local db = assert(flatql.open(":memory:"))
    local v, row = one(db, "SELECT XMLPARSE(DOCUMENT '<a ><b/></a >'), CAST(NULL AS XML)")
    assert.same({ "<a ><b/></a >", NULL }, v)
    assert.equal("xml", flatql.typeof(row, 1))
    v = one(db, "SELECT ARRAY[XMLPARSE(CONTENT 'x'), NULL], ROW(XMLPARSE(CONTENT '<y/>'), 1)")
    assert.same({ "x", NULL }, v[1])
    db:close()
  end)

  it("is given as a text or, in any encoding, as bytes", function()
    local db = assert(flatql.open(":memory:"))
    local utf16 = "\255\254<\0a\0>\0\233\0<\0/\0a\0>\0"
    local v = one(
      db,
      "SELECT CAST(? AS XML), XMLPARSE(DOCUMENT ?), XMLPARSE(DOCUMENT ?), ? IS DOCUMENT",
      { "<a/>", "<b/>", flatql.blob(utf16), NULL }
    )
    assert.same({ "<a/>", "<b/>", "<a>\195\169</a>", NULL }, v)
    db:close()
  end)

  it("is stored from a text that is well-formed", function()
    local db = assert(flatql.open(":memory:"))
    assert(db:exec("CREATE TABLE t (id INTEGER, x XML)"))
    assert(db:exec("INSERT INTO t VALUES (?, ?)", { 1, "<a/>" }))
    local ok, e = db:exec("INSERT INTO t VALUES (?, ?)", { 2, "<a>" })
    assert.is_nil(ok)
    assert.equal("2200N", (e or {}).sqlstate)
    ok, e = db:exec("INSERT INTO t VALUES (?, ?)", { 2, 5 })
    assert.is_nil(ok)
    assert.equal("42804", (e or {}).sqlstate)
    db:close()
  end)

  it("is a list of its items in a file when it is a sequence", function()
    for _, ext in ipairs({ "json", "yaml", "csv" }) do
      with_dir(function(dir)
        local db = assert(flatql.open(dir))
        assert(
          db:exec(
            "CREATE TABLE t (id INTEGER, s XML(SEQUENCE), a XML(SEQUENCE) ARRAY) USING " .. ext
          )
        )
        assert(db:exec([[INSERT INTO t VALUES
        (1, XMLFOREST(1 AS "a", 2 AS "b" RETURNING SEQUENCE), ARRAY[XMLTEXT('c' RETURNING SEQUENCE)]),
        (2, XMLTEXT('[1]'), ARRAY[XMLTEXT('d')]),
        (3, XMLCONCAT(XMLCOMMENT('c' RETURNING SEQUENCE), XMLTEXT('t' RETURNING SEQUENCE),
          XMLPI(NAME "p", 'v w' RETURNING SEQUENCE), XMLPI(NAME "e" RETURNING SEQUENCE),
          XMLTEXT('f') RETURNING SEQUENCE), NULL),
        (4, XMLCONCAT(XMLCAST(1 AS XML(SEQUENCE)), XMLCAST(DATE '2024-01-02' AS XML(SEQUENCE)),
          XMLCAST('b "c"' AS XML(SEQUENCE)) RETURNING SEQUENCE), NULL)]]))
        db:close()
        db = assert(flatql.open(dir))
        local rows = {}
        for r in
          db:rows("SELECT s AS s, s IS CONTENT AS c, a[1] IS CONTENT AS a FROM t ORDER BY id")
        do
          rows[#rows + 1] = { tostring(r.s), r.c, r.a }
        end
        assert.same({
          { "<a>1</a><b>2</b>", 0, 0 },
          { "[1]", 1, 1 },
          { "<!--c-->t<?p v w?><?e?>f", 0, NULL },
          { '1 2024-01-02 b "c"', 0, NULL },
        }, rows)
        local types = "$s[1] instance of xs:integer and $s[2] - xs:date('2024-01-01')"
          .. " = xs:dayTimeDuration('P1D') and $s[3] = 'b \"c\"'"
        local sql = "SELECT XMLCAST(XMLELEMENT(NAME a, XMLEXISTS('(1)[%s]' PASSING BY REF s AS \"s\")) "
          .. "AS INTEGER) FROM t WHERE id = 4"
        assert.same({ 1 }, (one(db, sql:format((types:gsub("'", "''"))))))
        db:close()
      end)
    end
  end)

  it("is no sequence when its file has something else", function()
    for _, s in ipairs({ '"[1]"', '[{"element":"<a"}]', '[{"element":"a"}]', '["a"]', '{"a":"b"}' }) do
      with_dir(function(dir)
        local db = assert(flatql.open(dir))
        assert(db:exec("CREATE TABLE t (id INTEGER, s XML(SEQUENCE)) USING json"))
        assert(db:exec("INSERT INTO t VALUES (1, NULL)"))
        db:close()
        local path = dir .. "/t.json"
        local had = file(path) --[[@as string]]
        file(path, (had:gsub('"s": null', function()
          return '"s": ' .. s
        end)))
        db = assert(flatql.open(dir))
        local ok, e = db:exec("SELECT s FROM t")
        assert.is_nil(ok)
        assert.matches("column s: invalid XML content", (e or {}).message)
        db:close()
      end)
    end
  end)

  it("is read by the XML option of its own connection", function()
    local a, b = assert(flatql.open(":memory:")), assert(flatql.open(":memory:"))
    assert(a:exec("SET XML OPTION DOCUMENT"))
    assert.same({ "x" }, (one(b, "SELECT CAST('x' AS XML)")))
    assert.matches("invalid XML document", message(one, a, "SELECT CAST('x' AS XML)"))
    assert.same({ "x" }, (one(b, "SELECT CAST('x' AS XML)")))
    a:close()
    b:close()
  end)
end)

describe("XML in files", function()
  for _, format in ipairs({ "json", "yaml", "csv" }) do
    it("is a string in " .. format, function()
      with_dir(function(dir)
        local db = assert(flatql.open(dir))
        local columns = "id INTEGER PRIMARY KEY, x XML, a XML ARRAY"
        assert(db:exec(("CREATE TABLE t (%s) USING %s"):format(columns, format)))
        assert(db:exec("INSERT INTO t VALUES (1, '<a b=\"1\">\n&amp;</a>', ARRAY['<b/>', NULL])"))
        -- the rows a file has are compared with those to be written
        assert(db:exec("INSERT INTO t VALUES (2, 'x', NULL), (3, NULL, NULL)"))
        assert(db:exec("UPDATE t SET x = '<c/>' WHERE id = 2"))
        db:close()
        db = assert(flatql.open(dir))
        assert.same(
          { '<a b="1">\n&amp;</a>', 1, 1 },
          (one(db, "SELECT x, x IS DOCUMENT, a[1] IS DOCUMENT FROM t WHERE id = 1"))
        )
        assert.same({ "<c/>", NULL }, (one(db, "SELECT x, a FROM t WHERE id = 2")))
        assert.same({ NULL }, (one(db, "SELECT x FROM t WHERE id = 3")))
        db:close()
      end)
    end)
  end

  it("is read whatever it is, and an error where it is used as XML", function()
    with_dir(function(dir)
      local db = assert(flatql.open(dir))
      assert(db:exec("CREATE TABLE t (id INTEGER, x XML) USING yaml"))
      db:close()
      file(dir .. "/t.yaml", "- id: 1\n  x: <a>\n- id: 2\n  x: <b/>\n")
      db = assert(flatql.open(dir))
      assert.same({ "<a>" }, (one(db, "SELECT x FROM t WHERE id = 1")))
      assert(db:exec("UPDATE t SET id = 3 WHERE id = 1"))
      assert.same({ 1 }, (one(db, "SELECT x IS DOCUMENT FROM t WHERE id = 2")))
      assert.matches("invalid XML", message(one, db, "SELECT x IS DOCUMENT FROM t WHERE id = 3"))
      db:close()
      assert.equal("- id: 3\n  x: <a>\n- id: 2\n  x: <b/>\n", file(dir .. "/t.yaml"))
    end)
  end)
end)

describe("reading XML", function()
  local function text(s, o)
    return write.write({ parse.parse(s, o or {}) })
  end

  it("replaces the entities of an internal DTD and adds its defaults", function()
    local dtd = '<!DOCTYPE a [<!ENTITY e "<b>1</b>&#38;amp;">'
      .. '<!ATTLIST a k CDATA "v" n NMTOKEN #IMPLIED>]>'
    local doc = parse.parse(dtd .. '<a n="  q  ">&e;</a>', {})
    assert.equal('<a n="q" k="v"><b>1</b>&amp;</a>', write.write({ doc.children[1] }))
  end)

  it("makes line ends one character, and writes what would be read otherwise", function()
    assert.equal("<a>\nb&#13;</a>", text("<a>\r\nb&#13;</a>"))
    assert.equal('<a x="&#9;&lt;&quot;"/>', text("<a x='&#9;&lt;\"'/>"))
    assert.equal("<a>&lt;&amp;&gt;</a>", text("<a><![CDATA[<&>]]></a>"))
  end)

  it("ends where entities would grow without end", function()
    local dtd = { '<!DOCTYPE a [<!ENTITY e0 "aaaaaaaaaa">' }
    for i = 1, 9 do
      dtd[#dtd + 1] = ('<!ENTITY e%d "%s">'):format(i, ("&e" .. i - 1 .. ";"):rep(10))
    end
    local bomb = table.concat(dtd) .. "]><a>&e9;</a>"
    assert.matches("invalid XML content", message(parse.parse, bomb, {}))
  end)

  it("ends at a depth no document has", function()
    local deep = ("<a>"):rep(100000) .. ("</a>"):rep(100000)
    assert.matches("invalid XML content", message(parse.parse, deep, {}))
    assert.equal(1500 * 7, #text(("<a>"):rep(1500) .. "x" .. ("</a>"):rep(1500)) - 1)
  end)

  it("keeps namespaces apart at any depth", function()
    local deep = ('<a xmlns="u" xmlns:p="t"><b xmlns="v" xmlns:p="w">'):rep(700)
    deep = deep .. "<p:x/>" .. ("</b></a>"):rep(700)
    assert.equal(deep, text(deep))
    assert.equal('<a xmlns="u"><b xmlns=""/><c/></a>', text('<a xmlns="u"><b xmlns=""/><c/></a>'))
    assert.matches("is not declared", message(parse.parse, '<a><b xmlns:p="u"/><p:c/></a>', {}))
    assert.matches("is not declared", message(parse.parse, '<a><b xmlns:p="u"></b><p:c/></a>', {}))
  end)

  it("says the line", function()
    assert.matches("at line 3$", message(parse.parse, "<a>\n<b>\n</a>", {}))
  end)

  it("warns of a column that has no mapping to XML (01010)", function()
    local warnings = {}
    local d = assert(flatql.open(":memory:", {
      on_event = function(e)
        warnings[#warnings + 1] = e.kind .. ": " .. e.message
      end,
    }))
    assert(d:exec("CREATE TYPE s AS (a INTEGER)"))
    assert(d:exec("CREATE TABLE t (a s, b INTEGER)"))
    assert(d:exec("SELECT table_to_xmlschema('t', FALSE, FALSE, '')"))
    assert.are.same({ 'warning: column cannot be mapped to XML: "a"' }, warnings)
    assert(d:exec([[CREATE PROCEDURE p(OUT st TEXT) BEGIN ATOMIC
      INSERT INTO t (b) SELECT 1 WHERE table_to_xml('t', FALSE, FALSE, '') IS DOCUMENT;
      GET DIAGNOSTICS CONDITION 1 st = RETURNED_SQLSTATE; END]]))
    for r in d:rows("CALL p(NULL)") do
      assert.are.equal("01010", r.st)
    end
    d:close()
  end)
end)
