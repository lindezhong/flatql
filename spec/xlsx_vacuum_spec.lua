-- Workbooks written anew and copied: VACUUM, VACUUM INTO, the shell's .save; and that a value a
-- file should not have is found, and metadata made, the same way whatever the file's format.
local cli = require("flatql.cli")
local flatql = require("flatql")
local helpers = require("spec.helpers")
local W = require("spec.xlsxbook")
local zip = require("flatql.codec.zip")

describe("copies of workbooks", function()
  local dir, db
  local options = {
    mkdir = function(p)
      helpers.mkdir(p)
      return true
    end,
  }
  local function open(path)
    if db then
      db:close()
    end
    db = assert(flatql.open(path or dir, options))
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
  local function run(...)
    for _, sql in ipairs({ ... }) do
      local ok, err = db:exec(sql)
      assert(ok, err and (sql .. ": " .. err.message))
    end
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
  local function write(name, text)
    local f = assert(io.open(dir .. "/" .. name, "wb"))
    f:write(text)
    f:close()
  end
  local function part(name, file)
    local f = assert(io.open(dir .. "/" .. (file or "s.xlsx"), "rb"))
    local text = f:read("*a")
    f:close()
    return (zip.data(assert(zip.read(text)), name))
  end
  local function f(text, v)
    return ("<c%%s><f>%s</f><v>%s</v></c>"):format(text, v)
  end

  it("takes out blank rows, and shares each text once", function()
    write(
      "s.xlsx",
      W.make({
        sheets = {
          {
            name = "t",
            rows = { { "id", "x" }, { 1, "a" }, {}, { 2, "b" }, {}, {}, { 3, "a" } },
          },
          { name = "u", rows = { { "v" }, { f("t!A7", 3) }, { f("SUM(t!A2:A7)", 6) } } },
        },
      })
    )
    open()
    run("INSERT INTO s.t VALUES (4, 'b')")
    assert.is_truthy(part("xl/worksheets/sheet1.xml"):find("inlineStr", 1, true))
    run("VACUUM s")
    assert.are.same({ "1|a", "2|b", "3|a", "4|b" }, all("SELECT * FROM s.t"))
    local text = part("xl/worksheets/sheet1.xml")
    assert.is_nil(text:find("inlineStr", 1, true))
    assert.is_truthy(text:find('<c r="A5"', 1, true))
    assert.is_nil(text:find('<c r="A6"', 1, true))
    local formulas = {}
    for one in part("xl/worksheets/sheet2.xml"):gmatch("<f>([^<]*)") do
      formulas[#formulas + 1] = one
    end
    assert.are.same({ "t!A4", "SUM(t!A2:A4)" }, formulas)
    local r = part("xl/_rels/workbook.xml.rels"):match('Target="([^"]*sharedStrings[^"]*)"')
    local strings = part(r:match("^/(.*)") or "xl/" .. r)
    assert.are.equal(5, select(2, strings:gsub("<si>", "")), strings) -- id, x, a, b, v
    run("UPDATE s.t SET x = 'c' WHERE id = 3", "INSERT INTO s.t VALUES (5, 'a')")
    open()
    assert.are.same({ "1|a", "2|b", "3|c", "4|b", "5|a" }, all("SELECT * FROM s.t"))
  end)

  it("copies a workbook, and any database as one", function()
    open()
    run(
      "CREATE TABLE t (id INTEGER PRIMARY KEY, a DECIMAL(6,2) CHECK (a > 0), d DATE)",
      "INSERT INTO t VALUES (1, 2.5, '2026-02-03')",
      "CREATE TABLE u (x TEXT) USING csv",
      "INSERT INTO u VALUES ('007')",
      "CREATE VIEW v AS SELECT x FROM u",
      "VACUUM INTO '" .. dir .. "/copy.xlsx'",
      "CREATE DATABASE s USING xlsx",
      "CREATE TABLE s.k (y INTEGER)",
      "INSERT INTO s.k VALUES (5)",
      "VACUUM s INTO '" .. dir .. "/again.xlsx'"
    )
    local ok, err = db:exec("VACUUM s INTO '" .. dir .. "/other'")
    assert.is_nil(ok)
    assert.is_truthy(err.message:find("^VACUUM INTO copies a workbook to a %.xlsx file, not to "))
    open(dir .. "/copy.xlsx")
    assert.are.same({ "1|2.50|2026-02-03" }, all("SELECT * FROM t"))
    assert.are.same({ "007" }, all("SELECT * FROM v"))
    assert.are.same({ "ok" }, all("PRAGMA integrity_check"))
    open(dir .. "/again.xlsx")
    assert.are.same({ "5" }, all("SELECT * FROM k"))
  end)

  it(".save puts a workbook where one is, and tables of files into one", function()
    local function shell(...)
      local out = { write = function() end, flush = function() end }
      local said = {}
      local err = {
        write = function(_, ...)
          said[#said + 1] = table.concat({ ... })
        end,
        flush = function() end,
      }
      cli.main({ ... }, {
        stdin = {
          lines = function()
            return function() end
          end,
        },
        stdout = out,
        stderr = err,
      })
      assert.are.equal("", table.concat(said))
    end
    open()
    run(
      "CREATE TABLE t (a INTEGER)",
      "INSERT INTO t VALUES (1)",
      "VACUUM INTO '" .. dir .. "/x.xlsx'"
    )
    run(
      "CREATE DATABASE s USING xlsx",
      "CREATE TABLE s.k (y INTEGER)",
      "INSERT INTO s.k VALUES (5)"
    )
    shell(dir, ".save " .. dir .. "-saved")
    open(dir .. "-saved")
    assert.are.same({ "5|1" }, all("SELECT * FROM s.k, main.t"))
    assert.are.same({ "xlsx" }, all("SELECT format FROM flatql.table_list WHERE name = 'k'"))
    shell(dir .. "/x.xlsx", ".save " .. dir .. "-files", ".save " .. dir .. "/y.xlsx")
    open(dir .. "-files")
    assert.are.same({ "1" }, all("SELECT * FROM t"))
    assert.are.same({ "json" }, all("SELECT format FROM flatql.table_list WHERE name = 't'"))
    open(dir .. "/y.xlsx")
    assert.are.same({ "1" }, all("SELECT * FROM t"))
    db:close()
    db = nil
    helpers.rmdir(dir .. "-saved")
    helpers.rmdir(dir .. "-files")
  end)

  -- The same values, put into each format's file by another program.
  it("finds a value that should not be there in any format alike", function()
    local COLUMNS = "(id INTEGER PRIMARY KEY, n INTEGER NOT NULL, d DECIMAL(6,2) CHECK (d > 0), "
      .. "v VARCHAR(3), u TEXT UNIQUE)"
    local bad = {
      { 1, 5, 1.5, "abc", "p" },
      { 2, false, 1.5, "abc", "q" }, -- NOT NULL
      { 3, 5, -1, "abc", "r" }, -- CHECK
      { 4, 5, 1.234, "abc", "s" }, -- digits
      { 5, 5, 1.5, "abcd", "t" }, -- length
      { 6, "many", 1.5, "abc", "v" }, -- type
      { 7, 5, 1.5, "abc", "p" }, -- UNIQUE
      { 7, 5, 1.5, "abc", "w" }, -- PRIMARY KEY
    }
    local NAMES = { "id", "n", "d", "v", "u" }
    local function files(rows)
      local json, csv, yaml, sheet = {}, { "id,n,d,v,u" }, {}, { NAMES }
      for i, r in ipairs(rows) do
        local j, c, y = {}, {}, {}
        for k, name in ipairs(NAMES) do
          local v = r[k]
          local text = v == false and "null"
            or type(v) == "string" and '"' .. v .. '"'
            or tostring(v)
          j[k] = ('"%s": %s'):format(name, text)
          c[k] = v == false and "" or tostring(v)
          y[k] = (k == 1 and "- " or "  ") .. name .. ": " .. text
        end
        json[i], csv[i + 1] = "{" .. table.concat(j, ", ") .. "}", table.concat(c, ",")
        yaml[i], sheet[i + 1] = table.concat(y, "\n"), r
      end
      write("a.json", "[\n" .. table.concat(json, ",\n") .. "\n]\n")
      write("b.csv", table.concat(csv, "\n") .. "\n")
      write("c.yaml", table.concat(yaml, "\n") .. "\n")
      write("s.xlsx", W.make({ sheets = { { name = "e", rows = sheet } } }))
    end
    files({ bad[1] })
    open()
    local TABLES = { "a", "b", "c", "s.e" }
    for _, name in ipairs(TABLES) do
      run("CREATE TABLE " .. name .. " " .. COLUMNS)
    end
    for i = 2, #bad do
      files(i == #bad and { bad[1], bad[i - 1], bad[i] } or { bad[1], bad[i] })
      local first
      for _, name in ipairs(TABLES) do
        open()
        local said = {}
        for _, sql in ipairs({
          "SELECT * FROM " .. name,
          ("PRAGMA main.integrity_check(%s)"):format(name):gsub("main(.*)s%.", "s%1"),
          "UPDATE " .. name .. " SET v = 'z' WHERE id = 1",
        }) do
          local ok, got = pcall(all, sql)
          got = ok and got or { type(got) == "table" and got.message or tostring(got) }
          for k, line in ipairs(got) do
            -- (where it is, and the table's name, are the format's)
            line = line
              :gsub("^sheet e, row %d+: ", "")
              :gsub("%f[%w]" .. name:match("%w$") .. "%f[^%w]", "T")
            said[#said + 1] = k .. " " .. line
          end
        end
        first = first or said
        assert.are.same(first, said, name .. " with row " .. i)
      end
    end
  end)

  it("makes no metadata for a file's rows, in any format", function()
    write("a.json", '[\n{"id": 1, "x": "p"}\n]\n')
    write("b.csv", "id,x\n1,p\n")
    write("c.yaml", "- id: 1\n  x: p\n")
    write("d.xlsx", W.make({ sheets = { { name = "d", rows = { { "id", "x" }, { 1, "p" } } } } }))
    for _, file in ipairs({ "a.json", "b.csv", "c.yaml", "d.xlsx" }) do
      local t = file:match("^%w")
      local function made()
        local at = io.open(dir .. "/." .. file .. ".flatql/indexes.json")
        if at then
          at:close()
        end
        return at ~= nil
          or os.rename(dir .. "/." .. file .. ".flatql", dir .. "/." .. file .. ".flatql") == true
      end
      open(dir .. "/" .. file)
      assert.are.same({ "1|p" }, all("SELECT * FROM " .. t))
      all("PRAGMA integrity_check")
      run(
        "INSERT INTO " .. t .. " VALUES (2, 'q'), (3, 'r')",
        "UPDATE " .. t .. " SET x = 's' WHERE id = 2",
        "DELETE FROM " .. t .. " WHERE id = 3"
      )
      open(dir .. "/" .. file)
      assert.are.same({ "1|p", "2|s" }, all("SELECT * FROM " .. t))
      assert.are.same(
        { "inferred" },
        all("SELECT type_source FROM flatql.table_list WHERE name = '" .. t .. "'")
      )
      assert.is_false(made(), file)
      run("CREATE TABLE " .. t .. " (id INTEGER PRIMARY KEY, x TEXT)")
      assert.is_true(made(), file)
    end
  end)
end)
