-- Array columns in files (doc/sql.md#arrays): a JSON array of what a column of the elements' type
-- has, in every format; what a hand edited file may hold.
local flatql = require("flatql")
local helpers = require("spec.helpers")

local TYPES = "id integer PRIMARY KEY, i integer ARRAY[3], s varchar(5) ARRAY, d decimal(5, 2) ARRAY,"
  .. " f decfloat ARRAY, r real ARRAY, b blob ARRAY, o boolean ARRAY, t date ARRAY,"
  .. " z timestamp with time zone ARRAY, j json ARRAY, n integer ARRAY ARRAY"
local ROW = "INSERT INTO t VALUES (1, ARRAY[1, NULL, -3], ARRAY['a', 'b \"c', ''], ARRAY[1.5, 2],"
  .. " ARRAY['1.50', '1E+30'], ARRAY[1, 2.5e0], ARRAY[x'00ff', x''], ARRAY[TRUE, FALSE, NULL],"
  .. " ARRAY['2024-01-31'], ARRAY['2024-01-31 08:00:00+00'], ARRAY['{\"a\": [1]}', '\"x\"'],"
  .. " ARRAY[ARRAY[1], ARRAY[2, 3]])"

local function texts(db, sql)
  local out = {}
  for row in db:rows(sql) do
    local r = {}
    for i = 1, #row do
      r[i] = flatql.typeof(row, i) == "null" and "NULL" or tostring(row[i])
    end
    out[#out + 1] = table.concat(r, " ")
  end
  return out
end

local COLS = { "i", "s", "d", "f", "r", "b", "o", "t", "z", "j", "n" }
local function all(db)
  local list = {}
  for i, c in ipairs(COLS) do
    list[i] = "CAST(" .. c .. " AS text)"
  end
  return texts(db, "SELECT id, " .. table.concat(list, ", ") .. " FROM t ORDER BY id")
end

describe("array columns in files", function()
  for _, format in ipairs({ "json", "jsonc", "yaml", "csv" }) do
    it("are the same when read again: " .. format, function()
      local dir = helpers.tmpdir()
      local db = assert(flatql.open(dir))
      assert(db:exec(("CREATE TABLE t (%s) USING %s"):format(TYPES, format)))
      assert(db:exec(ROW))
      assert(db:exec("INSERT INTO t (id, i) VALUES (2, ARRAY[]), (3, NULL)"))
      local before = all(db)
      db:close()
      db = assert(flatql.open(dir))
      assert.same(before, all(db))
      assert.same({ "1 -3" }, texts(db, "SELECT i[1], i[3] FROM t WHERE id = 1"))
      assert(db:exec("UPDATE t SET i[2] = 5, d = d || ARRAY[3] WHERE id = 1"))
      assert(db:exec("UPDATE t SET i[2] = 7 WHERE id = 2"))
      local after = all(db)
      assert.is_not.same(before, after)
      db:close()
      db = assert(flatql.open(dir))
      assert.same(after, all(db))
      db:close()
      helpers.rmdir(dir)
    end)
  end

  it("are JSON arrays there, in CSV their text", function()
    local want = {
      json = '[\n  {"id": 1, "d": [1.50, null], "b": ["AP8="], "t": ["2024-01-31"], "n": [[1], []]}\n]\n',
      yaml = '- id: 1\n  d:\n    - 1.50\n    - null\n  b:\n    - AP8=\n  t:\n    - "2024-01-31"\n'
        .. '  "n":\n    -\n      - 1\n    - []\n',
      csv = 'id,d,b,t,n\n1,"[1.50,null]","[""AP8=""]","[""2024-01-31""]","[[1],[]]"\n',
    }
    for format, text in pairs(want) do
      local dir = helpers.tmpdir()
      local db = assert(flatql.open(dir))
      assert(
        db:exec(
          "CREATE TABLE t (id integer, d decimal(5, 2) ARRAY, b blob ARRAY, t date ARRAY,"
            .. " n int ARRAY ARRAY) USING "
            .. format
            .. (format ~= "csv" and " WITH (schema = 'none')" or "")
        )
      )
      assert(
        db:exec(
          "INSERT INTO t VALUES (1, ARRAY[1.5, NULL], ARRAY[x'00ff'],"
            .. " ARRAY[DATE '2024-01-31'], '[[1],[]]')"
        )
      )
      db:close()
      local f = assert(io.open(dir .. "/t." .. format, "rb"))
      assert.equal(text, (f:read("*a"):gsub("\r", "")))
      f:close()
      helpers.rmdir(dir)
    end
  end)

  it("of a file written by hand must fit their type", function()
    local dir = helpers.tmpdir()
    local db = assert(flatql.open(dir))
    assert(db:exec("CREATE TABLE t (id integer, x integer ARRAY[2])"))
    assert(db:exec("INSERT INTO t VALUES (1, ARRAY[1, 2])"))
    db:close()
    local function put(value)
      local f = assert(io.open(dir .. "/t.json", "wb"))
      f:write('[\n  {"id": 1, "x": [1, 2]},\n  {"id": 2, "x": ' .. value .. "}\n]\n")
      f:close()
      local d = assert(flatql.open(dir))
      local ok, e = d:exec("SELECT * FROM t")
      local checked = ok and texts(d, "PRAGMA integrity_check")[1]
      d:close()
      return ok and checked or tostring(e):gsub("^.*/", "")
    end
    assert.equal("ok", put("[3, null]"))
    assert.equal(
      't.json:3:3: column x: JSON value [3, "a"] does not fit its type integer ARRAY[2] (CORRUPT)',
      put('[3, "a"]')
    )
    assert.equal(
      "t.json:3:3: column x: INTEGER value 3 does not fit its type integer ARRAY[2] (CORRUPT)",
      put("3")
    )
    assert.equal(
      "t.json:3:3: column x: TEXT value {1} does not fit its type integer ARRAY[2] (CORRUPT)",
      put('"{1}"')
    )
    -- read; a write of it would be refused
    assert.equal(
      "array data, right truncation: 3 elements for type integer[2] in t.x",
      put("[1, 2, 3]")
    )
    helpers.rmdir(dir)
  end)
end)
