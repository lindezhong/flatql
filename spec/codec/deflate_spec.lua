-- DEFLATE and CRC-32: texts come back from flatql's own streams, zlib's are read (blocks
-- stored, of fixed codes and of dynamic ones, distances over 32 KB of window), damaged and cut
-- ones are refused.
local D = require("flatql.codec.deflate")
local base64 = require("flatql.storage.base64")

-- What zlib makes of "flatql " six times and "sheet": at level 0, with fixed codes, at level 9.
local TEXT = ("flatql "):rep(6) .. "sheet"
local ZLIB = {
  stored = "AS8A0P9mbGF0cWwgZmxhdHFsIGZsYXRxbCBmbGF0cWwgZmxhdHFsIGZsYXRxbCBzaGVldA==",
  fixed = "S8tJLCnMUUgjTBVnpKaWAAA=",
}

-- Bytes no compression helps: Park-Miller's, the same on every interpreter.
local function noise(n)
  local x, out = 1, {}
  for i = 1, n do
    x = x * 16807 % 2147483647
    out[i] = string.char(x % 256)
  end
  return table.concat(out)
end

describe("codec/deflate", function()
  it("computes ZIP's CRC-32", function()
    assert.are.equal(0, D.crc32(""))
    assert.are.equal(0xCBF43926, D.crc32("123456789"))
    assert.are.equal(0xD202EF8D, D.crc32("\0"))
  end)

  it("reads zlib's streams", function()
    for name, b64 in pairs(ZLIB) do
      assert.are.equal(TEXT, D.inflate(assert(base64.decode(b64)), 1, #TEXT), name)
    end
  end)

  it("reads what it writes", function()
    local far = noise(33000)
    local all = {}
    for i = 0, 255 do
      all[#all + 1] = string.char(i):rep(i % 7 + 1)
    end
    local samples = {
      "",
      "a",
      "ab",
      "aaa",
      ("a"):rep(258),
      ("a"):rep(259),
      ("ab"):rep(70000),
      noise(70000), -- stored, more than one block
      far:sub(1, 32768) .. far:sub(1, 32768), -- the longest distance
      far .. far, -- beyond it
      table.concat(all),
    }
    for i, s in ipairs(samples) do
      local z = D.deflate(s)
      assert.is_true(D.inflate(z, 1, #s) == s, "sample " .. i)
      assert.is_true(D.inflate("xyz" .. z, 4, #s) == s, "sample " .. i .. ", not at the start")
      assert.is_true(#z <= #s + 5 * (math.floor(#s / 16384) + 2), "sample " .. i .. " grows")
    end
    assert.is_true(#D.deflate(("ab"):rep(70000)) < 400)
  end)

  it("refuses a stream that is cut, damaged, or not as long as it should be", function()
    local s = ("<row r='1'><c>12</c></row>"):rep(200) .. noise(300)
    local z = D.deflate(s)
    for cut = 0, #z - 1, 7 do
      local got, err = D.inflate(z:sub(1, cut), 1, #s)
      assert.is_nil(got)
      assert.are.equal("string", type(err))
    end
    assert.are.same({ nil, "more data than the archive says" }, { D.inflate(z, 1, #s - 1) })
    assert.are.same({ nil, "less data than the archive says" }, { D.inflate(z, 1, #s + 1) })
    assert.are.same({ nil, "a block of no known kind" }, { D.inflate("\7") })
    -- A changed byte gives an error or other data, never a Lua error.
    for i = 1, #z, 3 do
      local bad = z:sub(1, i - 1) .. string.char((z:byte(i) + 85) % 256) .. z:sub(i + 1)
      local got, err = D.inflate(bad, 1, #s)
      assert.is_true(got ~= nil or type(err) == "string")
    end
  end)
end)
