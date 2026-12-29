-- `make test-xlsx`: whether the workbooks flatql writes are Excel's, as programs that are not
-- flatql see them. Microsoft's Open XML SDK checks the file format (make deps-xlsx, needs the
-- .NET SDK), LibreOffice computes the formulas again, openpyxl reads values, number formats and
-- notes. A tool that is not installed is said to be skipped, and the run then fails.
--   deps/lua/jit/bin/luajit scripts/test_xlsx.lua [FILE.xlsx]   (FILE: only check that one)
package.path = "./?.lua;" .. package.path
local tools = require("scripts.tools")

local WORK = "deps/xlsx-test"
local CHECK = "deps/xlsxcheck/xlsxcheck.dll"
local READ = "scripts/xlsxcheck/read.py"
local q = tools.q

local function output(cmd)
  local p = assert(io.popen(cmd .. " 2>&1"))
  local s = p:read("*a")
  p:close()
  return s
end

local function exists(path)
  local f = io.open(path, "rb")
  if f then
    f:close()
  end
  return f ~= nil
end

local failures, skipped = 0, 0

local function report(ok, what, detail)
  io.stdout:write(ok and "ok    " or "FAIL  ", what, "\n")
  if not ok then
    failures = failures + 1
    io.stdout:write((detail or ""):gsub("([^\n]+)", "      %1"), "\n")
  end
end

local function skip(what)
  skipped = skipped + 1
  io.stdout:write("SKIP  ", what, "\n")
end

-- The tools ------------------------------------------------------------------------------

local has = {
  sdk = exists(CHECK) and tools.run("command -v dotnet >/dev/null 2>&1"),
  office = tools.run("command -v soffice >/dev/null 2>&1"),
  openpyxl = tools.run("python3 -I -c 'import openpyxl' >/dev/null 2>&1"),
}

-- The Open XML SDK's errors in a file, a set of lines; none when it is valid.
local function errors_of(path)
  local out = output("DOTNET_CLI_TELEMETRY_OPTOUT=1 dotnet " .. q(CHECK) .. " " .. q(path))
  local errors, n = {}, 0
  for line in out:gmatch("[^\n]+") do
    if line:sub(1, 2) == "  " then
      errors[line], n = true, n + 1
    elseif not (line:match("^ok ") or line:match("^bad ")) then
      errors[line], n = true, n + 1 -- (it did not run)
    end
  end
  return errors, n, out
end

-- LibreOffice trusts the values a file has for its formulas; here it is to compute them all.
local ALWAYS = [[<?xml version="1.0" encoding="UTF-8"?>
<oor:items xmlns:oor="http://openoffice.org/2001/registry"
 xmlns:xs="http://www.w3.org/2001/XMLSchema"
 xmlns:xsi="http://www.w3.org/2001/XMLSchema-instance">
<item oor:path="/org.openoffice.Office.Calc/Formula/Load"><prop oor:name="OOXMLRecalcMode"
 oor:op="fuse"><value>0</value></prop></item></oor:items>
]]

local function profile()
  local settings = WORK .. "/office/user/registrymodifications.xcu"
  if not exists(settings) then
    tools.run("mkdir -p " .. q(WORK .. "/office/user"))
    local f = assert(io.open(settings, "wb"))
    f:write(ALWAYS)
    f:close()
  end
end

-- A workbook saved again by LibreOffice: its formulas have values then.
local function saved(path, dir)
  profile()
  return output(
    ("mkdir -p %s && soffice -env:UserInstallation=file://%s --headless --convert-to xlsx --outdir %s %s"):format(
      q(dir),
      q(output("pwd"):gsub("\n", "") .. "/" .. WORK .. "/office"),
      q(dir),
      q(path)
    )
  )
end

