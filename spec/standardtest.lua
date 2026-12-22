-- The SQL standard's tests (spec/standard/): what spec/standard_spec.lua and `make golden`
-- (scripts/golden.lua) share. The files are spec/sqltest.lua's format, each record under a
-- `feature` line naming the standard's feature it tests (ISO/IEC 9075, the identifiers of
-- its conformance annex); their results are PostgreSQL's, run in single-user mode.
--
-- A result line is a row's values separated by commas, in one notation for both sides:
-- NULL, numbers as printed, 'text' (quotes doubled; with a control character,
-- unistr('...')), x'0a' for binary strings, TRUE / FALSE, and dates, times, timestamps
-- and intervals unquoted as PostgreSQL prints them (ISO, UTC, IntervalStyle postgres). An
-- error record's result is PostgreSQL's SQLSTATE; flatql has none (feature E171), so only
-- the failure is checked.
local M = {}

---Text in the notation above.
---@param s string
---@return string
function M.quote_text(s)
  if s:find("[%z\1-\31]") then
    s = s:gsub("'", "''"):gsub("\\", "\\\\"):gsub("[%z\1-\31]", function(c)
      return ("\\u%04x"):format(c:byte())
    end)
    return "unistr('" .. s .. "')"
  end
  return "'" .. s:gsub("'", "''") .. "'"
end

-- PostgreSQL's type OIDs (pg_type.dat) by how their values are written.
local NUMBER = { [20] = true, [21] = true, [23] = true, [26] = true, [700] = true }
NUMBER[701], NUMBER[1700] = true, true
local DATETIME = { [1082] = true, [1083] = true, [1114] = true, [1184] = true }
DATETIME[1186], DATETIME[1266] = true, true

