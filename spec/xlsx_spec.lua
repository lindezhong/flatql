-- Workbooks as databases, on disk: opened alone, in a directory, attached; which sheets are tables;
-- types inferred; what is refused and with which words; nothing is written by reading.
local flatql = require("flatql")
local F = require("flatql.fs")
local helpers = require("spec.helpers")
local W = require("spec.xlsxbook")
local zip = require("flatql.codec.zip")

local function write(path, text)
  local f = assert(io.open(path, "wb"))
  f:write(text)
  f:close()
end

local function read(path)
  local f = assert(io.open(path, "rb"))
  local s = f:read("*a")
  f:close()
  return s
end

local function fails(db, sql)
  local ok, err = db:exec(sql)
  assert(not ok, "no error: " .. sql)
  return assert(err)
end

local function all(db, sql)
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

local USERS = {
  { name = "users", rows = { { "id", "name" }, { 1, "Ana" }, { 2, "Ben" } } },
  { name = "Items", rows = { { "id", "price" }, { 1, 2.5 }, { 2, 3 } } },
  { name = "Sheet3", rows = {} },
  { name = "notes", rows = { { "a title", false, "x" }, { 1, 2, 3 } } },
}

for _, backend in ipairs(F.ORDER) do
  local forced = helpers.fs_backend()
  if (not forced or forced == backend) and F.available(backend) then
    describe("workbooks as databases (" .. backend .. ")", function()
      local dir, db
      local lists = backend ~= "stdlib"
      local function open(path, o)
        o = o or {}
        o.fs = backend
        o.mkdir = function(p)
          helpers.mkdir(p)
          return true
        end
        db = assert(flatql.open(path, o))
        return db
      end
      local function names(path)
        return table.concat(assert(F.open({ fs = backend }).listdir(path)), " ")
      end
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

      it("opens one alone: its sheets are main's tables", function()
        write(dir .. "/data.xlsx", W.make({ sheets = USERS }))
        open(dir .. "/data.xlsx")
        assert.are.same({ "1|Ana", "2|Ben" }, all(db, "SELECT * FROM users"))
        assert.are.same({ "1|2.5" }, all(db, "SELECT * FROM ITEMS WHERE id = 1"))
        assert.are.same(
          { "Items|2|xlsx|inferred", "users|2|xlsx|inferred" },
          all(
            db,
            "SELECT name, ncol, format, type_source FROM flatql.table_list WHERE schema = 'main'"
          )
        )
        assert.are.same(
          { "main|file|main" },
          all(db, "SELECT name, kind, origin FROM flatql.database_list WHERE seq = 0")
        )
      end)

      it("is a database of the directory it is in", function()
        write(dir .. "/data.xlsx", W.make({ sheets = USERS }))
        write(dir .. "/log.json", '[{"user": 2, "what": "in"}]')
        open(dir)
        assert.are.same(
          { "Ben|in" },
          all(db, "SELECT u.name, l.what FROM data.users u JOIN main.log l ON l.user = u.id")
        )
        assert.is_true(db:exec("USE data"))
        assert.are.same({ "2" }, all(db, "SELECT count(*) FROM users"))
        assert.are.same(
          { "data|file|subdir|true" },
          all(
            db,
            "SELECT name, kind, origin, is_current FROM flatql.database_list WHERE name = 'data'"
          )
        )
        assert.are.same(
          { "data|Items", "data|users" },
          all(
            db,
            "SELECT table_schema, table_name FROM information_schema.tables"
              .. " WHERE table_schema = 'data' ORDER BY 2"
          )
        )
      end)

      it("attaches", function()
        write(dir .. "/data.xlsx", W.make({ sheets = USERS }))
        open(":memory:")
        assert.is_true(db:exec(("ATTACH '%s/data.xlsx' AS d"):format(dir)))
        assert.are.same({ "1|Ana", "2|Ben" }, all(db, "SELECT * FROM d.users"))
      end)

      it("infers each column's type from its cells", function()
        write(
          dir .. "/t.xlsx",
          W.make({
            sheets = {
              {
                name = "t",
                rows = {
                  { "i", "r", "s", "b", "d", "ts", "mixed", "empty" },
                  {
                    1,
                    1,
                    "007",
                    true,
                    '<c%s s="1"><v>45658</v></c>',
                    '<c%s s="1"><v>45658</v></c>',
                    1,
                    false,
                  },
                  {
                    2,
                    1.5,
                    "x",
                    '<c%s t="b"><v>0</v></c>',
                    '<c%s s="1"><v>45659</v></c>',
                    '<c%s s="3"><v>45658.5</v></c>',
                    "a",
                  },
                },
              },
            },
          })
        )
        open(dir .. "/t.xlsx")
        local types = {}
        local _, def = db.dbs:find("main", "t")
        for _, c in ipairs(def.columns) do
          types[#types + 1] = c.affinity
        end
        assert.are.same(
          { "INTEGER", "REAL", "TEXT", "BOOLEAN", "DATE", "TIMESTAMP", "ANY", "ANY" },
          types
        )
        assert.are.same(
          {
            "1|1.0|007|true|2025-01-01|2025-01-01 00:00:00|1|NULL",
            "2|1.5|x|false|2025-01-02|2025-01-01 12:00:00|a|NULL",
          },
          all(
            db,
            "SELECT i, CAST(r AS TEXT), s, b, d, CAST(ts AS TEXT), mixed, coalesce(empty, 'NULL') FROM t"
          )
        )
      end)

      it("says why a sheet is no table, and lists the others", function()
        write(dir .. "/data.xlsx", W.make({ sheets = USERS }))
        open(dir .. "/data.xlsx")
        assert.are.equal(
          "sheet notes is no table: B1, a column's name, is empty",
          fails(db, "SELECT * FROM notes").message
        )
        assert.are.equal(
          "sheet Sheet3 is no table: it is empty",
          fails(db, "SELECT * FROM sheet3").message
        )
        assert.are.equal("no such table: nope", fails(db, "SELECT * FROM nope").message)
      end)

      -- The parts of a workbook on disk, by name.
      local function parts(path)
        local a = assert(zip.read(read(path)))
        local out = {}
        for _, e in ipairs(a.entries) do
          out[e.name] = zip.data(a, e.name)
        end
        return out, a
      end

      it("writes back only the cells that change", function()
        local path = dir .. "/data.xlsx"
        write(path, W.make({ sheets = USERS, parts = { ["xl/media/a.bin"] = "\1\2" } }))
        local before = parts(path)
        open(path)
        assert.is_true(db:exec("UPDATE users SET name = 'Benno' WHERE id = 2"))
        local after = parts(path)
        for name, text in pairs(before) do
          if name ~= "xl/worksheets/sheet1.xml" then
            assert.are.equal(text, after[name], name)
          end
        end
        assert.are.equal(
          (
            before["xl/worksheets/sheet1.xml"]:gsub(
              '<c r="B3" t="s"><v>%d+</v></c>',
              '<c r="B3" t="inlineStr"><is><t xml:space="preserve">Benno</t></is></c>'
            )
          ),
          after["xl/worksheets/sheet1.xml"]
        )
        local same = read(path)
        assert.is_true(db:exec("UPDATE users SET name = 'Benno' WHERE id = 2"))
        assert.are.equal(same, read(path))
      end)

      it("adds rows under the last, in its styles; several sheets are one write", function()
        local path = dir .. "/data.xlsx"
        write(
          path,
          W.make({
            sheets = {
              {
                name = "a",
                rows = {
                  { "id", "d", "x" },
                  { 1, '<c%s s="6"><v>45658</v></c>', '<c%s s="5"><v>2</v></c>' },
                  { false, '<c%s s="1"/>' },
                },
              },
              { name = "b", rows = { { "n" }, { 1 } } },
            },
          })
        )
        open(path)
        db:transaction(function()
          assert(db:exec("INSERT INTO a VALUES (2, '2025-01-02', 3.5), (3, NULL, NULL)"))
          assert(db:exec("UPDATE b SET n = 7"))
        end)
        local after = parts(path)
        assert.is_truthy(
          after["xl/worksheets/sheet1.xml"]:find(
            '<row r="3"><c r="A3"><v>2</v></c><c r="B3" s="1"><v>45659</v></c>'
              .. '<c r="C3" s="5"><v>3.5</v></c></row>'
              .. '<row r="4"><c r="A4"><v>3</v></c><c r="B4" s="1"/><c r="C4" s="5"/></row></sheetData>',
            1,
            true
          )
        )
        db:close()
        open(path)
        assert.are.same(
          { "1|2025-01-01|2", "2|2025-01-02|3.5", "3|NULL|NULL" },
          all(db, "SELECT id, d, CASE WHEN x = 2 THEN '2' ELSE CAST(x AS TEXT) END FROM a")
        )
        assert.are.same({ "7" }, all(db, "SELECT n FROM b"))
      end)

      it("keeps every type's values", function()
        local path = dir .. "/data.xlsx"
        local list = "i,r,d,big,df,s,b,bl,dt,t,ts,tz,iv,j,a,ro,x"
        local head = {}
        for n in list:gmatch("[^,]+") do
          head[#head + 1] = n
        end
        write(path, W.make({ sheets = { { name = "t", rows = { head } } }, pr = 'date1904="1"' }))
        open(path)
        assert(db:exec([[CREATE TABLE t (i INTEGER PRIMARY KEY, r REAL, d DECIMAL(8,2), big DECIMAL,
          df DECFLOAT, s TEXT, b BOOLEAN, bl BLOB, dt DATE, t TIME, ts TIMESTAMP, tz TIMESTAMPTZ,
          iv INTERVAL, j JSON, a INTEGER ARRAY, ro ROW(x INTEGER, y TEXT), x XML)]]))
        assert(db:exec([[INSERT INTO t VALUES (9007199254740991, 1e300, 12.5, 12345678901234567.89,
          1.50, '007', false, x'00ff', '1903-12-31', '23:59:59.999', '2026-01-02 03:04:05.678',
          '2026-01-02 03:04:05+02', INTERVAL '1 day 2 hours', '{"a":[1,"x"]}', ARRAY[1,2],
          ROW(1,'q'), '<a>1</a>')]]))
        assert(
          db:exec(
            "INSERT INTO t VALUES (2, 0.1, 0.05, 100, 1E+3, ' a\r\nb ', true, x'',"
              .. " '1904-01-01', '00:00', '1904-01-01', NULL, NULL, '\"str\"', ARRAY[], NULL, NULL)"
          )
        )
        assert(
          db:exec(
            "INSERT INTO t VALUES (3, -2.0, -1, 0.000001, NULL, '_x0041_', NULL, NULL,"
              .. " '9999-12-31', '12:00:00.123456', '2026-01-01 00:00:00.000001', NULL, NULL, 'null',"
              .. " NULL, NULL, NULL)"
          )
        )
        local casts = list:gsub("bl", "hex(bl)"):gsub("[^,]+", "CAST(%0 AS TEXT)")
        local want = all(db, "SELECT " .. casts .. " FROM t")
        db:close()
        open(path)
        assert.are.same(want, all(db, "SELECT " .. casts .. " FROM t"))
        assert.are.equal("12.50", all(db, "SELECT CAST(d AS TEXT) FROM t LIMIT 1")[1])
        assert.is_truthy(
          fails(db, "UPDATE t SET r = 1e999").message:find("cannot hold Inf", 1, true)
        )
        assert.are.equal(
          "a cell holds 32767 characters, not 32768",
          fails(db, ("UPDATE t SET s = '%s' WHERE i = 2"):format(("x"):rep(32768))).message
        )
      end)

      it("changes no formula, and has Excel compute them all again", function()
        local path = dir .. "/data.xlsx"
        write(
          path,
          W.make({
            sheets = {
              {
                name = "t",
                rows = {
                  { "a", "twice", "b" },
                  { 1, "<c%s><f>A2*2</f><v>2</v></c>", '<c%s t="b"><f>TRUE()</f><v>1</v></c>' },
                },
              },
            },
          })
        )
        open(path)
        assert.are.equal(
          "cannot update twice: cell B2 of sheet t has a formula",
          fails(db, "UPDATE t SET a = 5, twice = 3").message
        )
        assert.are.same({ "1|2|true" }, all(db, "SELECT * FROM t"))
        assert(db:exec("UPDATE t SET a = 5, twice = 2, b = false"))
        local after = parts(path)
        assert.is_truthy(
          after["xl/worksheets/sheet1.xml"]:find('<c r="B2"><f>A2*2</f><v>2</v></c>', 1, true)
        )
        assert.is_truthy(after["xl/workbook.xml"]:find('fullCalcOnLoad="1"', 1, true))
        assert.are.same({ "5|2|false" }, all(db, "SELECT * FROM t"))
      end)

      it("makes no metadata for tables that are inferred", function()
        write(dir .. "/data.xlsx", W.make({ sheets = USERS }))
        open(dir .. "/data.xlsx")
        assert(db:exec("INSERT INTO users VALUES (3, 'C')"))
        assert(db:exec("UPDATE users SET id = 9 WHERE id = 1"))
        assert.is_nil(io.open(dir .. "/.data.xlsx.flatql/tables.json"))
        assert(db:exec("CREATE VIEW v AS SELECT * FROM users WHERE id > 2"))
        assert.are.same({ "9|Ana", "3|C" }, all(db, "SELECT * FROM v"))
        io.close(assert(io.open(dir .. "/.data.xlsx.flatql/tables.json")))
      end)

      it("undoes a ROLLBACK, and does not write over another's change", function()
        local path = dir .. "/data.xlsx"
        write(path, W.make({ sheets = USERS }))
        local before = read(path)
        open(path)
        assert(db:exec("BEGIN"))
        assert(db:exec("UPDATE users SET id = id + 10"))
        assert(db:exec("INSERT INTO items VALUES (3, 4)"))
        assert(db:exec("ROLLBACK"))
        assert.are.equal(before, read(path))
        assert.are.same({ "1|Ana", "2|Ben" }, all(db, "SELECT * FROM users"))
        -- Two sheets are one file: whoever commits last sees that it changed.
        local other = assert(flatql.open(path, { fs = backend }))
        assert(db:exec("BEGIN"))
        assert(db:exec("UPDATE users SET id = 5 WHERE id = 1"))
        assert(other:exec("UPDATE items SET price = 1"))
        other:close()
        local err = fails(db, "COMMIT")
        assert.are.equal("BUSY_SNAPSHOT", err.code)
        assert.are.same({ "1" }, all(db, "SELECT id FROM users WHERE id < 2"))
        assert.are.same({ "2" }, all(db, "SELECT count(*) FROM items WHERE price = 1"))
      end)

      it("makes, removes and renames no sheet yet", function()
        write(dir .. "/data.xlsx", W.make({ sheets = USERS }))
        open(dir)
        for _, sql in ipairs({
          "CREATE TABLE data.t (a)",
          "DROP TABLE data.users",
          "DROP DATABASE data",
          "DELETE FROM data.users",
        }) do
          assert.are.equal("UNSUPPORTED", fails(db, sql).code, sql)
        end
        assert.are.same({ "1|Ana", "2|Ben" }, all(db, "SELECT * FROM data.users"))
      end)

      it("reads again what another program saved", function()
        write(dir .. "/data.xlsx", W.make({ sheets = USERS }))
        open(dir .. "/data.xlsx")
        assert.are.same({ "2" }, all(db, "SELECT count(*) FROM users"))
        assert.are.same({ "2" }, all(db, "SELECT count(*) FROM items"))
        write(
          dir .. "/data.xlsx",
          W.make({ sheets = { { name = "users", rows = { { "id" }, { 7 }, { 8 }, { 9 } } } } })
        )
        assert.are.same({ "3" }, all(db, "SELECT count(*) FROM users"))
        assert.are.equal("no such table: items", fails(db, "SELECT * FROM items").message)
      end)

      if lists then
        it("writes nothing when it is read", function()
          write(dir .. "/data.xlsx", W.make({ sheets = USERS }))
          open(dir)
          all(db, "SELECT * FROM data.users")
          all(db, "SELECT * FROM flatql.table_list")
          all(db, "PRAGMA integrity_check")
          db:close()
          db = nil
          open(dir .. "/data.xlsx")
          all(db, "SELECT * FROM users")
          db:close()
          db = nil
          assert.are.equal("data.xlsx", names(dir))
        end)

        it("passes over a workbook below the first level, and Excel's lock files", function()
          helpers.mkdir(dir .. "/sub")
          write(dir .. "/sub/data.xlsx", W.make({ sheets = USERS }))
          write(dir .. "/~$data.xlsx", "x")
          open(dir)
          assert.are.same(
            { "main", "temp", "flatql", "sub" },
            all(db, "SELECT name FROM flatql.database_list ORDER BY seq")
          )
          assert.are.equal(
            "cannot drop database sub: its directory holds data.xlsx, which is not a table's file",
            fails(db, "DROP DATABASE sub").message
          )
        end)

        it("wants names no other database has", function()
          helpers.mkdir(dir .. "/data")
          write(dir .. "/data.xlsx", W.make({ sheets = USERS }))
          local d, err = flatql.open(dir, { fs = backend })
          assert.is_nil(d)
          assert.are.equal("data and data are both the database data (design 7.9)", err.message)
          os.remove(dir .. "/data.xlsx")
          write(dir .. "/main.xlsx", W.make({ sheets = USERS }))
          d, err = flatql.open(dir, { fs = backend })
          assert.is_nil(d)
          assert.are.equal(
            "a workbook may not be named main.xlsx (a reserved database name)",
            err.message
          )
        end)

        it("opens a directory with a damaged workbook, which fails when it is read", function()
          write(dir .. "/bad.xlsx", "not a workbook")
          write(dir .. "/log.json", '[{"a": 1}]')
          open(dir)
          assert.are.same({ "1" }, all(db, "SELECT a FROM log"))
          local err = fails(db, "SELECT * FROM bad.t")
          assert.are.equal("CORRUPT", err.code)
          assert.are.equal("not a workbook: not a ZIP archive, or cut short", err.message)
        end)
      end

      it("is no format of a table", function()
        open(dir)
        assert.are.equal(
          "a file of the format xlsx is a database, not a table",
          fails(db, "CREATE TABLE t (a) USING xlsx").message
        )
        local d, err = flatql.open(dir, { fs = backend, format = "xlsx" })
        assert.is_nil(d)
        assert.are.equal("MISUSE", err.code)
      end)

      it("says where a value does not fit its column", function()
        write(
          dir .. "/data.xlsx",
          W.make({ sheets = { { name = "t", rows = { { "n" }, { 1 }, { "x" } } } } })
        )
        helpers.mkdir(dir .. "/.data.xlsx.flatql")
        write(
          dir .. "/.data.xlsx.flatql/tables.json",
          '[{"schema":"main","name":"t","type":"table","format":"xlsx"}]'
        )
        write(
          dir .. "/.data.xlsx.flatql/columns.json",
          '[{"schema":"main","tbl_name":"t","cid":0,"name":"n","type":"INTEGER","notnull":false,"pk":0}]'
        )
        open(dir .. "/data.xlsx")
        assert.are.equal(
          "sheet t, row 3: column n: TEXT value x does not fit its type INTEGER",
          fails(db, "SELECT * FROM t").message
        )
      end)
    end)
  end
end
