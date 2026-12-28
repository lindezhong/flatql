-- A table's structure in the notes of its sheet's header cells (noteschema.lua, codec/xlsx/
-- notes.lua): read, enforced, kept as the table is, and left alone when they are not flatql's.
local flatql = require("flatql")
local helpers = require("spec.helpers")
local noteschema = require("flatql.noteschema")
local W = require("spec.xlsxbook")
local zip = require("flatql.codec.zip")
local X = require("flatql.codec.xlsx.xml")

describe("notes that define a table", function()
  local function parse(text)
    return noteschema.parse(text)
  end

  it("are a column's definition, its comment, the table's constraints", function()
    assert.are.same(
      { column = "decimal(8,2) CHECK (n > 0)", comment = "with tax", tables = {} },
      parse("decimal(8,2) CHECK (n > 0)\n-- with tax")
    )
    assert.are.same(
      {
        column = "INTEGER\nPRIMARY KEY",
        comment = "one\n\ntwo",
        tables = { "UNIQUE (a,\n b)", "CHECK (a < b)" },
        table_comment = "all of it",
      },
      parse(
        "INTEGER\r\nPRIMARY KEY\n-- one\n--\n-- two\nTABLE: UNIQUE (a,\n b)\ntable: CHECK (a < b)\nTABLE: -- all of it"
      )
    )
    assert.are.equal("TEXT", parse("Ana Lima:\nTEXT").column) -- Excel writes who wrote it
    assert.are.same({ column = "", comment = "only this", tables = {} }, parse("-- only this"))
  end)

  it("are nothing else a note may say", function()
    for _, text in ipairs({
      "",
      "in EUR, without tax",
      "Total amount",
      "Printed on paper",
      "Ana:\nplease check",
      "INTEGER)",
      "INTEGER, x TEXT",
      "INTEGER); DROP TABLE t; --",
      "TABLE: whatever",
      "TABLE: b INTEGER",
    }) do
      assert.is_nil(parse(text), text)
    end
    for _, text in ipairs({
      "VARCHAR(20)",
      "timestamp with time zone",
      "INTEGER ARRAY",
      "double precision",
      "ROW(a INTEGER, b TEXT)",
      "NOT NULL",
      "CHARACTER VARYING(5) CHARACTER SET UTF8",
      "interval day to second",
    }) do
      assert.is_truthy(parse(text), text)
    end
  end)
end)

