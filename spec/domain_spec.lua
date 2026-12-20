-- Domains on disk (domain.lua): their rows in .flatql/, read again by another handle; a
-- copy by VACUUM INTO; a record without a column's key and ALTER DOMAIN ... SET DEFAULT;
-- the rows checked when the database is opened.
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

local function all(db, sql)
  local out = {}
  for row in db:rows(sql) do
    local parts = {}
    for i = 1, #row do
      parts[i] = tostring(row[i])
    end
    out[#out + 1] = table.concat(parts, "|")
  end
  return out
end

local function fails(db, sql)
  local ok, err = db:exec(sql)
  assert(not ok, "expected an error: " .. sql)
  return err
end

describe("domains on disk", function()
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

  it("are a database's: another handle reads them, a copy takes them", function()
    local db = assert(flatql.open(dir))
    assert(db:exec([[
      CREATE DOMAIN posint AS integer CONSTRAINT positive CHECK (VALUE > 0);
      CREATE DOMAIN tag text COLLATE nocase DEFAULT 'none' NOT NULL;
      CREATE TABLE t (id posint, g tag);
      INSERT INTO t (id) VALUES (1);
      COMMENT ON DOMAIN tag IS 'a label';
    ]]))
    db:close()
    db = assert(flatql.open(dir))
    assert.are.same({ "1|none" }, all(db, "SELECT id, g FROM t WHERE g = 'NONE'"))
    assert.are.equal(
      'value for domain posint violates check constraint "positive"',
      fails(db, "INSERT INTO t VALUES (0, 'x')").message
    )
    assert(db:exec("VACUUM INTO '" .. p("copy") .. "'"))
    db:close()
    local copy = assert(flatql.open(p("copy")))
    assert.are.equal(
      "domain tag does not allow null values",
      fails(copy, "INSERT INTO t VALUES (2, NULL)").message
    )
    assert.are.same({ "a label" }, all(copy, "SELECT obj_description('tag', 'pg_type')"))
    copy:close()
  end)

  it("keeps a record's value when its domain's DEFAULT changes", function()
    local db = assert(flatql.open(dir))
    assert(db:exec("CREATE DOMAIN code text DEFAULT 'a'; CREATE TABLE t (id int, c code)"))
    db:close()
    write(p("t.json"), '[{"id": 1}]\n') -- written by hand: no key, so its DEFAULT
    db = assert(flatql.open(dir))
    assert.are.same({ "1|a" }, all(db, "SELECT id, c FROM t"))
    assert(db:exec("ALTER DOMAIN code SET DEFAULT 'b'; INSERT INTO t (id) VALUES (2)"))
    assert.are.same({ "1|a", "2|b" }, all(db, "SELECT id, c FROM t ORDER BY id"))
    assert.truthy(read(p("t.json")):find('"id": ?1, ?"c": ?"a"'))
    db:close()
  end)

  it("checks the rows of .flatql/ when the database is opened", function()
    local db = assert(flatql.open(dir))
    assert(db:exec("CREATE DOMAIN d int NOT NULL"))
    db:close()
    local path = p(".flatql/domain_constraints.json")
    local text = read(path)
    write(
      path,
      (
        text:gsub(
          "}%s*%]%s*$",
          '},\n  {"schema": "main", "domain": "d", "name": "x", '
            .. '"type": "n", "validated": true}\n]\n'
        )
      )
    )
    local ok, e = flatql.open(dir)
    assert.is_nil(ok)
    local err = assert(e)
    assert.are.equal("CORRUPT", err.code)
    assert.truthy(err.message:find("domain d has two NOT NULL constraints", 1, true))
  end)

  it("checks an adopted file's rows with CREATE TABLE", function()
    local db = assert(flatql.open(dir))
    assert(db:exec("CREATE DOMAIN posint int CHECK (VALUE > 0)"))
    write(p("u.json"), '[{"a": -1}]\n')
    assert.are.equal(
      'value for domain posint violates check constraint "posint_check"',
      fails(db, "CREATE TABLE u (a posint)").message
    )
    db:close()
  end)
end)
