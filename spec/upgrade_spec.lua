-- Extension versions and upgrades (design 16.4-16.7, 2b X5): the version graph and its
-- path (PostgreSQL's find_update_path), what opening a database does with another version
-- of an extension, ALTER EXTENSION UPDATE, and the upgrade itself. The fixtures are a
-- vkit extension in three code versions (spec/fixtures/versions/v1, v2, v3): key:value
-- lines in 1.0, key=value from 2.0.
local flatql = require("flatql")
local helpers = require("spec.helpers")
local versions = require("flatql.versions")

local V = "spec/fixtures/versions"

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

local function messages(db)
  local out = {}
  for i, ev in ipairs(db:events()) do
    out[i] = ev.kind .. ": " .. ev.message
  end
  return out
end

describe("the version graph", function()
  -- A graph by hand: edges { from, to, downgrade? }, compatible versions, the code's.
  local function graph(steps, compatible, code)
    local edges, seen, vertices = {}, {}, {}
    local function vertex(v)
      if not seen[v] then
        seen[v], edges[v] = true, {}
        vertices[#vertices + 1] = v
      end
    end
    vertex(code)
    for _, s in ipairs(steps) do
      vertex(s[1])
      vertex(s[2])
      local list = edges[s[1]]
      list[#list + 1] = { to = s[2], cost = 1, step = { downgrade = s[3] == true } }
    end
    for _, v in ipairs(compatible or {}) do
      vertex(v)
      local list = edges[v]
      list[#list + 1] = { to = code, cost = 0 }
    end
    table.sort(vertices)
    return edges, vertices
  end
  local function path(e, vs, from, to, down)
    local p = versions.path(e, vs, from, to, down)
    return p and versions.show(from, p) or nil
  end

  it("takes the fewest steps, a compatible version costing none", function()
    local e, vs = graph({ { "1.0", "1.1" }, { "1.1", "1.2" }, { "1.0", "1.2" } }, { "1.2" }, "2.0")
    assert.are.equal("1.0--1.2--2.0", path(e, vs, "1.0", "2.0"))
    assert.are.equal("1.1--1.2--2.0", path(e, vs, "1.1", "2.0"))
    assert.is_nil(path(e, vs, "0.9", "2.0"))
  end)

  it("breaks a tie for the predecessor whose name sorts first (extension.c:1868)", function()
    local e, vs = graph({ { "a", "c" }, { "a", "b" }, { "c", "d" }, { "b", "d" } }, nil, "d")
    assert.are.equal("a--b--d", path(e, vs, "a", "d"))
  end)

  it("takes a downgrade step only when allowed", function()
    local e, vs = graph({ { "2.0", "1.0", true } }, nil, "1.0")
    assert.is_nil(path(e, vs, "2.0", "1.0"))
    assert.are.equal("2.0--1.0", path(e, vs, "2.0", "1.0", true))
  end)
end)

describe("an upgrade", function()
  local dir
  before_each(function()
    dir = helpers.tmpdir()
  end)
  after_each(function()
    helpers.rmdir(dir)
  end)

  local function open(code, opts)
    opts = opts or {}
    opts.extension_path = { V .. "/" .. code }
    return assert(flatql.open(dir, opts))
  end

  -- A database of vkit 1.0: data.vk (a file), kv (declared), plain.json.
  local function setup(lines)
    write(dir .. "/data.vk", lines or "a:x\ndrop:y\nb:z\n")
    write(dir .. "/plain.json", '[{"n": 1}]\n')
    local db = open("v1")
    assert(db:exec("CREATE EXTENSION vkit"))
    assert(db:exec("CREATE TABLE kv (k TEXT, v TEXT) USING vk"))
    assert(db:exec("INSERT INTO kv VALUES ('q', 'w')"))
    db:close()
  end

  it("runs when the database is opened with the newer code", function()
    setup()
    local db = open("v2")
    assert.are.same({
      "notice: extension vkit upgraded from 1.0 to 2.0 (tables: kv, data; backup 1)",
    }, messages(db))
    assert.are.equal("a=X\nb=Z\n", read(dir .. "/data.vk"))
    assert.are.equal("q=W\n", read(dir .. "/kv.vk"))
    assert.are.equal(
      '[\n  {"extname": "vkit", "extversion": "2.0"}\n]\n',
      read(dir .. "/.flatql/extensions.json")
    )
    assert.are.same(
      { "vkit|2.0|2.0|enabled" },
      all(db, "SELECT extname, extversion, code_version, state FROM flatql.extension_status")
    )
    assert.are.same({ "a|X", "b|Z" }, all(db, "SELECT * FROM data"))
  end)

  it("waits in a read-only handle, or when asked to, and ALTER EXTENSION runs it", function()
    setup()
    local ro = open("v2", { readonly = true })
    local why = "extension vkit is to be upgraded from 1.0 to 2.0"
    assert.are.equal(
      "table data needs extension vkit: " .. why .. " (not in a read-only handle: open it to write)",
      fails(ro, "SELECT * FROM data").message
    )
    assert.are.same({ "1" }, all(ro, "SELECT n FROM plain")) -- the rest works
    assert.are.equal("a:x\ndrop:y\nb:z\n", read(dir .. "/data.vk"))
    local db = open("v2", { extension_upgrade = "manual" })
    assert.are.same(
      { "vkit|1.0|pending_upgrade" },
      all(db, "SELECT extname, extversion, state FROM flatql.extension_status")
    )
    assert.are.equal(
      "table kv needs extension vkit: " .. why .. " (ALTER EXTENSION vkit UPDATE)",
      fails(db, "SELECT * FROM kv").message
    )
    assert.are.equal(
      'extension "vkit" has no version "9" (its code in ' .. V .. "/v2/vkit is version 2.0)",
      fails(db, "ALTER EXTENSION vkit UPDATE TO '9'").message
    )
    assert(db:exec("BEGIN; ALTER EXTENSION vkit UPDATE TO '2.0'; ROLLBACK"))
    assert.are.equal("a:x\ndrop:y\nb:z\n", read(dir .. "/data.vk"))
    assert.matches("needs extension vkit", fails(db, "SELECT * FROM kv").message)
    messages(db)
    assert(db:exec("ALTER EXTENSION main.vkit UPDATE"))
    assert.are.same(
      { "notice: extension vkit upgraded from 1.0 to 2.0 (tables: kv, data; backup 1)" },
      messages(db)
    )
    assert.are.same({ "q|W" }, all(db, "SELECT * FROM kv"))
    assert.are.equal(
      'version "2.0" of extension "vkit" is already installed',
      fails(db, "ALTER EXTENSION vkit UPDATE").message
    )
  end)

  it("changes nothing when a row fails, and says where", function()
    setup("a:x\nboom:y\n")
    local db = open("v2")
    local msg = "upgrading extension vkit from 1.0 to 2.0: table data, row 2: upgrade 1.0--2.0: "
      .. "row: cannot upgrade boom"
    assert.are.same({
      "warning: extension vkit: the automatic upgrade from 1.0 to 2.0 failed (" .. msg .. ")",
    }, messages(db))
    assert.are.equal("a:x\nboom:y\n", read(dir .. "/data.vk"))
    assert.are.equal("q:w\n", read(dir .. "/kv.vk"))
    assert.matches(
      "automatic upgrade from 1.0 to 2.0 failed",
      fails(db, "SELECT * FROM kv").message
    )
    assert.are.same({ "1" }, all(db, "SELECT n FROM plain"))
    assert.are.equal(msg, fails(db, "ALTER EXTENSION vkit UPDATE").message)
  end)

  it("checks the new rows as any write: types and constraints", function()
    setup()
    local db = open("v1")
    assert(db:exec("CREATE TABLE nums (k TEXT, v INTEGER CHECK (v > 0)) USING vk"))
    assert(db:exec("INSERT INTO nums VALUES ('one', 1)"))
    db:close()
    local db2 = open("v2", { extension_upgrade = "manual" })
    -- 1.0--2.0 upper-cases v: "1" stays 1, an INTEGER.
    assert(db2:exec("ALTER EXTENSION vkit UPDATE"))
    assert.are.same({ "one|1" }, all(db2, "SELECT * FROM nums"))
    assert.are.equal("one=1\n", read(dir .. "/nums.vk"))
  end)

  it("fails when a new row breaks a constraint, changing nothing", function()
    setup()
    local db = open("v1")
    assert(db:exec("CREATE TABLE low (k TEXT, v TEXT CHECK (v = lower(v))) USING vk"))
    assert(db:exec("INSERT INTO low VALUES ('a', 'x')"))
    db:close()
    local db2 = open("v2", { extension_upgrade = "manual" })
    assert.matches(
      "^upgrading extension vkit from 1.0 to 2.0: table low, row 1: CHECK constraint failed",
      fails(db2, "ALTER EXTENSION vkit UPDATE").message
    )
    assert.are.equal("a:x\n", read(dir .. "/low.vk"))
    assert.are.equal("a:x\ndrop:y\nb:z\n", read(dir .. "/data.vk"))
    assert.are.same(
      { "vkit|1.0|pending_upgrade" },
      all(db2, "SELECT extname, extversion, state FROM flatql.extension_status")
    )
  end)

  it("goes back only through a downgrade, and only when asked", function()
    setup()
    open("v2"):close() -- 2.0 now
    local old = open("v1")
    assert.are.equal(
      "table data needs extension vkit: extension vkit: the data of version 2.0 reaches the "
        .. "code's 1.0 only through a downgrade (ALTER EXTENSION vkit UPDATE)",
      fails(old, "SELECT * FROM data").message
    )
    assert.are.equal("a=X\nb=Z\n", read(dir .. "/data.vk")) -- the older code did not touch it
    messages(old)
    assert(old:exec("ALTER EXTENSION vkit UPDATE"))
    assert.are.same({
      "warning: extension vkit: the update path 2.0--1.0 goes through a downgrade",
      "notice: extension vkit upgraded from 2.0 to 1.0 (tables: kv, data; backup 2)",
    }, messages(old))
    assert.are.equal("a:x\nb:z\n", read(dir .. "/data.vk"))
  end)

  it("runs every step of the path in turn, and shows the paths", function()
    setup()
    local db = open("v3")
    -- 1.0--1.5 (reads ':', adds "~"), 1.5--2.1 (adds "^"), 2.1 compatible with 3.0.
    assert.are.equal("a=x~^\ndrop=y~^\nb=z~^\n", read(dir .. "/data.vk"))
    assert.are.same({
      "vkit|1.0|3.0|1.0--1.5--2.1--3.0|false",
      "vkit|1.5|3.0|1.5--2.1--3.0|false",
      "vkit|2.0|3.0|2.0--2.1--3.0|false",
      "vkit|2.1|3.0|2.1--3.0|false",
    }, all(db, "SELECT * FROM flatql.extension_update_paths"))
  end)

  it("finds the steps in the control file where directories cannot be listed", function()
    setup()
    local ext = helpers.tmpdir()
    local src = V .. "/v2/vkit"
    for _, f in ipairs({
      "lua/flatql/formats/vk/init.lua",
      "upgrade/1.0--2.0/init.lua",
      "upgrade/1.0--2.0/colon.lua",
    }) do
      helpers.mkdir((ext .. "/vkit/" .. f):match("^(.*)/[^/]+$"))
      write(ext .. "/vkit/" .. f, assert(read(src .. "/" .. f)))
    end
    write(
      ext .. "/vkit/vkit.control",
      assert(read(src .. "/vkit.control")) .. "upgrades = '1.0--2.0'\n"
    )
    local db = assert(flatql.open(dir, { extension_path = { ext }, fs = "stdlib" }))
    assert.are.same({ "q|W" }, all(db, "SELECT * FROM kv"))
    assert.are.equal("q=W\n", read(dir .. "/kv.vk"))
    helpers.rmdir(ext)
  end)

  it("upgrades an attached database only when asked", function()
    setup()
    local main = helpers.tmpdir()
    local db = assert(flatql.open(main, { extension_path = { V .. "/v2" } }))
    assert(db:exec("ATTACH '" .. dir .. "' AS other"))
    assert.matches("needs extension vkit", fails(db, "SELECT * FROM other.kv").message)
    assert(db:exec("ALTER EXTENSION other.vkit UPDATE"))
    assert.are.same({ "q|W" }, all(db, "SELECT * FROM other.kv"))
    assert.are.equal("q=W\n", read(dir .. "/kv.vk"))
    db:close()
    helpers.rmdir(main)
  end)

  it("edits a cst format's file in place: only the rows that changed", function()
    local ext = helpers.tmpdir()
    local src = "example/extensions/textkit"
    for _, f in ipairs({
      "textkit.control",
      "lua/textkit/text.lua",
      "lua/flatql/formats/txt/init.lua",
      "lua/flatql/functions/slugify.lua",
      "lua/flatql/aggregates/geomean.lua",
      "lua/flatql/collations/natural.lua",
      "lua/flatql/cli/modes/markdown.lua",
      "lua/flatql/types/semver/init.lua",
      "lua/flatql/index_types/trigram/init.lua",
      "lua/flatql/table_functions/words.lua",
      "lua/flatql/fdw/lines_fdw_handler.lua",
      "lua/flatql/fdw/lines_fdw_validator.lua",
    }) do
      helpers.mkdir((ext .. "/textkit/" .. f):match("^(.*)/[^/]+$"))
      write(ext .. "/textkit/" .. f, assert(read(src .. "/" .. f)))
    end
    write(dir .. "/todo.txt", "# mine\ntodo: one\n\ndone: two\n")
    local db = assert(flatql.open(dir, { extension_path = { ext } }))
    assert(db:exec("CREATE EXTENSION textkit"))
    db:close()
    local control = assert(read(ext .. "/textkit/textkit.control"))
    write(ext .. "/textkit/textkit.control", (control:gsub("version = '1.0'", "version = '1.1'")))
    helpers.mkdir(ext .. "/textkit/upgrade/1.0--1.1")
    write(
      ext .. "/textkit/upgrade/1.0--1.1/init.lua",
      'return { row = function(r) r.line = r.line:gsub("^todo:", "TODO:") return r end }\n'
    )
    local newer = assert(flatql.open(dir, { extension_path = { ext } }))
    assert.are.same(
      { "notice: extension textkit upgraded from 1.0 to 1.1 (tables: todo; backup 1)" },
      messages(newer)
    )
    assert.are.equal("# mine\nTODO: one\n\ndone: two\n", read(dir .. "/todo.txt"))
    helpers.rmdir(ext)
  end)
end)
