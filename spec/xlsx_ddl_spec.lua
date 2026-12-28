-- Workbooks and their sheets made, changed and dropped by DDL: CREATE DATABASE ... USING xlsx,
-- CREATE, ALTER and DROP TABLE, DROP DATABASE; what the rest of the workbook says of them.
local flatql = require("flatql")
local helpers = require("spec.helpers")
local W = require("spec.xlsxbook")
local X = require("flatql.codec.xlsx.xml")
local zip = require("flatql.codec.zip")

describe("DDL of workbooks", function()
  local dir, db
  local now = 1.7e12
  local function open(path)
    if db then
      db:close()
    end
    db = assert(flatql.open(path or dir, {
      clock = function()
        now = now + 1000
        return now
      end,
      mkdir = function(p)
        helpers.mkdir(p)
        return true
      end,
    }))
  end
  before_each(function()
    dir = helpers.tmpdir()
    open()
  end)
  after_each(function()
    db:close()
    db = nil
    helpers.rmdir(dir)
  end)

  local function run(...)
    for _, sql in ipairs({ ... }) do
      local ok, err = db:exec(sql)
      assert(ok, err and (sql .. ": " .. err.message))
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
        t[i] = type(row[i]) == "number" and ("%.14g"):format(row[i]) or tostring(row[i])
      end
      out[#out + 1] = table.concat(t, "|")
    end
    return out
  end
  local function bytes(name)
    local f = io.open(dir .. "/" .. name, "rb")
    local s = f and f:read("*a")
    if f then
      f:close()
    end
    return s
  end
  local function write(name, text)
    local f = assert(io.open(dir .. "/" .. name, "wb"))
    f:write(text)
    f:close()
  end
  local function part(name, file)
    return (zip.data(assert(zip.read(assert(bytes(file or "s.xlsx")))), name))
  end
  local function sheets(file)
    local out = {}
    for name in part("xl/workbook.xml", file):gmatch('<sheet name="([^"]*)"') do
      out[#out + 1] = X.unescape(name)
    end
    return table.concat(out, ",")
  end
  -- Every part that is named is there, and every part that is there has a kind.
  local function whole(file)
    local archive = assert(zip.read(assert(bytes(file or "s.xlsx"))))
    local types = zip.data(archive, "[Content_Types].xml")
    for name in types:gmatch('PartName="/([^"]*)"') do
      assert.is_truthy(archive.by_name[name:lower()], name)
    end
    for _, e in ipairs(archive.entries) do
      local at, of = e.name:match("^(.-)_rels/(.*)%.rels$")
      if at then
        assert.is_truthy(of == "" or archive.by_name[(at .. of):lower()], e.name)
        for tag in zip.data(archive, e.name):gmatch("<Relationship [^>]*>") do
          local target = X.attr(tag, "Target")
          if X.attr(tag, "TargetMode") ~= "External" then
            local path = target:match("^/(.*)") or at .. target
            path = path:gsub("[^/]+/%.%./", "")
            assert.is_truthy(archive.by_name[path:lower()], e.name .. " -> " .. path)
          end
        end
      end
    end
  end

  it("makes a workbook, its tables' sheets, and reads them again", function()
    run("CREATE DATABASE s USING xlsx")
    assert.are.equal("Sheet1", sheets()) -- (Excel wants one)
    run("CREATE TABLE s.t (id INTEGER PRIMARY KEY, n DECIMAL(8,2) NOT NULL, d DATE, x TEXT)")
    assert.are.equal("t", sheets())
    run("INSERT INTO s.t VALUES (1, 2.5, '2026-03-01', '007')", "CREATE TABLE s.u (a)")
    whole()
    open()
    assert.are.equal("t,u", sheets())
    assert.are.same({ "1|2.50|2026-03-01|007" }, all("SELECT * FROM s.t"))
    assert.are.same(
      { "s|file|create" },
      all("SELECT name, kind, origin FROM flatql.database_list WHERE name = 's'")
    )
    assert.are.same({ "ok" }, all("PRAGMA integrity_check"))
    -- Alone it has all but what only the database has.
    open(dir .. "/s.xlsx")
    assert.are.equal("NOT NULL constraint failed: t.n", fails("INSERT INTO t (id) VALUES (2)"))
    assert.is_nil(bytes(".s.xlsx.flatql/tables.json"))
  end)

  it("makes one opened alone that is not there yet", function()
    open(dir .. "/new.xlsx")
    assert.are.same({}, all("SELECT name FROM flatql.table_list WHERE schema = 'main'"))
    assert.is_nil(bytes("new.xlsx"))
    run("CREATE TABLE a (x INTEGER)", "CREATE TABLE b (y TEXT)", "INSERT INTO b VALUES ('é')")
    whole("new.xlsx")
    open(dir .. "/new.xlsx")
    assert.are.same({ "é" }, all("SELECT * FROM b"))
  end)

  it("does all of a transaction, or nothing", function()
    run(
      "BEGIN",
      "CREATE DATABASE s USING xlsx",
      "CREATE TABLE s.t (a INTEGER)",
      "INSERT INTO s.t VALUES (1)"
    )
    run("CREATE TABLE j (a INTEGER)", "INSERT INTO j SELECT * FROM s.t", "ROLLBACK")
    assert.is_nil(bytes("s.xlsx"))
    assert.are.equal("no such table: s.t", fails("SELECT * FROM s.t"))
    run(
      "CREATE DATABASE s USING xlsx",
      "CREATE TABLE s.t (a INTEGER)",
      "INSERT INTO s.t VALUES (1)"
    )
    local before = bytes("s.xlsx")
    run(
      "BEGIN",
      "CREATE TABLE s.u (a)",
      "ALTER TABLE s.t RENAME TO v",
      "ALTER TABLE s.v ADD COLUMN b DEFAULT 3",
      "DROP TABLE s.u",
      "SAVEPOINT p",
      "DROP TABLE s.v",
      "ROLLBACK TO p",
      "INSERT INTO s.v VALUES (2, 4)"
    )
    assert.are.same({ "1|3", "2|4" }, all("SELECT * FROM s.v"))
    run("ROLLBACK")
    assert.are.equal(before, bytes("s.xlsx"))
    assert.are.same({ "1" }, all("SELECT * FROM s.t"))
    run(
      "BEGIN",
      "ALTER TABLE s.t RENAME TO old",
      "CREATE TABLE s.t (b TEXT)",
      "INSERT INTO s.t SELECT 'n' || a FROM s.old",
      "DROP TABLE s.old",
      "COMMIT"
    )
    assert.are.equal("t", sheets())
    assert.are.same({ "n1" }, all("SELECT * FROM s.t"))
    whole()
    -- Two new sheets at once.
    run(
      "BEGIN",
      "CREATE TABLE s.p (a)",
      "CREATE TABLE s.q (b)",
      "INSERT INTO s.q VALUES (8)",
      "COMMIT"
    )
    whole()
    open()
    assert.are.same({ "8" }, all("SELECT b FROM s.q"))
    assert.are.same({}, all("SELECT a FROM s.p"))
    run("DROP TABLE s.p", "DROP TABLE s.q")
    -- Dropped and made again.
    run(
      "BEGIN",
      "DROP DATABASE s",
      "CREATE DATABASE s USING xlsx",
      "CREATE TABLE s.w (a)",
      "COMMIT"
    )
    assert.are.equal("w", sheets())
    run("BEGIN", "DROP DATABASE s", "ROLLBACK")
    assert.are.same({}, all("SELECT * FROM s.w"))
    run("DROP DATABASE s")
    assert.is_nil(bytes("s.xlsx"))
  end)

  local function f(text, v)
    return ("<c%%s><f>%s</f><v>%s</v></c>"):format(text, v)
  end

  -- Two sheets with formulas of each other, one with notes and an Excel table.
  local function linked()
    write(
      "s.xlsx",
      W.make({
        sheets = {
          {
            name = "Data",
            rows = {
              { "id", "price", "tax", "sum" },
              { 1, 10, 2, f("Tab[[#This Row],[price]]+C2", 12) },
              { 2, 20, 4, f("B3+C3", 24) },
              { "Total", f("SUM(Tab[price])", 30), f("SUM(C2:C3)", 6), f("SUM(D2:D3)", 36) },
            },
            after = '<legacyDrawing r:id="v"/><tableParts count="1"><tablePart r:id="t"/></tableParts>',
            rels = {
              { "t", "table", "../tables/table1.xml" },
              { "c", "comments", "../comments1.xml" },
              { "v", "vmlDrawing", "../drawings/vmlDrawing1.vml" },
            },
          },
          {
            name = "other",
            rows = {
              { "k", "v" },
              { 1, f("Data!C2*2", 4) },
              { 2, f("SUM(Tab[tax],Data!$D$2:$D$3)", 42) },
            },
          },
          { name = "readme", rows = { { "a title", false, "x" }, { 1, 2, 3 } } },
        },
        parts = {
          ["xl/tables/table1.xml"] = W.table(
            1,
            "Tab",
            "A1:D4",
            { "id", "price", "tax", "sum" },
            ' totalsRowCount="1"'
          ):gsub(
            "(<tableColumns)",
            '<autoFilter ref="A1:D3"><filterColumn colId="1"/><filterColumn colId="3"/></autoFilter>%1'
          ),
          ["xl/comments1.xml"] = '<comments xmlns="'
            .. X.MAIN
            .. '"><authors><author>x</author></authors><commentList><comment ref="C1" authorId="0">'
            .. "<text><t>in percent, mostly</t></text></comment></commentList></comments>",
          ["xl/drawings/vmlDrawing1.vml"] = '<xml xmlns:v="urn:schemas-microsoft-com:vml"></xml>',
        },
        types = { ["xl/tables/table1.xml"] = "table", ["xl/comments1.xml"] = "comments" },
        workbook = '<definedNames><definedName name="p" localSheetId="1">Data!$B$2</definedName>'
          .. '<definedName name="q" localSheetId="0">Data!$C$2</definedName></definedNames>',
      })
    )
    open()
    whole()
    run("CREATE TABLE s.Data (id INTEGER PRIMARY KEY, price REAL, tax REAL, sum REAL)")
  end
  local function formulas(n)
    local out = {}
    local text = part(("xl/worksheets/sheet%d.xml"):format(n))
    for ref, one in text:gmatch('<c r="(%u+%d+)"[^>]*><f[^>]*>([^<]*)') do
      out[#out + 1] = ref .. "=" .. one
    end
    return table.concat(out, " ")
  end

  it("renames a sheet in every formula and name", function()
    linked()
    run('ALTER TABLE s.Data RENAME TO "It\'s 2026"')
    assert.are.equal("It's 2026,other,readme", sheets())
    assert.are.equal("B2='It''s 2026'!C2*2 B3=SUM(Tab[tax],'It''s 2026'!$D$2:$D$3)", formulas(2))
    assert.is_truthy(part("xl/workbook.xml"):find("'It''s 2026'!$B$2<", 1, true))
    assert.are.same({ "1|10|2|12", "2|20|4|24" }, all('SELECT * FROM s."It\'s 2026"'))
    whole()
  end)

  it("drops, adds and renames columns, an Excel table's too", function()
    linked()
    run("ALTER TABLE s.Data RENAME COLUMN price TO net")
    assert.are.equal(
      "D2=Tab[[#This Row],[net]]+C2 D3=B3+C3 B4=SUM(Tab[net]) C4=SUM(C2:C3) D4=SUM(D2:D3)",
      formulas(1)
    )
    run("ALTER TABLE s.Data DROP COLUMN tax")
    assert.are.equal(
      "C2=Tab[[#This Row],[net]]+#REF! C3=B3+#REF! B4=SUM(Tab[net]) C4=SUM(C2:C3)",
      formulas(1)
    )
    assert.are.equal("B2=#REF!*2 B3=SUM(#REF!,Data!$C$2:$C$3)", formulas(2))
    local text = part("xl/tables/table1.xml")
    assert.is_truthy(text:find('ref="A1:C4"', 1, true))
    assert.is_truthy(
      text:find(
        '<autoFilter ref="A1:C3"><filterColumn colId="1"/><filterColumn colId="2"/>',
        1,
        true
      ),
      text
    )
    assert.is_truthy(
      text:find(
        '<tableColumns count="3"><tableColumn id="1" name="id"/><tableColumn id="2" name="net"/><tableColumn id="4" name="sum"/>',
        1,
        true
      )
    )
    assert.is_nil(part("xl/comments1.xml"):find("percent"))
    run("ALTER TABLE s.Data ADD COLUMN note TEXT DEFAULT 'new'")
    text = part("xl/tables/table1.xml")
    assert.is_truthy(text:find('ref="A1:D4"', 1, true))
    assert.is_truthy(text:find('<tableColumn id="5" name="note"/>', 1, true))
    assert.are.same({ "1|10|12|new", "2|20|24|new" }, all("SELECT * FROM s.Data"))
    run("INSERT INTO s.Data (id, net) VALUES (3, 30)")
    open()
    assert.are.same({ "3|30|NULL|new" }, all("SELECT * FROM s.Data WHERE id = 3"))
    whole()
  end)

  it("drops a sheet with the parts only it has", function()
    linked()
    run("DROP TABLE s.Data")
    assert.are.equal("other,readme", sheets())
    assert.are.equal("B2=#REF!*2 B3=SUM(#REF!,#REF!)", formulas(2))
    for _, name in ipairs({
      "xl/worksheets/sheet1.xml",
      "xl/worksheets/_rels/sheet1.xml.rels",
      "xl/tables/table1.xml",
      "xl/comments1.xml",
      "xl/drawings/vmlDrawing1.vml",
    }) do
      assert.is_nil(part(name), name)
    end
    local text = part("xl/workbook.xml")
    assert.is_truthy(
      text:find(
        '<definedNames><definedName name="p" localSheetId="0">#REF!</definedName></definedNames>',
        1,
        true
      ),
      text
    )
    whole()
    assert.are.equal(
      "cannot drop database s: its workbook has the sheet readme, which is no table",
      fails("DROP DATABASE s")
    )
    run("DROP TABLE IF EXISTS s.other")
  end)

  it("adds a column beside an Excel table, what is there moving right", function()
    write(
      "s.xlsx",
      W.make({
        sheets = {
          {
            name = "t",
            rows = { { "id", "mine" }, { 1, "x" }, { 2, f("A2", 1) } },
            after = '<tableParts count="1"><tablePart r:id="t"/></tableParts>',
            rels = { { "t", "table", "../tables/table1.xml" } },
          },
          { name = "u", rows = { { "v" }, { f("t!B3", 1) } } },
        },
        parts = { ["xl/tables/table1.xml"] = W.table(1, "Tab", "A1:A3", { "id" }) },
        types = { ["xl/tables/table1.xml"] = "table" },
      })
    )
    open()
    run("CREATE TABLE s.t (id INTEGER)", "ALTER TABLE s.t ADD COLUMN n INTEGER DEFAULT 5")
    assert.are.same({ "1|5", "2|5" }, all("SELECT * FROM s.t"))
    assert.are.equal("C3=A2", formulas(1))
    assert.are.equal("A2=t!C3", formulas(2))
    whole()
  end)

  it("gives a declared table the columns, or the sheet, that it lacks", function()
    run(
      "CREATE DATABASE s USING xlsx",
      "CREATE TABLE s.t (a INTEGER, b TEXT DEFAULT 'z')",
      "CREATE TABLE s.u (a)"
    )
    write("s.xlsx", W.make({ sheets = { { name = "t", rows = { { "a" }, { 1 } } } } }))
    assert.are.same({ "1|z" }, all("SELECT * FROM s.t"))
    assert.are.same({}, all("SELECT * FROM s.u"))
    run("INSERT INTO s.t VALUES (2, 'y')", "INSERT INTO s.u VALUES (3)")
    open()
    assert.are.equal("t,u", sheets())
    assert.are.same({ "2|y" }, all("SELECT * FROM s.t WHERE a = 2"))
    assert.are.same({ "3" }, all("SELECT * FROM s.u"))
    whole()
  end)

  it("keeps old versions of rows in a column of its own", function()
    run(
      "CREATE DATABASE s USING xlsx",
      "CREATE TABLE s.t (id INTEGER PRIMARY KEY, v INTEGER, a TIMESTAMP(3) WITH TIME ZONE GENERATED ALWAYS AS ROW START, "
        .. "b TIMESTAMP(3) WITH TIME ZONE GENERATED ALWAYS AS ROW END, PERIOD FOR SYSTEM_TIME (a, b)) WITH SYSTEM VERSIONING",
      "INSERT INTO s.t (id, v) VALUES (1, 10)",
      "UPDATE s.t SET v = 11"
    )
    open()
    assert.are.same({ "11" }, all("SELECT v FROM s.t"))
    assert.are.same(
      { "10", "11" },
      all(
        "SELECT v FROM s.t FOR SYSTEM_TIME FROM TIMESTAMP '2000-01-01 00:00:00+00' TO TIMESTAMP '2100-01-01 00:00:00+00' ORDER BY v"
      )
    )
  end)

  it(
    "gives the cells the format of the column's new type, but not over one somebody chose",
    function()
      run(
        "CREATE DATABASE s USING xlsx",
        "CREATE TABLE s.t (a TEXT, b INTEGER)",
        "INSERT INTO s.t VALUES ('2.5', 1), (NULL, 2)",
        "ALTER TABLE s.t ALTER COLUMN a TYPE DECIMAL(8,3)",
        "INSERT INTO s.t VALUES (7, 3)"
      )
      local styles = require("flatql.codec.xlsx.styles")
      local function codes()
        local out, book = {}, { text = part("xl/styles.xml") }
        local text = part("xl/worksheets/sheet2.xml") -- (sheet1 was the blank one)
        for tag in text:gmatch('<c r="%u[2-9][^>]*>') do
          out[#out + 1] = X.attr(tag, "r")
            .. " "
            .. tostring(styles.code(book, tonumber(X.attr(tag, "s")) or 0))
        end
        return table.concat(out, ", ")
      end
      assert.are.equal("A2 0.000, B2 nil, A3 0.000, B3 nil, A4 0.000, B4 nil", codes())
      assert.are.same({ "2.500|1", "NULL|2", "7.000|3" }, all("SELECT * FROM s.t"))
      run("ALTER TABLE s.t ALTER COLUMN a TYPE TEXT")
      assert.are.equal("A2 @, B2 nil, A3 @, B3 nil, A4 @, B4 nil", codes())
      assert.are.same({ "2.500|1", "NULL|2", "7.000|3" }, all("SELECT * FROM s.t"))
      whole()
    end
  )

  it("refuses what a workbook cannot be", function()
    run("CREATE DATABASE s USING xlsx", "CREATE TABLE s.t (a)")
    for sql, message in pairs({
      ['CREATE TABLE s."a/b" (a)'] = "a/b cannot be a sheet's name: it has one of [ ] : * ? / \\",
      ["ALTER TABLE s.t RENAME TO history"] = "history cannot be a sheet's name: Excel keeps it for itself",
      ["CREATE TABLE s.abcdefghijklmnopqrstuvwxyzabcdef (a)"] = "abcdefghijklmnopqrstuvwxyzabcdef cannot be "
        .. "a sheet's name: it is longer than 31 characters",
      ["CREATE TABLE s.u (a) USING json"] = "database s is a workbook: its tables are xlsx, not json",
      ["CREATE TABLE u (a) USING xlsx"] = "a file of the format xlsx is a database, not a table: "
        .. "CREATE DATABASE name USING xlsx",
      ["CREATE DATABASE u USING csv"] = "CREATE DATABASE ... USING wants xlsx or xlsm, not csv",
      ["CREATE DATABASE s USING xlsx"] = "database s already exists",
    }) do
      assert.are.equal(message, fails(sql))
    end
    run("CREATE DATABASE IF NOT EXISTS s USING xlsx", "CREATE DATABASE m USING xlsm")
    assert.is_truthy(part("[Content_Types].xml", "m.xlsm"):find("macroEnabled", 1, true))
  end)
end)
