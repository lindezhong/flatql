-- What reading a file leaves in memory: only what the decoder gives. LuaJIT's compiled code holds
-- the functions it was made from, and through them the text, its lines and the rows, unless the
-- decoder lets go of them (Lua 5.1 and 5.4 hold nothing).
require("flatql")

local ROWS = 10000

local function file(first, record, last)
  local out = { first }
  for i = 1, ROWS do
    out[#out + 1] = record:format(i, i, i * 2)
  end
  out[#out] = out[#out]:gsub(",\n$", "\n")
  out[#out + 1] = last
  return table.concat(out)
end

local JSON = ' {"id": %d, "name": "n%d", "qty": %d},\n'
local YAML = "- id: %d\n  name: n%d\n  qty: %d\n"
local FILES = {
  { "csv", "a table", file("id,name,qty\n", "%d,n%d,%d\n", "") },
  { "json", "an array", file("[\n", JSON, "]\n") },
  { "json", "an object", file('{"$schema": "#", "rows": [\n', JSON, "]}\n") },
  { "yaml", "a sequence", file("", YAML, "") },
  { "yaml", "a mapping", file("$schema: '#'\nrows:\n", YAML, "") },
  { "yaml", "a mapping, rows first", file("rows:\n", YAML, "$schema: '#'\n") },
}

local function live()
  for _ = 1, 3 do
    collectgarbage()
  end
  return collectgarbage("count")
end

describe("a decoder keeps nothing:", function()
  for _, f in ipairs(FILES) do
    for _, what in ipairs({ "decode", "parse" }) do
      it(f[1] .. ", " .. f[2] .. ", " .. what, function()
        local codec = require("flatql.codec." .. f[1])
        if rawget(_G, "jit") then
          require("jit").flush()
        end
        local before = live()
        for _ = 1, 2 do
          local doc = codec[what](f[3], {})
          assert.are.equal(ROWS, #(doc.rows or doc.records))
        end
        -- (the compiled code itself is not in it)
        assert.is_true(live() - before < 500)
      end)
    end
  end
end)
