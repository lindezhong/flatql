-- The examples (example/README.md) run and give the results their comments show; running
-- them changes no file under example/. UPDATE_GOLDEN=1 writes the results instead.
local flatql = require("flatql")
local ex = require("spec.exampletest")
local helpers = require("spec.helpers")

local function read(path)
  local f = assert(io.open(path, "rb"))
  local s = f:read("*a")
  f:close()
  return s
end

-- Whether a shell command succeeded (os.execute differs between 5.1 and 5.2+).
local function sh(cmd)
  local a, _, c = os.execute(cmd)
  if type(a) == "number" then
    return a == 0
  end
  return a == true and (c == nil or c == 0)
end

local function lines_of(text)
  local out = {}
  for l in (text .. (text:sub(-1) == "\n" and "" or "\n")):gmatch("(.-)\n") do
    out[#out + 1] = l
  end
  return out
end

-- Every file under example/ with its contents: what must not change.
local function snapshot()
  local out = {}
  local p = assert(io.popen("find example -type f | sort"))
  for path in p:lines() do
    out[#out + 1] = path .. "\n" .. read(path)
  end
  p:close()
  return table.concat(out, "\0")
end

local files = {}
local p = assert(io.popen("find example -name '*.sql' | sort"))
for path in p:lines() do
  files[#files + 1] = path
end
p:close()

describe("example", function()
  local before = snapshot()

  for _, path in ipairs(files) do
    it(path, function()
      local lines = lines_of(read(path))
      -- The topic's db/ (if any), copied: the example runs on the copy.
      local data = path:match("^(.*)/[^/]+$") .. "/db"
      local tmp, db
      local opts = { extension_path = { "example/extensions" } } -- the extensions topic's
      if sh("test -d '" .. data .. "'") then
        tmp = helpers.tmpdir()
        assert(sh("cp -R '" .. data .. "' '" .. tmp .. "/db'"))
        db = assert(flatql.open(tmp .. "/db", opts))
      else
        db = assert(flatql.open(":memory:", opts))
      end
      finally(function()
        if tmp then
          helpers.rmdir(tmp)
        end
      end)
      local bad, writes = {}, {}
      for _, s in ipairs(ex.statements(lines)) do
        local got = ex.result(db, s.sql)
        writes[#writes + 1] = { s = s, got = got }
        local same = #got == #s.block
        for i = 1, #got do
          if not same then
            break
          end
          local a, b = ex.cells(got[i]), ex.cells(s.block[i])
          same = table.concat(a, "\0") == table.concat(b, "\0")
        end
        if not same then
          bad[#bad + 1] = ("%s:%d: %s\n  got:\n%s\n  expected:\n%s"):format(
            path,
            s.line,
            s.sql,
            table.concat(got, "\n"),
            table.concat(s.block, "\n")
          )
        end
      end
      if os.getenv("UPDATE_GOLDEN") == "1" and #bad > 0 then
        for k = #writes, 1, -1 do
          local w = writes[k]
          for _ = w.s.from, w.s.to do
            table.remove(lines, w.s.from)
          end
          for j = #w.got, 1, -1 do
            table.insert(lines, w.s.from, w.got[j])
          end
        end
        local f = assert(io.open(path, "wb"))
        f:write(table.concat(lines, "\n"), "\n")
        f:close()
        return
      end
      assert.are.same({}, bad)
    end)
  end

  it("leaves example/ as it was", function()
    if os.getenv("UPDATE_GOLDEN") == "1" then
      return
    end
    assert.is_true(before == snapshot())
  end)
end)