-- A workbook as LibreOffice has it after computing its formulas: a CSV text for each sheet.
local function computed(path)
  profile()
  local dir = WORK .. "/csv"
  tools.run("rm -rf " .. q(dir) .. " && mkdir -p " .. q(dir))
  local out = output(
    ("soffice -env:UserInstallation=file://%s --headless --convert-to %s --outdir %s %s"):format(
      q(output("pwd"):gsub("\n", "") .. "/" .. WORK .. "/office"),
      q("csv:Text - txt - csv (StarCalc):44,34,76,1,,0,false,true,false,false,false,-1"),
      q(dir),
      q(path)
    )
  )
  local sheets = {}
  for file in output("ls " .. q(dir)):gmatch("[^\n]+") do
    local name = file:match("%-([^%-]+)%.csv$")
    local f = io.open(dir .. "/" .. file, "rb")
    if name and f then
      sheets[name] = f:read("*a")
      f:close()
    end
  end
  return sheets, out
end

if not has.sdk then
  skip("the Open XML SDK's validator (make deps-xlsx; it needs the .NET SDK)")
end
if not has.office then
  skip("LibreOffice (soffice)")
end
if not has.openpyxl then
  skip("openpyxl (python3-openpyxl)")
end

tools.run("mkdir -p " .. q(WORK))

if arg[1] and arg[1] ~= "" then
  if has.sdk then
    local _, n, out = errors_of(arg[1])
    report(n == 0, arg[1] .. ": valid", out)
  end
  if has.office then
    for name, text in pairs((computed(arg[1]))) do
      io.stdout:write("--- ", name, " (LibreOffice)\n", text)
    end
  end
  if has.openpyxl then
    io.stdout:write("--- openpyxl\n", output("python3 -I " .. READ .. " " .. q(arg[1])))
  end
  os.exit(failures == 0 and skipped == 0 and 0 or 1)
end

-- The tools themselves: they take a valid workbook, the validator refuses one that is not.
if has.openpyxl then
  local good, bad = WORK .. "/good.xlsx", WORK .. "/bad.xlsx"
  local made = output(("python3 -I %s --sample %s %s"):format(READ, q(good), q(bad)))
  report(made == "", "openpyxl writes the samples", made)
  local seen = output("python3 -I " .. READ .. " " .. q(good))
  report(
    seen:find("A1 s 'amount' [General] note 'decimal(8,2)'", 1, true) ~= nil,
    "openpyxl reads values and notes",
    seen
  )
  if has.sdk then
    local _, n, out = errors_of(good)
    report(n == 0, "the validator takes a valid workbook", out)
    _, n, out = errors_of(bad)
    report(n > 0, "the validator refuses one that is not", out)
  end
  if has.office then
    local sheets, out = computed(good)
    report(sheets.Sheet == "amount\n12.5\n8\n20.5\n", "LibreOffice computes formulas", out)
  end
end

-- What flatql writes: a workbook made by LibreOffice (example/excel/), changed by statements.
-- expect[sheet] is the sheet as LibreOffice computes it afterwards; seen: what openpyxl must read.
package.path = "lua/?.lua;lua/?/init.lua;" .. package.path
local flatql = require("flatql")

