-- Workbooks as databases, on disk: opened alone, in a directory, attached; which sheets are tables;
-- types inferred; what is refused and with which words; nothing is written by reading.
local flatql = require("flatql")
local F = require("flatql.fs")
local helpers = require("spec.helpers")
local W = require("spec.xlsxbook")

local function write(path, text)
  local f = assert(io.open(path, "wb"))
  f:write(text)
  f:close()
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

      it("refuses writes", function()
        write(dir .. "/data.xlsx", W.make({ sheets = USERS }))
        open(dir .. "/data.xlsx")
        for _, sql in ipairs({
          "INSERT INTO users VALUES (3, 'C')",
          "UPDATE users SET id = 1",
          "DELETE FROM users",
          "CREATE TABLE t (a)",
          "CREATE VIEW v AS SELECT 1",
          "DROP TABLE users",
        }) do
          assert.are.equal("READONLY", fails(db, sql).code, sql)
        end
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
