-- Large files read as a stream (storage/stream.lua, design 14.7): the same rows, types and errors
-- as from the table loaded whole, what is kept meanwhile, and the file changed while it is read.
local flatql = require("flatql")
local helpers = require("spec.helpers")
local stream = require("flatql.storage.stream")

local base = require("flatql.fs").open({})
local caps = base.capabilities()

local function write(path, text)
  local f = assert(io.open(path, "wb"))
  f:write(text)
  f:close()
end

-- A query's rows as one text, or its error's code and message.
local function ask(db, sql)
  local out = {}
  local ok, err = pcall(function()
    for row in db:rows(sql) do
      local vals = {}
      for i, v in ipairs(getmetatable(row).values) do
        vals[i] = type(v) == "number" and ("%.15g"):format(v) or tostring(v)
      end
      out[#out + 1] = table.concat(vals, "|")
    end
  end)
  if not ok then
    return type(err) == "table" and err.code .. ": " .. err.message or tostring(err)
  end
  return table.concat(out, " ")
end

local function streams(db)
  local n = 0
  for _, st in pairs(db.dbs.stores) do
    n = n + (st.stream and 1 or 0)
  end
  return n
end

-- A table's texts in each format: id 1..n, v a text of some bytes, w NULL now and then.
local function texts(n)
  local csv, json, yaml = { "id,v,w" }, {}, {}
  for i = 1, n do
    local v = ("v%d \195\169\228\184\173 %s"):format(i, ("x"):rep(i % 7))
    local w = i % 5 ~= 0 and i * 1.5
    csv[#csv + 1] = ("%d,%s,%s"):format(i, v, w or "")
    json[i] = ('{"id": %d, "v": "%s", "w": %s}'):format(i, v, w or "null")
    yaml[i] = ("- id: %d\n  v: %s\n  w: %s"):format(i, v, w or "null")
  end
  return {
    csv = table.concat(csv, "\n") .. "\n",
    json = "[\n  " .. table.concat(json, ",\n  ") .. "\n]\n",
    yaml = table.concat(yaml, "\n") .. "\n",
  }
end

local QUERIES = {
  "SELECT count(*), sum(id), min(w), max(v) FROM t",
  "SELECT * FROM t WHERE id % 40 = 0",
  "SELECT typeof(id), typeof(v), typeof(w), count(*) FROM t GROUP BY 1, 2, 3 ORDER BY 1, 2, 3",
  "SELECT id FROM t WHERE w IS NULL ORDER BY v DESC LIMIT 3",
  "SELECT DISTINCT id % 3 FROM t ORDER BY 1",
  "SELECT a.id, b.v FROM t a JOIN t b ON b.id = a.id + 1 WHERE a.id > 95 ORDER BY 1",
  "SELECT count(*) FROM t a LEFT JOIN t b ON b.w = a.w",
  "SELECT a.id FROM t a FULL JOIN t b ON b.id = a.id + 98 ORDER BY 1 LIMIT 4",
  "SELECT id, sum(id) OVER (ORDER BY id) FROM t LIMIT 3",
  "SELECT id % 2, id % 3, count(*) FROM t GROUP BY ROLLUP (1, 2) ORDER BY 1, 2",
  "SELECT count(*) FROM t a WHERE EXISTS (SELECT 1 FROM t b WHERE b.id = a.id * 2)",
}

if not (caps.stat and base.open) or base.windows then
  describe("a large file", function()
    it("is loaded whole where files have no stat, or on Windows", function()
      local dir = helpers.tmpdir()
      write(dir .. "/t.csv", texts(3).csv)
      local db = assert(flatql.open(dir, { stream_size = 1 }))
      assert.are.equal("3", ask(db, "SELECT count(*) FROM t"))
      assert.are.equal(0, streams(db))
      db:close()
      helpers.rmdir(dir)
    end)
  end)
  return
end

describe("a large file read as a stream", function()
  local dir
  local block = stream.BLOCK

  before_each(function()
    dir = helpers.tmpdir()
  end)
  after_each(function()
    stream.BLOCK = block
    helpers.rmdir(dir)
  end)

  -- The same table twice: streamed, and loaded whole.
  local function both(name, text, queries, streamed)
    write(dir .. "/" .. name, text)
    for _, q in ipairs(queries) do
      local a = assert(flatql.open(dir, { stream_size = 1 }))
      local b = assert(flatql.open(dir, { stream_size = 0 }))
      assert.are.equal(ask(b, q), ask(a, q), q)
      assert.are.equal(0, streams(b))
      if streamed ~= nil then
        assert.are.equal(streamed, streams(a) == 1, name .. ": " .. q)
      end
      a:close()
      b:close()
    end
  end

  it("gives the same rows, wherever its blocks end", function()
    for format, text in pairs(texts(100)) do
      for _, size in ipairs({ 1, 2, 7, 64, 1000, 100000 }) do
        stream.BLOCK = size
        both("t." .. format, text, { QUERIES[1], QUERIES[2] }, true)
      end
      stream.BLOCK = 300
      both("t." .. format, text, QUERIES)
      os.remove(dir .. "/t." .. format)
    end
  end)

  it("reads CRLF, no line break at the end, a BOM, comments and an object's rows", function()
    stream.BLOCK = 100
    local t = texts(50)
    local q = { QUERIES[1] }
    for format, text in pairs(t) do
      both("t." .. format, (text:gsub("\n", "\r\n")), q, true)
      both("t." .. format, (text:gsub("\n$", "")), q, true)
      both("t." .. format, "\239\187\191" .. text, q)
      os.remove(dir .. "/t." .. format)
    end
    both("t.yaml", "# rows\n---\n" .. t.yaml:gsub("\n%- id: 9\n", "\n# nine\n- id: 9\n"), q, true)
    os.remove(dir .. "/t.yaml")
    local schema = '{"$schema": "https://json-schema.org/draft/2020-12/schema", "type": "array", '
      .. '"items": {"type": "object", "properties": {"id": {"type": "integer"}, '
      .. '"v": {"type": "string"}, "w": {"type": "number"}}}}'
    write(dir .. "/s.schema.json", schema)
    local head = '{\n  "$schema": "s.schema.json",\n  "rows": '
    both("t.json", head .. t.json:gsub("\n$", "") .. "\n}\n", q, true)
    -- Members after the rows: loaded whole.
    both("t.json", head .. t.json:gsub("\n$", "") .. ',\n  "title": "x"\n}\n', q, false)
    os.remove(dir .. "/t.json")
    -- Records on one line: they are not told apart.
    both("t.json", (t.json:gsub("%s*\n%s*", " ")), q, false)
    os.remove(dir .. "/t.json")
    -- A comma in a comment ends no record.
    local jsonc = t.json:gsub('("id": 9,[^\n]*}),\n', "%1 // },\n")
    assert.are_not.equal(t.json, jsonc)
    both("t.jsonc", t.json:gsub("},\n", "}, // },\n"), q)
    both("t.jsonc", jsonc, q, false)
  end)

  it("is not misled by what looks like a record inside one", function()
    stream.BLOCK = 20
    local q = { "SELECT * FROM t", "SELECT count(*) FROM t" }
    local csv = { "id,v" }
    for i = 1, 30 do
      csv[#csv + 1] = i .. ',"a\n' .. i .. ',""b\n"'
    end
    both("t.csv", table.concat(csv, "\n") .. "\n", q, true)
    os.remove(dir .. "/t.csv")
    local json, yaml = {}, {}
    for i = 1, 30 do
      json[i] = ('  {"id": %d, "v": [\n    {"a": 1},\n  {"b": "},"},\n  {"c": 2}\n  ]}'):format(i)
      yaml[i] = ("- id: %d\n  v: |\n    - id: 7\n    - x\n  w:\n    - 1\n    - 2"):format(i)
    end
    both("t.json", "[\n" .. table.concat(json, ",\n") .. "\n]\n", q)
    os.remove(dir .. "/t.json")
    both("t.yaml", table.concat(yaml, "\n") .. "\n", q, true)
  end)

  it("fails as the table loaded whole does", function()
    stream.BLOCK = 100
    for format, text in pairs(texts(60)) do
      local close = format == "json" and "\n]\n" or ""
      local open = text:sub(1, #text - #close)
      local more = {
        csv = { "61,only two\n", '61,"open,2\n', '61,"a"b,1\n' },
        json = { ',\n  {"id": }', ',\n  {"id": 1 "v": 2}', ',\n  {"id": 99999999999999999999}' },
        yaml = { "- id: [1\n", "id: 61\n", "- id: 99999999999999999999\n" },
      }
      for _, tail in ipairs(more[format]) do
        both(
          "t." .. format,
          open .. tail .. close,
          { QUERIES[1], "SELECT id FROM t LIMIT 1" },
          false
        )
      end
      os.remove(dir .. "/t." .. format)
    end
  end)

  it("checks a declared table's values and keys the first time", function()
    stream.BLOCK = 50
    for _, format in ipairs({ "csv", "json", "yaml" }) do
      local db = assert(flatql.open(dir, { stream_size = 1, format = format }))
      local t = "k" .. format
      assert(
        db:exec(
          (
            "CREATE TABLE %s (id INTEGER PRIMARY KEY, a TEXT, b INTEGER DEFAULT 7,"
            .. " UNIQUE (a, b))"
          ):format(t)
        )
      )
      for i = 1, 40 do
        assert(db:exec(("INSERT INTO %s VALUES (%d, 'n%d', %d)"):format(t, i, i % 20, i)))
      end
      db:close()
      local path = ("%s/%s.%s"):format(dir, t, format)
      local text = assert(base.read(path))
      local function result(size)
        local h = assert(flatql.open(dir, { stream_size = size }))
        local out = ask(h, "SELECT count(*), sum(b) FROM " .. t)
        local n = streams(h)
        h:close()
        return out, n
      end
      local out, n = result(1)
      assert.are.equal("40|820", out)
      assert.are.equal(1, n)
      -- The last record is 40, n0, 40: with the id 39, or the b of the other n0, a key twice.
      local first, last = text:find("40", 1, true), text:match(".*()40")
      for at, other in pairs({ [first] = "39", [last] = "20" }) do
        write(path, text:sub(1, at - 1) .. other .. text:sub(at + 2))
        assert.is_truthy(result(1):find("^CORRUPT.*UNIQUE"))
        assert.are.equal((result(0)), (result(1)))
      end
      write(path, (text:gsub("40", "x40")))
      assert.is_truthy(result(1):find("^CORRUPT"))
      assert.are.equal((result(0)), (result(1)))
    end
  end)

  it("is loaded for an index, a write, and a second look in one statement", function()
    write(dir .. "/t.csv", texts(300).csv)
    local db = assert(flatql.open(dir, { stream_size = 1 }))
    assert(db:exec("CREATE TABLE u (id INTEGER PRIMARY KEY, n INTEGER)"))
    assert(db:exec("INSERT INTO u SELECT id, id % 10 FROM t"))
    db:close()
    local function after(sql)
      local h = assert(flatql.open(dir, { stream_size = 1 }))
      local out = ask(h, sql)
      local n = streams(h)
      h:close()
      return out .. " / " .. n
    end
    assert.are.equal("30 / 1", after("SELECT count(*) FROM u WHERE n = 3"))
    assert.are.equal("3 / 0", after("SELECT n FROM u WHERE id = 3"))
    assert.are.equal("300 / 0", after("SELECT max(id) FROM u WHERE id IN (3, 300)"))
    -- A join with many rows looks the keys up in a hash, with few in the index.
    assert.are.equal("300 / 2", after("SELECT count(*) FROM t JOIN u ON u.id = t.id"))
    assert.are.equal(
      "2 / 0",
      after("SELECT count(*) FROM (VALUES (1), (2)) x (a) JOIN u ON u.id = x.a")
    )
    assert.are.equal(
      "3 / 0",
      after(
        "SELECT count(*) FROM u a WHERE a.id < 4 AND EXISTS "
          .. "(SELECT 1 FROM u b WHERE b.n = a.n AND b.id > a.id)"
      )
    )
    local h = assert(flatql.open(dir, { stream_size = 1 }))
    assert.are.equal("300", ask(h, "SELECT count(*) FROM u"))
    assert(h:exec("UPDATE u SET n = 100 WHERE id = 5"))
    assert.are.equal(0, streams(h))
    assert.are.equal("100", ask(h, "SELECT max(n) FROM u"))
    h:close()
  end)

  it("keeps little of it in memory", function()
    local lines = { "id,v" }
    for i = 1, 30000 do
      lines[#lines + 1] = i .. ",some text of row " .. i
    end
    write(dir .. "/t.csv", table.concat(lines, "\n") .. "\n")
    local function held(size)
      local db = assert(flatql.open(dir, { stream_size = size }))
      collectgarbage()
      collectgarbage()
      local before = collectgarbage("count")
      assert.are.equal("30000", ask(db, "SELECT count(v) FROM t"))
      collectgarbage()
      collectgarbage()
      local kib = collectgarbage("count") - before
      db:close()
      return kib
    end
    assert.is_true(held(0) > 2000)
    assert.is_true(held(1) < 500)
    -- A join's arrays and hash go with the statement, also from LuaJIT's compiled code (in a
    -- process of its own, where nothing else is compiled).
    local child = helpers.spawn(([[
      local db = assert(require("flatql").open(%q, { stream_size = 1 }))
      local function live()
        collectgarbage()
        collectgarbage()
        return collectgarbage("count")
      end
      local function run(sql)
        for row in db:rows(sql) do
          assert(row[1] == 30000)
        end
      end
      run("SELECT count(v) FROM t")
      local before = live()
      run("SELECT count(b.v) FROM t a JOIN t b ON b.id = a.id")
      print(math.floor(live() - before))
    ]]):format(dir))
    local kept = child.line()
    child.close()
    assert.is_true((tonumber(kept) or 1e9) < 250)
  end)

  -- A file system whose open files tell of each read: hook(n), n the reads so far.
  local function watched(hook)
    local fs = {}
    for k, v in pairs(base) do
      fs[k] = v
    end
    local n = 0
    fs.open = function(path)
      local f, err, kind = base.open(path)
      if not f then
        return nil, err, kind
      end
      return {
        seek = function(_, ...)
          return f:seek(...)
        end,
        read = function(_, ...)
          n = n + 1
          hook(n)
          return f:read(...)
        end,
        close = function()
          return f:close()
        end,
      }
    end
    return fs
  end

  it("stays as it was when a new file takes its place", function()
    stream.BLOCK = 100
    write(dir .. "/t.csv", texts(100).csv)
    local armed = false
    local db = assert(flatql.open(dir, {
      stream_size = 1,
      fs = watched(function()
        if armed then
          armed = false
          write(dir .. "/new", "id,v,w\n1,a,2\n")
          assert(os.rename(dir .. "/new", dir .. "/t.csv"))
        end
      end),
    }))
    assert.are.equal("100", ask(db, "SELECT count(*) FROM t"))
    armed = true
    assert.are.equal("5050", ask(db, "SELECT sum(id) FROM t"))
    assert.is_false(armed)
    assert.are.equal("1", ask(db, "SELECT sum(id) FROM t")) -- the next statement: the new one
    db:close()
  end)

  it("fails with BUSY_SNAPSHOT when it is changed in place", function()
    stream.BLOCK = 100
    write(dir .. "/t.csv", texts(100).csv)
    local at
    local db = assert(flatql.open(dir, {
      stream_size = 1,
      fs = watched(function(n)
        if at and n >= at then
          at = nil
          write(dir .. "/t.csv", texts(90).csv)
        end
      end),
    }))
    at = 3 -- (while it is read the first time)
    local said = "BUSY_SNAPSHOT: " .. dir .. "/t.csv was changed while it was read"
    assert.are.equal(said, ask(db, "SELECT sum(id) FROM t"))
    assert.are.equal("4095", ask(db, "SELECT sum(id) FROM t"))
    db:close()
  end)

  it("is the same file for every statement of a transaction", function()
    stream.BLOCK = 100
    write(dir .. "/t.csv", texts(100).csv)
    local function replace(n)
      write(dir .. "/new", texts(n).csv)
      assert(os.rename(dir .. "/new", dir .. "/t.csv"))
    end
    local db = assert(flatql.open(dir, { stream_size = 1 }))
    assert(db:exec("BEGIN ISOLATION LEVEL REPEATABLE READ"))
    assert.are.equal("5050", ask(db, "SELECT sum(id) FROM t"))
    replace(10)
    assert.are.equal("5050", ask(db, "SELECT sum(id) FROM t"))
    -- Loaded whole, it is still that one; and it is what a write of it is checked against.
    assert.are.equal(
      "100",
      ask(db, "SELECT count(*) FROM t a WHERE EXISTS " .. "(SELECT 1 FROM t b WHERE b.id = a.id)")
    )
    assert.are.equal(0, streams(db))
    assert(db:exec("UPDATE t SET v = 'x' WHERE id = 1"))
    local ok, err = db:exec("COMMIT")
    assert.is_falsy(ok)
    assert.are.equal("BUSY_SNAPSHOT", err and err.code)
    if db.journal.depth > 0 then
      assert(db:exec("ROLLBACK"))
    end
    assert.are.equal("55", ask(db, "SELECT sum(id) FROM t"))
    assert(db:exec("BEGIN ISOLATION LEVEL READ COMMITTED"))
    assert.are.equal("55", ask(db, "SELECT sum(id) FROM t"))
    replace(20)
    assert.are.equal("210", ask(db, "SELECT sum(id) FROM t"))
    assert(db:exec("COMMIT"))
    db:close()
  end)

  it("follows stream_size: the open option and the PRAGMA", function()
    write(dir .. "/t.csv", texts(100).csv)
    local db = assert(flatql.open(dir))
    assert.are.equal("8388608", ask(db, "PRAGMA stream_size"))
    assert(db:exec("PRAGMA stream_size = 1000"))
    assert.are.equal("1000", ask(db, "PRAGMA main.stream_size"))
    assert.are.equal("100", ask(db, "SELECT count(*) FROM t"))
    assert.are.equal(1, streams(db))
    assert(db:exec("PRAGMA stream_size = 0"))
    assert.are.equal("100", ask(db, "SELECT count(*) FROM t"))
    assert.are.equal(0, streams(db))
    local ok, err = db:exec("PRAGMA stream_size = 'big'")
    assert.is_falsy(ok)
    assert.are.equal(
      "stream_size takes a number of bytes, 0 or more (0: no file is streamed)",
      err and err.message
    )
    db:close()
  end)
end)
