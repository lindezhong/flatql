-- Registered XML schemas (xmlschema.lua) where a script of statements cannot see them: closed and
-- opened again, in a copy, in an attached database, in a catalog written by hand; and the schemas
-- that are always there.
local flatql = require("flatql")
local helpers = require("spec.helpers")
local parse = require("flatql.xmlparse").parse
local xsd = require("flatql.xsd")
local check = require("flatql.xsdcheck")

local XS = '<xs:schema xmlns:xs="http://www.w3.org/2001/XMLSchema" '

local function none() end

describe("registered XML schemas", function()
  local dir, db

  before_each(function()
    dir = helpers.tmpdir()
    db = assert(flatql.open(dir))
  end)

  after_each(function()
    db:close()
    helpers.rmdir(dir)
  end)

  local function again()
    db:close()
    db = assert(flatql.open(dir))
  end

  local function rows(sql)
    local out = {}
    for row in assert(db:rows(sql)) do
      local v = {}
      for i, x in ipairs(getmetatable(row).values) do
        v[i] = tostring(x)
      end
      out[#out + 1] = table.concat(v, "|")
    end
    return out
  end

  local ELEMENTS = "SELECT xml_schema_name, xml_schema_element FROM "
    .. "information_schema.xml_schema_elements WHERE xml_schema_schema <> 'information_schema'"

  local function two()
    assert(db:exec("CREATE XMLSCHEMA z AS '" .. XS .. [[targetNamespace="u">
      <xs:element name="a" type="xs:int"/></xs:schema>']]))
    assert(db:exec("CREATE XMLSCHEMA b AS '" .. XS .. [[xmlns:u="u"><xs:import namespace="u"/>
      <xs:element name="c"><xs:complexType><xs:sequence><xs:element ref="u:a"/></xs:sequence>
      </xs:complexType></xs:element></xs:schema>']]))
  end

  it("have a file only when there is one", function()
    assert(db:exec("CREATE TABLE t (a INTEGER)"))
    local f = io.open(dir .. "/.flatql/xmlschemas.json", "rb")
    local text = f and f:read("*a") or "[]"
    if f then
      f:close()
    end
    assert.are.equal("[]", (text:gsub("%s", "")))
  end)

  it("are there after reopening and VACUUM, one that imports another too", function()
    two()
    local had = rows(ELEMENTS)
    assert.are.same({ "z|a", "b|c", "b|a" }, had)
    again()
    assert.are.same(had, rows(ELEMENTS))
    assert(db:exec("VACUUM"))
    again()
    assert.are.same(had, rows(ELEMENTS))
    local ok, e = db:exec("DROP XMLSCHEMA z")
    assert.is_nil(ok)
    ---@cast e flatql.Error
    assert.are.equal("2BP01", e.sqlstate)
    assert(db:exec("DROP XMLSCHEMA z CASCADE"))
    again()
    assert.are.same({}, rows(ELEMENTS))
  end)

  it("are seen in an attached database", function()
    two()
    again()
    local other = assert(flatql.open(":memory:"))
    assert(other:exec("ATTACH '" .. dir .. "' AS o"))
    for r in other:rows("SELECT count(*) AS n FROM information_schema.xml_schemas") do
      assert.are.equal(5, r.n)
    end
    assert(other:exec("DROP XMLSCHEMA o.b"))
    other:close()
    again()
    assert.are.same({ "z|a" }, rows(ELEMENTS))
  end)

  it("written by hand are checked", function()
    two()
    db:close()
    local path = dir .. "/.flatql/xmlschemas.json"
    for _, c in ipairs({
      { '[{"schema":"main","name":"a"}]', "an XML schema needs its schema, name" },
      {
        '[{"schema":"main","name":"a","namespace":"","location":null,"text":"<a/>"},'
          .. '{"schema":"main","name":"A","namespace":"","location":null,"text":"<a/>"}]',
        "XML schema A is there twice",
      },
    }) do
      local f = assert(io.open(path, "wb"))
      f:write(c[1])
      f:close()
      local ok, e = pcall(function()
        db = assert(flatql.open(dir))
        rows("SELECT * FROM flatql.xmlschemas")
      end)
      assert.is_false(ok)
      assert.matches(c[2], tostring(type(e) == "table" and e.message or e), 1, true)
    end
    os.remove(path)
    db = assert(flatql.open(dir))
  end)
end)

describe("the reader of XML schemas", function()
  local builtin = require("flatql.xsdbuiltin")
  local xs = xsd.read(parse(builtin.xs, {}), none, true)

  local function valid(schema, text)
    local S = xsd.read(parse(schema, {}), none)
    local doc, why = check.validate(S, parse(text, {}))
    return doc and "valid" or why
  end

  local function wrong(schema)
    local ok, e = pcall(xsd.read, parse(schema, {}), none)
    assert.is_false(ok)
    local err = e --[[@as any]]
    return type(err) == "table" and err.message or err
  end

  it("finds the schemas that are always registered valid", function()
    for _, name in ipairs({ "xs", "xsi", "sqlxml", "xml" }) do
      local doc, why = check.validate(xs, parse(builtin[name], {}))
      assert.are.same({ name, true }, { name, doc ~= nil or why })
    end
  end)

  it("compares counts, not copies", function()
    local s = XS
      .. [[><xs:element name="r"><xs:complexType><xs:sequence>
      <xs:element name="a" minOccurs="2000" maxOccurs="3000"/><xs:element name="b"/>
      </xs:sequence></xs:complexType></xs:element></xs:schema>]]
    local function doc(n)
      return "<r>" .. ("<a/>"):rep(n) .. "<b/></r>"
    end
    assert.are.equal("valid", valid(s, doc(2000)))
    assert.are.equal("valid", valid(s, doc(3000)))
    assert.are_not.equal("valid", valid(s, doc(1999)))
    assert.are_not.equal("valid", valid(s, doc(3001)))
  end)

  it("takes no content model that is ambiguous", function()
    assert.matches(
      "by which of two particles",
      wrong(XS .. [[><xs:element name="r"><xs:complexType><xs:sequence>
      <xs:element name="a" minOccurs="0"/><xs:element name="a"/>
      </xs:sequence></xs:complexType></xs:element></xs:schema>]])
    )
  end)

  it("reads a content model nested deep", function()
    local n = 150
    local s = XS
      .. '><xs:element name="r"><xs:complexType>'
      .. ("<xs:sequence>"):rep(n)
      .. '<xs:element name="a"/>'
      .. ("</xs:sequence>"):rep(n)
      .. "</xs:complexType></xs:element></xs:schema>"
    assert.are.equal("valid", valid(s, "<r><a/></r>"))
  end)
end)