---A value PostgreSQL printed (its output function's text) in the notation above.
---@param text string|nil nil for NULL
---@param oid integer its type
---@return string
function M.pg_value(text, oid)
  if text == nil then
    return "NULL"
  elseif oid == 16 then
    return text == "t" and "TRUE" or "FALSE"
  elseif NUMBER[oid] or DATETIME[oid] then
    return text
  elseif oid == 17 then
    return "x'" .. text:gsub("^\\x", "") .. "'"
  end
  return M.quote_text(text)
end

---What `postgres --single -j` printed for statements sent one by one: for each, { error =
---SQLSTATE } or { rows = { line } } (no rows for a statement that returns none). Its
---output is split at the prompts ("backend> "), the first piece being its banner; an
---error is its log line (log_line_prefix '@@%e '), a row its columns, one per line:
---`\t 1: name = "value"\t(typeid = 23, ...)`, a NULL column left out.
---@param out string stdout and stderr together
---@param n integer how many statements were sent
---@param base table<integer, integer>? a domain's type OID -> its base type's
---@return table[]
function M.parse_pg(out, n, base)
  base = base or {}
  local pieces = {}
  local start = 1
  while true do
    local i, j = out:find("backend> ", start, true)
    if not i then
      pieces[#pieces + 1] = out:sub(start)
      break
    end
    pieces[#pieces + 1] = out:sub(start, i - 1)
    start = j + 1
  end
  local results = {}
  for k = 1, n do
    local piece = pieces[k + 1]
    if not piece then
      break
    end
    local state = piece:match("@@(%w+) ERROR:") or piece:match("@@(%w+) FATAL:")
    if state then
      results[k] = { error = state }
    else
      -- Blocks end at a line "\t----": the columns' descriptions, then each row (empty
      -- when all its values are NULL).
      local blocks, cur = {}, {}
      for line in piece:gmatch("([^\n]*)\n") do
        if line == "\t----" then
          blocks[#blocks + 1] = table.concat(cur, "\n") .. "\n"
          cur = {}
        else
          cur[#cur + 1] = line
        end
      end
      local rows = {}
      if #blocks > 0 then
        local types = {}
        for col, oid in blocks[1]:gmatch("\t%s*(%d+): [^\n]-\t%(typeid = (%d+),") do
          types[tonumber(col)] = base[tonumber(oid)] or tonumber(oid)
        end
        for b = 2, #blocks do
          local got = {}
          for col, value in blocks[b]:gmatch('\t%s*(%d+): .- = "(.-)"\t%(typeid = %d+,') do
            got[tonumber(col)] = value
          end
          local vals = {}
          for col = 1, #types do
            vals[col] = M.pg_value(got[col], types[col])
          end
          rows[#rows + 1] = table.concat(vals, ",")
        end
      end
      results[k] = { rows = rows }
    end
  end
  return results
end

---The fields of a result line: split at commas outside quotes.
---@param line string
---@return string[]
function M.fields(line)
  local out, cur, quoted = {}, {}, false
  for c in line:gmatch(".") do
    if c == "'" then
      quoted = not quoted
      cur[#cur + 1] = c
    elseif c == "," and not quoted then
      out[#out + 1] = table.concat(cur)
      cur = {}
    else
      cur[#cur + 1] = c
    end
  end
  out[#out + 1] = table.concat(cur)
  return out
end

local function number(field)
  if field == "TRUE" then
    return 1
  elseif field == "FALSE" then
    return 0
  end
  return tonumber(field)
end

-- A quoted field that is a JSON object or array, without the white space outside its strings;
-- nil for another.
local function json_field(field)
  local text = field:match("^'([%[{].*[%]}])'$")
  if not text or not require("flatql.jsonvalue").parse((text:gsub("''", "'"))) then
    return nil
  end
  local out, i = {}, 1
  while i <= #text do
    local q = text:find('"', i, true) or (#text + 1)
    out[#out + 1] = text:sub(i, q - 1):gsub("%s+", "")
    local j = q + 1
    while j <= #text and text:sub(j, j) ~= '"' do
      j = j + (text:sub(j, j) == "\\" and 2 or 1)
    end
    out[#out + 1] = text:sub(q, j)
    i = j + 1
  end
  return table.concat(out)
end

---Whether flatql's line equals the expected one: field by field, the same text or the same
---number. A number within ±2^53 is the same whatever its spelling (PostgreSQL's NUMERIC
---1.50 and flatql's REAL 1.5, 1 and 1.0), and TRUE / FALSE are 1 / 0, which flatql's comparisons
---give as SQLite's do (the standard's are BOOLEAN): the value is checked, not its type.
--- JSON objects and arrays are the same with other white space between their tokens:
--- PostgreSQL's constructors write {"a" : 1}, flatql's {"a":1}.
---@param got string
---@param want string
---@return boolean
function M.same(got, want)
  if got == want then
    return true
  end
  local a, b = M.fields(got), M.fields(want)
  if #a ~= #b then
    return false
  end
  for i = 1, #a do
    if a[i] ~= b[i] then
      local x, y = number(a[i]), number(b[i])
      -- Beyond 2^53 a double holds no integer exactly: then only the same text is equal.
      local ja = not x and json_field(a[i])
      local same = x and y and x == y and math.abs(x) <= 2 ^ 53
      if not same and not (ja and ja == json_field(b[i])) then
        return false
      end
    end
  end
  return true
end

---A file's records in blocks of one feature each: { feature, records }. A record's feature
---is the last `feature` line at or before it; a record before any is an error.
---@param records table[] spec/sqltest.lua's parse
---@param path string for the error
---@return table[]
function M.blocks(records, path)
  local blocks, current = {}, nil
  for _, r in ipairs(records) do
    if r.feature and (not current or current.feature ~= r.feature) then
      current = { feature = r.feature, records = {} }
      blocks[#blocks + 1] = current
    end
    if not current then
      error(("%s:%d: a record before any feature line"):format(path, r.line))
    end
    current.records[#current.records + 1] = r
  end
  return blocks
end

-- The statuses of spec/standard/features.tsv.
M.STATUSES = {
  yes = "supported: every record of the feature passes (none is marked xfail)",
  partial = "supported in part: its records marked xfail fail, the others pass",
  no = "not supported: its records, if any, include xfail ones (they fail)",
  host = "a host language's (embedded SQL, modules, locators): not for flatql's Lua API",
  network = "connections to servers: out of flatql's scope",
}

---spec/standard/features.tsv: the standard's features with flatql's status, in the order
---of the file, and by identifier.
---@param path string
---@return table[] list, table<string, table> by_id
function M.features(path)
  local list, by_id = {}, {}
  local f = assert(io.open(path, "rb"))
  local n = 0
  for line in f:lines() do
    n = n + 1
    if line ~= "" and not line:match("^#") then
      local id, name, status, note = line:match("^([^\t]+)\t([^\t]+)\t([^\t]+)\t?(.*)$")
      if not id then
        error(("%s:%d: not id, name, status, note"):format(path, n))
      end
      local e = { id = id, name = name, status = status, note = note, line = n }
      list[#list + 1] = e
      by_id[id] = e
    end
  end
  f:close()
  return list, by_id
end

return M
