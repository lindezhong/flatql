-- ZIP archives: what `zip` makes is read, what flatql writes `unzip` tests; an entry that did not
-- change keeps its compressed bytes; damaged archives are refused.
local Z = require("flatql.codec.zip")
local helpers = require("spec.helpers")

local function read(path)
  local f = assert(io.open(path, "rb"))
  local s = f:read("*a")
  f:close()
  return s
end

local function write(path, s)
  local f = assert(io.open(path, "wb"))
  f:write(s)
  f:close()
end

local function has(program)
  local ok = os.execute("command -v " .. program .. " >/dev/null 2>&1")
  return ok == true or ok == 0
end

local LONG = ("a line of text, "):rep(500)

local function sample()
  return Z.write(nil, { ["b/one.xml"] = LONG, ["a.txt"] = "a", ["none"] = "" }, {
    "b/one.xml",
    "a.txt",
    "none",
  })
end

describe("codec/zip", function()
  it("reads what it writes, entries in order, names in any case", function()
    local s = sample()
    assert.are.equal(s, sample()) -- (the time is not in it)
    assert.is_true(Z.is(s))
    local a = assert(Z.read(s))
    local names = {}
    for i, e in ipairs(a.entries) do
      names[i] = e.name
    end
    assert.are.same({ "b/one.xml", "a.txt", "none" }, names)
    assert.are.equal(LONG, Z.data(a, "B/One.xml"))
    assert.are.equal("a", Z.data(a, "a.txt"))
    assert.are.equal("", Z.data(a, "none"))
    assert.are.same({}, { Z.data(a, "nothing") })
  end)

  it("keeps the bytes of what does not change", function()
    local a = assert(Z.read(sample()))
    local s = Z.write(a, { ["a.txt"] = "changed", ["none"] = false, ["new"] = "n" }, { "new" })
    local b = assert(Z.read(s))
    local function packed(x, name)
      local e = x.by_name[name]
      return x.bytes:sub(e.at, e.at + e.csize - 1)
    end
    assert.are.equal(packed(a, "b/one.xml"), packed(b, "b/one.xml"))
    assert.are.equal("changed", Z.data(b, "a.txt"))
    assert.are.equal("n", Z.data(b, "new"))
    assert.is_nil(b.by_name.none)
    assert.are.equal(3, #b.entries)
    assert.are.equal(sample(), Z.write(a, {}))
  end)

  it("refuses archives that are cut or damaged", function()
    local s = sample()
    for cut = 0, #s - 1, 5 do
      local got, err = Z.read(s:sub(1, cut))
      assert.is_nil(got)
      assert.are.equal("string", type(err))
    end
    local a = assert(Z.read(s))
    local at = a.by_name["a.txt"].at
    local bad = assert(Z.read(s:sub(1, at - 1) .. "b" .. s:sub(at + 1)))
    assert.are.same({ nil, "a.txt: its checksum does not fit" }, { Z.data(bad, "a.txt") })
    local flag = s:find("PK\1\2", 1, true) + 8
    local locked = s:sub(1, flag - 1) .. "\1" .. s:sub(flag + 1)
    assert.are.same({ nil, "an encrypted archive" }, { Z.read(locked) })
  end)

  it("reads an archive with bytes before it and a comment after it", function()
    local s = "#!junk\n" .. sample()
    s = s:sub(1, -3) .. "\5\0hello"
    local a = assert(Z.read(s))
    assert.are.equal("hello", a.comment)
    assert.are.equal(LONG, Z.data(a, "b/one.xml"))
    assert.are.equal("hello", assert(Z.read(Z.write(a, {}))).comment)
  end)

  it("agrees with zip and unzip", function()
    if helpers.windows or not (has("zip") and has("unzip")) then
      pending("needs zip and unzip")
      return
    end
    local dir = helpers.tmpdir()
    write(dir .. "/one.txt", LONG)
    write(dir .. "/two.txt", "2")
    assert(os.execute(("cd '%s' && zip -q -9 t.zip one.txt two.txt"):format(dir)))
    -- (from a pipe zip does not know the sizes before the data: they come after it)
    assert(os.execute(("cd '%s' && cat one.txt | zip -q p.zip - "):format(dir)))
    local a = assert(Z.read(read(dir .. "/t.zip")))
    assert.are.equal(LONG, Z.data(a, "one.txt"))
    assert.are.equal("2", Z.data(a, "two.txt"))
    assert.are.equal(LONG, Z.data(assert(Z.read(read(dir .. "/p.zip"))), "-"))
    write(dir .. "/o.zip", Z.write(a, { ["two.txt"] = LONG .. "2", ["three"] = "3" }, { "three" }))
    local ok = os.execute(("unzip -tq '%s/o.zip' >/dev/null"):format(dir))
    assert.is_true(ok == true or ok == 0)
    helpers.rmdir(dir)
  end)
end)
