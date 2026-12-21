-- Dates and times in the files (datetime.lua): a column of a date/time type reads the
-- forms PostgreSQL's input takes, writes PostgreSQL's JSON text of a value (2024-01-31T08:00:00,
-- an offset +00:00), and refuses text that is none with the file and line; the Lua API
-- gives a value's text and binds text through the column.
local flatql = require("flatql")
local helpers = require("spec.helpers")

local function read(path)
  local f = assert(io.open(path, "rb"))
  local s = f:read("*a")
  f:close()
  return s
end

local function write(path, text)
  local f = assert(io.open(path, "wb"))
  f:write(text)
  f:close()
end

local function all(db, sql, params)
  local out = {}
  for row in db:rows(sql, params) do
    local parts = {}
    for i = 1, #row do
      parts[i] = tostring(row[i])
    end
    out[#out + 1] = table.concat(parts, "|")
  end
  return out
end

describe("dates and times in the files", function()
  local dir
  before_each(function()
    dir = helpers.tmpdir()
  end)
  after_each(function()
    helpers.rmdir(dir)
  end)
  local function p(name)
    return dir .. "/" .. name
  end

  it("read PostgreSQL's input forms and write its JSON text", function()
    local db = assert(flatql.open(dir))
    assert(db:exec("CREATE TABLE e (d date, t timestamp, z timestamptz, h time, i interval)"))
    db:close()
    write(
      p("e.json"),
      '[{"d": "20240131", "t": "2024-01-31 08:00", "z": "2024-01-31T08:00:00+08:00",'
        .. ' "h": "8:05", "i": "P1DT2H"}]\n'
    )
    db = assert(flatql.open(dir))
    assert.are.same(
      { "2024-01-31|2024-01-31 08:00:00|2024-01-31 00:00:00+00|08:05:00|1 day 02:00:00" },
      all(db, "SELECT * FROM e")
    )
    -- the row as written stays; a row written by flatql has PostgreSQL's JSON text
    assert(db:exec([[INSERT INTO e VALUES ('2024-02-29', '2024-02-29 23:59:59.5',
      '2024-02-29 23:00-02', '24:00', '-1 days +03:00')]]))
    db:close()
    local text = read(p("e.json"))
    assert.truthy(text:find('"d": "20240131"', 1, true))
    assert.truthy(text:find('"t": "2024-02-29T23:59:59.5"', 1, true))
    assert.truthy(text:find('"z": "2024-03-01T01:00:00+00:00"', 1, true))
    assert.truthy(text:find('"h": "24:00:00"', 1, true))
    assert.truthy(text:find('"i": "-1 days +03:00:00"', 1, true))
  end)

  it("refuse text that is no value of the type, with its file and line", function()
    local db = assert(flatql.open(dir))
    assert(db:exec("CREATE TABLE e (d date)"))
    db:close()
    write(p("e.json"), '[\n  {"d": "2024-01-31"},\n  {"d": "2024-13-01"}\n]\n')
    db = assert(flatql.open(dir))
    local ok, err = db:exec("SELECT * FROM e")
    assert.is_nil(ok)
    err = assert(err)
    assert.are.equal("CORRUPT", err.code) -- as any value that does not fit its column
    assert.truthy(tostring(err):find("e.json:3", 1, true))
    assert.truthy(err.message:find("does not fit its type date", 1, true))
    db:close()
  end)

  it("keep their text in CSV and YAML", function()
    local db = assert(flatql.open(dir))
    assert(db:exec([[
      CREATE TABLE c (d date, z timestamptz) USING csv;
      CREATE TABLE y (h time, i interval) USING yaml;
      INSERT INTO c VALUES ('0044-03-15 BC', 'infinity');
      INSERT INTO y VALUES ('08:00', '1 year 2 mons');
    ]]))
    db:close()
    assert.are.equal("d,z\n0044-03-15 BC,infinity\n", (read(p("c.csv")):gsub("\r", "")))
    assert.truthy(read(p("y.yaml")):find('i: "1 year 2 mons"', 1, true))
    db = assert(flatql.open(dir))
    assert.are.same({ "0044-03-15 BC|infinity" }, all(db, "SELECT * FROM c"))
    assert.are.same({ "time|interval" }, all(db, "SELECT typeof(h), typeof(i) FROM y"))
    db:close()
  end)

  it("come out of the API as their text, and go in as text", function()
    local db = assert(flatql.open(":memory:"))
    assert(db:exec("CREATE TABLE t (z timestamptz)"))
    assert(db:exec("INSERT INTO t VALUES (?)", { "2024-01-31 08:00+01" }))
    local got
    for row in db:rows("SELECT z FROM t WHERE z = ?", { "2024-01-31 07:00Z" }) do
      got = row[1]
    end
    assert.are.equal("string", type(got))
    assert.are.equal("2024-01-31 07:00:00+00", got)
    db:close()
  end)
end)
