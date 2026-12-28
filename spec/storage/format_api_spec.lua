-- The format interface (design 16.13, flatql_api 1) beyond the built-in cst formats: a
-- rewrite format (the whole file encoded at each commit) and a readonly one, found by
-- extension in the realm; and the table options a format declares (WITH (...)).
local flatql = require("flatql")
local realm = require("flatql.realm")
local helpers = require("spec.helpers")

local function write(path, text)
  local f = assert(io.open(path, "wb"))
  f:write(text)
  f:close()
end

local function read(path)
  local f = io.open(path, "rb")
  if not f then
    return nil
  end
  local s = f:read("*a")
  f:close()
  return s
end

local function fails(db, sql)
  local ok, err = db:exec(sql)
  assert(not ok, "no error: " .. sql)
  ---@cast err flatql.Error
  return err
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

-- One record per line: the column `line` (text), or with (sep = '='), `key` and `value`.
local LINES = {
  level = "rewrite",
  infer = "text",
  options = { sep = { type = "TEXT" }, upper = { type = "BOOLEAN", default = false } },
  decode = function(text, ctx)
    local sep = ctx.options.sep
    local rows = {}
    for line in text:gmatch("([^\n]*)\n") do
      if sep then
        local k, v = line:match("^(.-)" .. sep:gsub("%p", "%%%0") .. "(.*)$")
        rows[#rows + 1] = { key = k or line, value = v }
      else
        rows[#rows + 1] = { line = line }
      end
    end
    return { columns = sep and { "key", "value" } or { "line" }, rows = rows }
  end,
  encode = function(columns, rows, ctx)
    local out = {}
    for _, r in ipairs(rows) do
      local cells = {}
      for i = 1, #columns do
        cells[i] = r[i] == flatql.NULL and "" or tostring(r[i])
      end
      local line = table.concat(cells, ctx.options.sep or "")
      out[#out + 1] = (ctx.options.upper and line:upper() or line) .. "\n"
    end
    return table.concat(out)
  end,
}

local RO = {
  level = "readonly",
  infer = "typed",
  decode = function(text)
    local rows = {}
    for n in text:gmatch("%d+") do
      rows[#rows + 1] = { n = tonumber(n) }
    end
    return { columns = { "n" }, rows = rows }
  end,
}

describe("format interface", function()
  local dir
  local new = realm.new
  before_each(function()
    dir = helpers.tmpdir()
    rawset(realm, "new", function()
      local r = new()
      LINES.name, RO.name = "lines", "ro"
      r.formats.lines, r.formats.ro, r.formats.txt = LINES, RO, LINES
      return r
    end)
  end)
  after_each(function()
    rawset(realm, "new", new)
    helpers.rmdir(dir)
  end)

  it("reads and rewrites a table of a rewrite format", function()
    write(dir .. "/notes.lines", "first\nsecond\n")
    local db = assert(flatql.open(dir))
    assert.are.same({ "first", "second" }, all(db, "SELECT line FROM notes"))
    assert(db:exec("DELETE FROM notes WHERE line = 'first'; INSERT INTO notes VALUES ('third')"))
    assert.are.equal("second\nthird\n", read(dir .. "/notes.lines"))
    assert.are.same(
      { "notes|lines|rewrite|inferred" },
      all(
        db,
        "SELECT name, format, format_level, type_source FROM flatql.table_list WHERE schema = 'main'"
      )
    )
    -- A new table, with options; an alias extension is the same format.
    assert(db:exec("CREATE TABLE kv (key TEXT, value TEXT) USING lines WITH (sep = '=')"))
    assert(db:exec("INSERT INTO kv VALUES ('a', '1'), ('b', '2')"))
    assert.are.equal("a=1\nb=2\n", read(dir .. "/kv.lines"))
    local again = assert(flatql.open(dir))
    assert.are.same({ "a|1", "b|2" }, all(again, "SELECT * FROM kv"))
    assert(again:exec("CREATE TABLE loud (line TEXT) USING txt WITH (upper = 'true')"))
    assert(again:exec("INSERT INTO loud VALUES ('hi')"))
    assert.are.equal("HI\n", read(dir .. "/loud.txt"))
  end)

  it("refuses to write a table of a readonly format, and reads it", function()
    write(dir .. "/nums.ro", "1 2 3")
    local db = assert(flatql.open(dir))
    assert.are.same({ "6" }, all(db, "SELECT sum(n) FROM nums"))
    local err = fails(db, "INSERT INTO nums VALUES (4)")
    assert.are.equal("READONLY", err.code)
    assert.are.equal("table nums is in the ro format, which flatql only reads", err.message)
    assert.are.equal("1 2 3", read(dir .. "/nums.ro"))
  end)

  it("checks a format's options at CREATE TABLE, and ignores unknown ones it reads", function()
    local db = assert(flatql.open(dir))
    local err = fails(db, "CREATE TABLE t (a) USING csv WITH (quote = '\"')")
    assert.are.equal("the csv format has no option quote (delimiter)", err.message)
    err = fails(db, "CREATE TABLE t (a) USING json WITH (x = 1)")
    assert.are.equal("the json format has no option x (schema)", err.message)
    for _, no in ipairs({ "false", "'false'", "0" }) do
      assert(db:exec("CREATE TABLE quiet (line TEXT) USING lines WITH (upper = " .. no .. ")"))
      assert(db:exec("INSERT INTO quiet VALUES ('a')"))
      assert(db:exec("DROP TABLE quiet"))
    end
    err = fails(db, "CREATE TABLE t (line) USING lines WITH (upper = 'maybe')")
    assert.are.equal("the lines format's option upper takes BOOLEAN, not maybe", err.message)
    err = fails(db, "CREATE TABLE t (a) USING nope")
    assert.are.equal(
      "unknown format nope (csv, json, jsonc, lines, ro, txt, yaml, yml)",
      err.message
    )
    -- flatql 0.1 recorded any option: a table with one still reads.
    assert(db:exec("CREATE TABLE p (a INTEGER) USING csv WITH (delimiter = ';')"))
    assert(db:exec("INSERT INTO p VALUES (1)"))
    local tables = assert(read(dir .. "/.flatql/tables.json"))
    write(
      dir .. "/.flatql/tables.json",
      (tables:gsub('{\\"delimiter\\": \\";\\"}', '{\\"delimiter\\": \\";\\", \\"old\\": \\"x\\"}'))
    )
    assert.are_not.equal(tables, read(dir .. "/.flatql/tables.json"))
    local again = assert(flatql.open(dir))
    assert.are.same({ "1" }, all(again, "SELECT * FROM p"))
  end)
end)
