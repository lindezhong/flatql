-- The spec helpers: golden files and temporary directories.
local helpers = require("spec.helpers")

local function read(path)
  local f = io.open(path, "rb")
  if not f then
    return nil
  end
  local s = f:read("*a")
  f:close()
  return s
end

describe("helpers.golden", function()
  local saved_root

  before_each(function()
    saved_root = helpers.GOLDEN
    helpers.GOLDEN = helpers.tmpdir() .. "/"
  end)

  after_each(function()
    helpers.rmdir((helpers.GOLDEN:gsub("/$", "")))
    helpers.GOLDEN = saved_root
  end)

  it("creates a missing file and fails once", function()
    assert.has_error(function()
      helpers.golden("a/b", "text\n")
    end)
    assert.are.equal("text\n", read(helpers.GOLDEN .. "a/b.txt"))
    helpers.golden("a/b", "text\n")
  end)

  it("writes .actual on a mismatch and removes it once it matches", function()
    pcall(helpers.golden, "c", "one\n")
    assert.has_error(function()
      helpers.golden("c", "two\n")
    end)
    assert.are.equal("two\n", read(helpers.GOLDEN .. "c.actual"))
    helpers.golden("c", "one\n")
    assert.is_nil(read(helpers.GOLDEN .. "c.actual"))
  end)
end)

describe("helpers.tmpdir", function()
  it("makes an empty directory and removes it", function()
    local dir = helpers.tmpdir()
    local f = assert(io.open(dir .. "/x", "wb"))
    f:close()
    helpers.rmdir(dir)
    assert.is_nil(io.open(dir .. "/x", "rb"))
  end)
end)