local function scenario(name, source, statements, expect, seen)
  local dir = WORK .. "/" .. name
  local path = dir .. "/book.xlsx"
  tools.run("rm -rf " .. q(dir) .. " && mkdir -p " .. q(dir))
  tools.run("cp " .. q(source) .. " " .. q(path))
  local known = has.sdk and errors_of(path) or {}
  local db = assert(flatql.open(path))
  for _, sql in ipairs(statements) do
    local ok, err = db:exec(sql)
    report(ok, name .. ": " .. sql:sub(1, 60), err and err.message)
  end
  db:close()
  local unzip = output("unzip -tqq " .. q(path))
  report(unzip == "", name .. ": unzip -t", unzip)
  if has.sdk then
    local errors, new = errors_of(path), {}
    for e in pairs(errors) do
      new[#new + 1] = not known[e] and e or nil
    end
    report(#new == 0, name .. ": valid, as it was", table.concat(new, "\n"))
  end
  if has.office then
    local sheets, out = computed(path)
    for sheet, text in pairs(expect) do
      report(
        sheets[sheet] == text,
        name .. ": LibreOffice computes " .. sheet,
        sheets[sheet] or out
      )
    end
  end
  if has.openpyxl then
    local text = output("python3 -I " .. READ .. " " .. q(path))
    for _, line in ipairs(seen) do
      report(text:find(line, 1, true) ~= nil, name .. ": openpyxl reads " .. line, text)
    end
  end
end

-- What real Excel saved, changed: valid as it was.
for _, c in ipairs({
  { "StructuredReferences", "Table", "Number", "7", "Name = 'two'" },
  { "ExcelTables", "ExcelTable", "Age", "30", nil },
  { "TablesWithDifferentHeaders", "NoExplicitHeaders", "Column1", "9", nil },
  { "SimpleWithComments", "Sheet1", "one", "'x'", "[1] = 2" },
  { "WithChart", "Sheet1", "10", "5", "[1] = 2" },
  { "WithVariousData", "Sheet1", "B1", "'x'", nil },
  { "tableStyle", "Sheet1", "value", "5", "value > 1" },
  { "DataValidationEvaluations", "Sheet1", "List Values", "'x'", nil },
}) do
  local list = { ("UPDATE [%s] SET [%s] = %s"):format(c[2], c[3], c[4]) }
  list[2] = c[5] and ("DELETE FROM [%s] WHERE %s"):format(c[2], c[5]) or nil
  list[#list + 1] = ("INSERT INTO [%s] ([%s]) VALUES (%s)"):format(c[2], c[3], c[4])
  list[#list + 1] = "VACUUM"
  list[#list + 1] = "CREATE TABLE added (a INTEGER PRIMARY KEY, b DATE)"
  scenario("excel-" .. c[1], "deps/test/xlsx/" .. c[1] .. ".xlsx", list, {}, {})
end

-- Formulas that name an Excel table's columns, computed after a column got another name and rows
-- went and came. Excel's own workbook calls its table \_Prime.1, which LibreOffice cannot read (all
-- its formulas are errors there, before any change): the table has a plain name here.
do
  local zip = require("flatql.codec.zip")
  local f = assert(io.open("deps/test/xlsx/StructuredReferences.xlsx", "rb"))
  local archive = assert(zip.read(f:read("*a")))
  f:close()
  local changes = {}
  for _, e in ipairs(archive.entries) do
    local text, n = assert(zip.data(archive, e.name)):gsub("\\_Prime%.1", "Primes")
    changes[e.name] = n > 0 and text or nil
  end
  local path = WORK .. "/primes.xlsx"
  f = assert(io.open(path, "wb"))
  f:write(zip.write(archive, changes))
  f:close()
  scenario("table-names", path, {
    "CREATE TABLE [Table] ([calc=#*#] INTEGER, Name TEXT, Number INTEGER)",
    "ALTER TABLE [Table] RENAME COLUMN Number TO [New number]",
    "DELETE FROM [Table] WHERE Name = 'three'",
    "INSERT INTO [Table] (Name, [New number]) VALUES ('twenty', 20)",
    "VACUUM",
  }, {
    Formulas = "200\none\ntwo\n",
    Table = "calc=#*#,Name,New number\n1,one,1\n4,two,2\n25,five,5\n49,seven,7\n121,eleven,11\n"
      .. ",twenty,20\n",
  }, { "A2 f '=Primes[[#This Row],[New number]]*Primes[[#This Row],[New number]]'" })
end

scenario("write", "example/excel/db/shop.xlsx", {
  "INSERT INTO orders (id, product, day, quantity, paid) VALUES (5, 3, '2026-03-12', 1, false)",
  "UPDATE products SET price = 45, name = 'kettle <2 l> & lid' WHERE id = 3",
  "UPDATE orders SET quantity = 10, paid = false WHERE id = 2",
}, {
  products = "id,name,price\n1,tea,3.5\n2,cup,8\n3,kettle <2 l> & lid,45\n",
  orders = "id,product,day,quantity,paid,total\n1,1,2026-03-02,4,TRUE,14\n"
    .. "2,3,2026-03-02,10,FALSE,450\n3,2,2026-03-05,6,FALSE,48\n4,1,2026-03-09,2,FALSE,7\n"
    .. "5,3,2026-03-12,1,FALSE,\n",
}, {
  "C6 d datetime.datetime(2026, 3, 12, 0, 0) [yyyy\\-mm\\-dd]",
  "B4 s 'kettle <2 l> & lid' [General]",
  "F3 f '=D3*VLOOKUP(B3,products!A$2:C$4,3)'",
})

-- Notes: put on a sheet that has none, changed, one taken away.
scenario("notes", "example/excel/db/shop.xlsx", {
  "CREATE TABLE products (id INTEGER PRIMARY KEY, name TEXT NOT NULL, price DECIMAL(8,2) "
    .. "CHECK (price > 0)) WITH (schema = 'self')",
  "COMMENT ON COLUMN products.price IS 'in EUR & <without> tax'",
  "COMMENT ON TABLE products IS 'what we sell'",
  "COMMENT ON TABLE products IS NULL",
}, { products = "id,name,price\n1,tea,3.5\n2,cup,8\n3,kettle,42.9\n" }, {
  "A1 s 'id' [General] note 'INTEGER PRIMARY KEY'",
  "B1 s 'name' [General] note 'TEXT NOT NULL'",
  "C1 s 'price' [General] note 'DECIMAL(8,2) CHECK (price > 0)\\n-- in EUR & <without> tax'",
})

-- Rows deleted, a column or a sheet dropped, a sheet renamed: LibreOffice does the same to the same
-- workbook, and has everything where flatql has it (scripts/xlsxcheck/oracle.py; what the workbook
-- has: references.py).
if has.office and has.openpyxl then
  local uno = tools.run("python3 -c 'import uno' >/dev/null 2>&1")
  if uno then
    local made = output("python3 -I scripts/xlsxcheck/references.py " .. q(WORK .. "/refs.xlsx"))
    report(made == "", "openpyxl writes a workbook with references", made)
    saved(WORK .. "/refs.xlsx", WORK .. "/refs")
    for _, c in ipairs({
      { "delete", "It's data", "DELETE FROM $ WHERE n IN (40, 50, 90)", "4 5 9" },
      { "delete-table", "tab", "DELETE FROM $ WHERE q IN (2, 3)", "3 4" },
      { "delete-last", "tab", "DELETE FROM $ WHERE q = 5", "6" },
      { "delete-first", "It's data", "DELETE FROM $ WHERE id = 1", "2" },
      { "drop-column", "It's data", "ALTER TABLE $ DROP COLUMN twice", "column:C" },
      { "drop-last", "It's data", "ALTER TABLE $ DROP COLUMN note", "column:E" },
      { "rename-sheet", "It's data", "ALTER TABLE $ RENAME TO [new & old]", "'rename:new & old'" },
      { "drop-sheet", "It's data", "DROP TABLE $", "remove" },
    }) do
      local before = WORK .. "/refs/refs.xlsx"
      local sql = { (c[3]:gsub("%$", '"' .. c[2] .. '"')) }
      if not sql[1]:find("^DELETE") then -- (an inferred table is not altered: declared first)
        table.insert(sql, 1, ('CREATE TABLE "%s" (id, n, twice, "sum above", note)'):format(c[2]))
      end
      scenario(c[1], before, sql, {}, {})
      local out = output(
        ("timeout 60 python3 scripts/xlsxcheck/oracle.py %s %s %s %s %s"):format(
          q(WORK .. "/office"),
          q(before),
          q(WORK .. "/" .. c[1] .. "/book.xlsx"),
          q(c[2]),
          c[4]
        )
      )
      report(out:find(", 0 differ\n", 1, true) ~= nil, c[1] .. ": as LibreOffice does it", out)
    end
    scenario("insert-table", WORK .. "/refs/refs.xlsx", {
      "INSERT INTO tab VALUES (6, 36), (7, 49)",
    }, { tab = "q,w\n1,1\n2,4\n3,9\n4,16\n5,25\n6,36\n7,49\nTotal,140\n,\nunder,140\n" }, {
      "B9 f '=SUM(B2:B8)'",
    })
  else
    skip("LibreOffice's python bridge (python3-uno)")
  end
end

io.stdout:write(("test-xlsx: %d failed, %d tool(s) skipped\n"):format(failures, skipped))
os.exit(failures == 0 and skipped == 0 and 0 or 1)