describe("a sheet with notes", function()
  local dir, db
  before_each(function()
    dir = helpers.tmpdir()
  end)
  after_each(function()
    if db then
      db:close()
      db = nil
    end
    helpers.rmdir(dir)
  end)

  local function write(path, text)
    local f = assert(io.open(path, "wb"))
    f:write(text)
    f:close()
  end
  local function part(path, name)
    local f = assert(io.open(path, "rb"))
    local bytes = f:read("*a")
    f:close()
    return (zip.data(assert(zip.read(bytes)), name))
  end
  local function open(path)
    if db then
      db:close()
    end
    db = assert(flatql.open(path, {
      mkdir = function(p)
        helpers.mkdir(p)
        return true
      end,
    }))
    return db
  end
  local function run(...)
    for _, sql in ipairs({ ... }) do
      local ok, err = db:exec(sql)
      assert(ok, err and err.message)
    end
  end
  local function fails(sql)
    local ok, err = db:exec(sql)
    assert(not ok, "no error: " .. sql)
    return assert(err).message
  end
  local function all(sql)
    local out = {}
    for row in db:rows(sql) do
      local t = {}
      for i = 1, #row do
        t[i] = tostring(row[i])
      end
      out[#out + 1] = table.concat(t, "|")
    end
    return out
  end

  -- The notes of a workbook's comments part, a line each.
  local function notes(path, name)
    local out = {}
    for _, _, tag, inner in X.elements(part(path, name or "xl/comments1.xml") or "", "comment") do
      out[#out + 1] = X.attr(tag, "ref") .. " " .. X.unescape((inner:gsub("<[^>]*>", "")))
    end
    return out
  end

  local ROWS = {
    { "id", "customer", "amount", "paid", "memo" },
    { 1, "Ana", 12.5, true, "x" },
    { 2, "Ben", 8, false, "y" }, -- (false: no cell),
  }
  local NOTES = {
    A1 = "INTEGER PRIMARY KEY\nTABLE: UNIQUE (customer, amount)\nTABLE: -- all orders",
    B1 = "VARCHAR(20) NOT NULL",
    C1 = "Ana:\ndecimal(8,2) CHECK (amount > 0)\n-- with tax",
    D1 = "BOOLEAN DEFAULT false",
    E1 = "Please fill in",
  }
  local VML = '<xml xmlns:v="urn:schemas-microsoft-com:vml" xmlns:x="urn:schemas-microsoft-com:'
    .. 'office:excel"><v:shape id="_x0000_s1025"><x:ClientData ObjectType="Note"><x:Row>0</x:Row>'
    .. "<x:Column>4</x:Column></x:ClientData></v:shape></xml>"

  local function book(path, list)
    local refs, out = {}, {}
    for ref in pairs(list) do
      refs[#refs + 1] = ref
    end
    table.sort(refs)
    for i, ref in ipairs(refs) do
      out[i] = ('<comment ref="%s" authorId="0"><text><r><t xml:space="preserve">%s</t></r></text></comment>'):format(
        ref,
        X.of_text(list[ref])
      )
    end
    write(
      path,
      W.make({
        sheets = {
          {
            name = "orders",
            rows = ROWS,
            after = '<legacyDrawing r:id="v"/>',
            rels = {
              { "c", "comments", "../comments1.xml" },
              { "v", "vmlDrawing", "../drawings/vmlDrawing1.vml" },
            },
          },
        },
        parts = {
          ["xl/comments1.xml"] = '<comments xmlns="'
            .. X.MAIN
            .. '"><authors><author>Ana</author></authors><commentList>'
            .. table.concat(out)
            .. "</commentList></comments>",
          ["xl/drawings/vmlDrawing1.vml"] = VML,
        },
        types = { ["xl/comments1.xml"] = "comments" },
      })
    )
  end

  it("has the types and constraints they say, wherever the file is", function()
    book(dir .. "/a.xlsx", NOTES)
    for _, at in ipairs({ dir .. "/a.xlsx", dir }) do
      open(at)
      local t = at == dir and "a.orders" or "orders"
      assert.are.same(
        { "schema|id INTEGER pk1|customer VARCHAR(20) NOT NULL|amount decimal(8,2)" },
        all(
          "SELECT t.type_source || '|' || group_concat(c.name || ' ' || c.type || CASE WHEN c.pk > 0 "
            .. "THEN ' pk' || c.pk WHEN c.\"notnull\" THEN ' NOT NULL' ELSE '' END, '|') FROM "
            .. "flatql.table_list t, pragma_table_info('orders', '"
            .. (at == dir and "a" or "main")
            .. "') c WHERE t.name = 'orders' AND c.cid < 3 GROUP BY t.type_source"
        )
      )
      assert.are.same(
        { "12.50|true|x", "8.00|NULL|y" },
        all("SELECT amount, paid, memo FROM " .. t)
      )
      assert.are.equal(
        "UNIQUE constraint failed: orders.customer, orders.amount",
        fails("INSERT INTO " .. t .. " VALUES (3, 'Ana', 12.5, true, '')")
      )
      assert.are.equal(
        "CHECK constraint failed: amount > 0",
        fails("UPDATE " .. t .. " SET amount = -1")
      )
      assert.is_truthy(fails("INSERT INTO " .. t .. " (id, amount) VALUES (4, 1)"):find("NOT NULL"))
      assert.are.same({ "ok" }, all("PRAGMA integrity_check"))
    end
    assert.are.same(
      { "with tax|all orders" },
      all("SELECT col_description('a.orders', 3), obj_description('a.orders')")
    )
    -- A row put in has the types' cells; the notes stay as they are written.
    run("INSERT INTO a.orders (id, customer, amount) VALUES (3, 'Cid', '9.999')")
    assert.are.same({ "10.00|false" }, all("SELECT amount, paid FROM a.orders WHERE id = 3"))
    assert.are.equal(5, #notes(dir .. "/a.xlsx"))
    assert.are.equal("C1 " .. NOTES.C1, notes(dir .. "/a.xlsx")[3])
  end)

  it("says anew what a declared table is, only where that changed", function()
    book(dir .. "/a.xlsx", NOTES)
    open(dir .. "/a.xlsx")
    run(
      "CREATE TABLE orders (id INTEGER PRIMARY KEY, customer VARCHAR(30) NOT NULL, "
        .. "amount DECIMAL(8,2) CHECK (amount > 0), paid BOOLEAN DEFAULT false, memo TEXT, "
        .. "UNIQUE (customer, amount))",
      "COMMENT ON COLUMN orders.amount IS 'with tax'",
      "COMMENT ON TABLE orders IS 'every order'"
    )
    local got = notes(dir .. "/a.xlsx")
    assert.are.same({
      "A1 INTEGER PRIMARY KEY\nTABLE: UNIQUE (customer, amount)\nTABLE: -- every order",
      "B1 VARCHAR(30) NOT NULL",
      -- (the type was written otherwise, and is the same: its note was changed for its comment)
      "C1 DECIMAL(8,2) CHECK (amount > 0)\n-- with tax",
      "D1 BOOLEAN DEFAULT false",
      "E1 Please fill in", -- its reader's own
    }, got)
    assert.are.same(
      { "the notes of " .. dir .. "/a.xlsx are not table orders: column memo" },
      all("PRAGMA integrity_check")
    )
    local boxes = part(dir .. "/a.xlsx", "xl/drawings/vmlDrawing1.vml")
    assert.are.equal(4, select(2, boxes:gsub('ObjectType="Note"', "")))
    run("COMMENT ON COLUMN orders.amount IS NULL", "COMMENT ON TABLE orders IS NULL")
    got = notes(dir .. "/a.xlsx")
    assert.are.equal("A1 INTEGER PRIMARY KEY\nTABLE: UNIQUE (customer, amount)", got[1])
    assert.are.equal("C1 DECIMAL(8,2) CHECK (amount > 0)", got[3])
  end)

  it("gets notes only when it is asked to, and then keeps them", function()
    write(
      dir .. "/a.xlsx",
      W.make({
        sheets = {
          { name = "x", rows = { { "a" }, { 1 } } },
          {
            name = "t",
            rows = { { r = 3, false, "id", "n" }, { r = 4, false, 1, 2.5 } },
            after = '<pageMargins left="1" right="1" top="1" bottom="1" header="1" footer="1"/>'
              .. '<extLst><ext uri="{x}"/></extLst>',
          },
        },
      })
    )
    open(dir)
    run("CREATE TABLE a.x (a INTEGER NOT NULL)", "COMMENT ON TABLE a.x IS 'not there'")
    assert.is_nil(part(dir .. "/a.xlsx", "xl/comments1.xml"))
    run(
      "CREATE TABLE a.t (id INTEGER PRIMARY KEY, n DECIMAL(5,1) CHECK (n < 9)) WITH (schema = 'self')"
    )
    local want = { "B3 INTEGER PRIMARY KEY", "C3 DECIMAL(5,1) CHECK (n < 9)" }
    assert.are.same(want, notes(dir .. "/a.xlsx"))
    assert.is_truthy(
      part(dir .. "/a.xlsx", "xl/worksheets/sheet2.xml"):find(
        '/><legacyDrawing r:id="rId2"/><extLst>',
        1,
        true
      )
    )
    assert.are.same({ "1|2.5" }, all("SELECT * FROM a.t"))
    assert.are.same({ "ok" }, all("PRAGMA integrity_check"))
    -- One transaction: rows that move, and a note.
    run(
      "BEGIN",
      "INSERT INTO a.t VALUES (2, 3)",
      "COMMENT ON COLUMN a.t.n IS 'é & <b>'",
      "DELETE FROM a.t WHERE id = 1",
      "COMMIT"
    )
    want[2] = want[2] .. "\n-- é & <b>"
    assert.are.same(want, notes(dir .. "/a.xlsx"))
    assert.are.same({ "2|3.0" }, all("SELECT * FROM a.t"))
    run("BEGIN", "COMMENT ON COLUMN a.t.n IS 'gone'", "ROLLBACK")
    assert.are.same(want, notes(dir .. "/a.xlsx"))
    -- Sent alone, the file has all but what only the database has.
    helpers.mkdir(dir .. "/sent")
    local f = assert(io.open(dir .. "/a.xlsx", "rb"))
    write(dir .. "/sent/a.xlsx", f:read("*a"))
    f:close()
    open(dir .. "/sent/a.xlsx")
    assert.are.equal("CHECK constraint failed: n < 9", fails("INSERT INTO t VALUES (3, 9.5)"))
    assert.are.same({ "é & <b>" }, all("SELECT col_description('t', 2)"))
  end)

  it("says a domain by what it is, for who has no metadata", function()
    write(
      dir .. "/a.xlsx",
      W.make({ sheets = { { name = "t", rows = { { "id", "mail" }, { 1, "a@b" } } } } })
    )
    open(dir)
    run(
      "CREATE DOMAIN a.email AS VARCHAR(50) DEFAULT 'none' NOT NULL",
      "CREATE TABLE a.t (id INTEGER PRIMARY KEY, mail email) WITH (schema = 'self')"
    )
    assert.are.equal("B1 VARCHAR(50) NOT NULL DEFAULT 'none'", notes(dir .. "/a.xlsx")[2])
    assert.are.same({ "ok" }, all("PRAGMA integrity_check"))
  end)

  it("fails to read when its notes contradict each other, saying which file", function()
    book(dir .. "/a.xlsx", { A1 = "INTEGER\nTABLE: UNIQUE (other)" })
    open(dir .. "/a.xlsx")
    local err = fails("SELECT * FROM orders")
    assert.is_truthy(err:find("other", 1, true), err)
  end)
end)
