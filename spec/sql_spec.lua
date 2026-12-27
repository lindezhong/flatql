-- SQL against SQLite's results: every file in spec/sql/ (format: spec/sqltest.lua), run on
-- a fresh :memory: database, record by record. Results filled in by `make golden`; a REAL
-- that SQLite prints with a different last digit is accepted when it is the same double
-- (flatql's digits are correctly rounded, ARCHITECTURE.md#values).
local flatql = require("flatql")
local sqltest = require("spec.sqltest")
local T = require("flatql.types")

-- Text as SQLite's .mode quote shows it (printf.c %#Q): with a control character in it,
-- unistr('...') with \uXXXX for those and \\ for a backslash.
local function quote_text(s)
  if s:find("[%z\1-\31]") then
    s = s:gsub("'", "''"):gsub("\\", "\\\\"):gsub("[%z\1-\31]", function(c)
      return ("\\u%04x"):format(c:byte())
    end)
    return "unistr('" .. s .. "')"
  end
  return "'" .. s:gsub("'", "''") .. "'"
end

local function quote(v)
  local t = T.typeof(v)
  if t == "null" then
    return "NULL"
  elseif t == "integer" then
    return T.format_integer(v)
  elseif t == "real" then
    return T.format_real(v.n)
  elseif t == "text" then
    return quote_text(v)
  elseif t == "blob" then
    return "x'" .. T.hex(v.s):lower() .. "'"
  elseif t == "json" then
    return quote_text(v.s) -- its text as written, as SQLite shows JSON text
  end
  return tostring(v)
end

local function same_line(a, b)
  if a == b then
    return true
  end
  local fa, fb = {}, {}
  for x in (a .. ","):gmatch("(.-),") do
    fa[#fa + 1] = x
  end
  for x in (b .. ","):gmatch("(.-),") do
    fb[#fb + 1] = x
  end
  if #fa ~= #fb then
    return false
  end
  for i = 1, #fa do
    if fa[i] ~= fb[i] then
      local x, y = tonumber(fa[i]), tonumber(fb[i])
      if not (x and y and x == y and fa[i]:find("[%.e]") and fb[i]:find("[%.e]")) then
        return false
      end
    end
  end
  return true
end

local files = {}
local p = assert(io.popen("ls spec/sql/*.test spec/sql/sqlite/*.test 2>/dev/null"))
for path in p:lines() do
  files[#files + 1] = path
end
p:close()

describe("SQL", function()
  for _, path in ipairs(files) do
    it(path:match("^spec/sql/(.+)%.test$"), function()
      local f = assert(io.open(path, "rb"))
      local records = sqltest.parse(f:read("*a"))
      f:close()
      -- A fixed clock: 'now' is 2023-11-14 22:13:20.123 (UTC) in onlyif flatql records.
      -- SQLite's tests run as SQLite does: foreign keys unchecked until PRAGMA foreign_keys.
      local imported = path:match("^spec/sql/sqlite/") ~= nil
      local function fresh()
        return assert(flatql.open(":memory:", {
          clock = function()
            return 1700000000123
          end,
          foreign_keys = not imported,
          extension_path = { "spec/fixtures/extensions" },
        }))
      end
      local db = fresh()
      local bad = {}
      for _, r in ipairs(records) do
        local where = ("%s:%d"):format(path, r.line)
        if r.reset then
          db:close()
          db = fresh()
        end
        if r.xfail then
          bad[#bad + 1] = where .. ": xfail is for spec/standard only (use skipif flatql)"
        end
        local kind = r.skipif ~= "flatql" and r.kind -- skipif: the comment says why
        if kind == "ok" then
          local ok, err = db:exec(r.sql)
          if not ok then
            bad[#bad + 1] = where .. ": " .. tostring(err)
          end
        elseif kind == "error" then
          local ok, err = db:exec(r.sql)
          if ok then
            bad[#bad + 1] = where .. ": no error, expected " .. tostring(r.results[1])
          elseif not err or err.message ~= r.results[1] then
            bad[#bad + 1] = ("%s: %s, expected %s"):format(
              where,
              err and err.message,
              tostring(r.results[1])
            )
          end
        elseif kind == "query" then
          local ok, lines = pcall(function()
            local out = {}
            for row in db:rows(r.sql) do
              local vals = {}
              for i, v in ipairs(getmetatable(row).values) do
                vals[i] = quote(v)
              end
              out[#out + 1] = table.concat(vals, ",")
            end
            return out
          end)
          if not ok then
            bad[#bad + 1] = where .. ": " .. tostring(lines)
          else
            if r.sort then
              table.sort(lines)
            end
            local n = math.max(#lines, #r.results)
            for i = 1, n do
              if not same_line(lines[i] or "", r.results[i] or "") then
                bad[#bad + 1] = ("%s: row %d is %s, expected %s"):format(
                  where,
                  i,
                  tostring(lines[i]),
                  tostring(r.results[i])
                )
                break
              end
            end
          end
        end
      end
      assert.are.same({}, bad)
    end)
  end
end)
