-- Tables' periods in the files: flatql.periods written, read again and checked, the CREATE TABLE
-- text, VACUUM INTO (spec/sql/periods.test has the statements).
local flatql = require("flatql")
local catalog = require("flatql.catalog")
local helpers = require("spec.helpers")

local function read(path)
  local f = assert(io.open(path, "rb"))
  local text = f:read("*a")
  f:close()
  return text
end

local function write(path, text)
  local f = assert(io.open(path, "wb"))
  f:write(text)
  f:close()
end

local PRICE = 'CREATE TABLE price (id integer, "S" date NOT NULL, e date NOT NULL, '
  .. 'PERIOD FOR "my p" ("S", e), PRIMARY KEY (id, "my p" WITHOUT OVERLAPS))'
local SALE = "CREATE TABLE sale (id integer, s date NOT NULL, e date NOT NULL, "
  .. "PERIOD FOR v (s, e), "
  .. 'FOREIGN KEY (id, PERIOD v) REFERENCES price (id, PERIOD "my p") ON DELETE RESTRICT)'

describe("a table's period", function()
  local dir, db
  before_each(function()
    dir = helpers.tmpdir()
    db = assert(flatql.open(dir))
    assert(db:exec(PRICE))
    assert(db:exec(SALE))
    assert(db:exec("INSERT INTO price VALUES (1, '2024-01-01', '2024-02-01')"))
  end)
  after_each(function()
    db:close()
    helpers.rmdir(dir)
  end)

  local function text(d, name)
    return (catalog.create_sql(d.dbs.catalog:def("main", name)):gsub(" USING json", ""))
  end

  it("is in the CREATE TABLE text, which makes the same table", function()
    local price = (PRICE:gsub('"S"', "S"))
    assert.equal(price, text(db, "price"))
    assert.equal(SALE, text(db, "sale"))
  end)

  it("holds after the files are read again, and in a copy", function()
    assert(db:exec("VACUUM INTO '" .. dir .. "/copy'"))
    db:close()
    for _, path in ipairs({ dir, dir .. "/copy" }) do
      db = assert(flatql.open(path))
      local ok, err = db:exec("INSERT INTO price VALUES (1, '2024-01-31', '2024-02-02')")
      assert.is_nil(ok)
      assert.equal("UNIQUE constraint failed: price.id, price.my p", assert(err).message)
      ok, err = db:exec("INSERT INTO sale VALUES (1, '2024-01-31', '2024-02-02')")
      assert.is_nil(ok)
      assert.equal("FOREIGN KEY constraint failed", assert(err).message)
      if path == dir then
        db:close()
      end
    end
  end)

  it("is checked when its file was changed by hand", function()
    db:close()
    local path = dir .. "/.flatql/periods.json"
    local was = read(path)
    write(path, (was:gsub('"end_column": "e"', '"end_column": "x"', 1)))
    local ok, err = flatql.open(dir)
    assert.is_nil(ok)
    assert.truthy(assert(err).message:find("period my p has no column x of its table", 1, true))
    write(path, (was:gsub('"my p"', '"other"')))
    ok, err = flatql.open(dir)
    assert.is_nil(ok)
    assert.truthy(assert(err).message:find("table price has no period my p", 1, true))
    write(path, was)
    db = assert(flatql.open(dir))
  end)

  it("finds rows a hand put into the file", function()
    db:close()
    local path = dir .. "/price.json"
    local was = read(path)
    local more = ',{"id": 1, "S": "2024-01-05", "e": "2024-01-06"}\n  ]\n}'
    write(path, (was:gsub("%]%s*}%s*$", more)))
    db = assert(flatql.open(dir))
    local ok, err = db:exec("SELECT * FROM price")
    assert.is_nil(ok)
    local want = "UNIQUE constraint failed: price.id, price.my p"
    assert.truthy(assert(err).message:find(want, 1, true))
  end)
end)
