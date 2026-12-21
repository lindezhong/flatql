-- The SQL standard (ISO/IEC 9075): spec/standard/*.test (spec/standardtest.lua says how),
-- results from PostgreSQL (`make golden`), against spec/standard/features.tsv, flatql's
-- status of each of the standard's features. Each feature's records run on a new
-- :memory: database. A feature marked yes must pass every record; one marked partial or
-- no must fail at least one of its records, if it has any (all passing means the table is
-- behind: mark it yes); host and network ones have none. Every feature marked yes has
-- records (a feature with subfeatures through theirs).
local flatql = require("flatql")
local sqltest = require("spec.sqltest")
local std = require("spec.standardtest")
local T = require("flatql.types")

local FEATURES = "spec/standard/features.tsv"

local function quote(v)
  local t = T.typeof(v)
  if t == "null" then
    return "NULL"
  elseif t == "integer" then
    return T.format_integer(v)
  elseif t == "real" then
    return T.format_real(v.n)
  elseif t == "text" then
    return std.quote_text(v)
  elseif t == "blob" then
    return "x'" .. T.hex(v.s):lower() .. "'"
  elseif t == "boolean" then
    return v and "TRUE" or "FALSE"
  elseif t == "json" then
    return std.quote_text(v.s)
  end
  return tostring(v) -- dates, times, timestamps, intervals: PostgreSQL's text
end

---Run a record on db: nil when it gives what the file says, else why not.
local function run(db, r)
  if r.kind == "ok" then
    local ok, err = db:exec(r.sql)
    return not ok and tostring(err) or nil
  elseif r.kind == "error" then
    local ok = db:exec(r.sql)
    return ok and ("no error, expected SQLSTATE " .. tostring(r.results[1])) or nil
  end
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
    return tostring(lines)
  end
  if r.sort then
    table.sort(lines)
  end
  for i = 1, math.max(#lines, #r.results) do
    if not std.same(lines[i] or "", r.results[i] or "") then
      return ("row %d is %s, expected %s"):format(i, tostring(lines[i]), tostring(r.results[i]))
    end
  end
  return nil
end

local files = {}
local p = assert(io.popen("ls spec/standard/*.test 2>/dev/null"))
for path in p:lines() do
  files[#files + 1] = path
end
p:close()

local list, by_id = std.features(FEATURES)
local tested = {} -- feature id -> { records, failures = { "where: why" } }

describe("the SQL standard", function()
  it("lists each feature once, with a known status", function()
    local bad, seen = {}, {}
    for _, e in ipairs(list) do
      if seen[e.id] then
        bad[#bad + 1] = ("%s:%d: %s again"):format(FEATURES, e.line, e.id)
      end
      seen[e.id] = true
      if not std.STATUSES[e.status] then
        bad[#bad + 1] = ("%s:%d: status %q"):format(FEATURES, e.line, e.status)
      end
      if e.status ~= "yes" and e.note == "" then
        bad[#bad + 1] = ("%s:%d: %s is %s without a note"):format(FEATURES, e.line, e.id, e.status)
      end
    end
    assert.are.same({}, bad)
  end)

  it("marks a feature yes exactly when each of its subfeatures is", function()
    local all_yes = {} -- parent id -> whether every subfeature is yes
    for _, e in ipairs(list) do
      local parent = e.id:match("^(.-)%-%d+$")
      if parent then
        all_yes[parent] = all_yes[parent] ~= false and e.status == "yes"
      end
    end
    local bad = {}
    for _, e in ipairs(list) do
      if all_yes[e.id] ~= nil and (e.status == "yes") ~= all_yes[e.id] then
        bad[#bad + 1] = ("%s is %s, its subfeatures %s"):format(
          e.id,
          e.status,
          all_yes[e.id] and "all yes" or "not all yes"
        )
      end
    end
    assert.are.same({}, bad)
  end)

  for _, path in ipairs(files) do
    it(path:match("^spec/standard/(.+)%.test$"), function()
      local f = assert(io.open(path, "rb"))
      local records = sqltest.parse(f:read("*a"))
      f:close()
      local bad = {}
      for _, block in ipairs(std.blocks(records, path)) do
        local e = by_id[block.feature]
        local t = tested[block.feature] or { records = 0, failures = {} }
        tested[block.feature] = t
        if not e then
          bad[#bad + 1] = ("%s:%d: no feature %s in %s"):format(
            path,
            block.records[1].line,
            block.feature,
            FEATURES
          )
        elseif e.status == "host" or e.status == "network" then
          bad[#bad + 1] = ("%s:%d: %s is %s: it has no records"):format(
            path,
            block.records[1].line,
            e.id,
            e.status
          )
        end
        local db = assert(flatql.open(":memory:", {
          clock = function()
            return 1700000000123
          end,
        }))
        for _, r in ipairs(block.records) do
          if r.onlyif then
            bad[#bad + 1] = ("%s:%d: onlyif in a standard test"):format(path, r.line)
          end
          t.records = t.records + 1
          local why = run(db, r)
          if why then
            t.failures[#t.failures + 1] = ("%s:%d: %s"):format(path, r.line, why)
          end
        end
        db:close()
      end
      for id, t in pairs(tested) do
        local e = by_id[id]
        if e and e.status == "yes" then
          for _, why in ipairs(t.failures) do
            if why:find(path, 1, true) == 1 then
              bad[#bad + 1] = why .. " (" .. id .. " is yes)"
            end
          end
        end
      end
      assert.are.same({}, bad)
    end)
  end

  it("has a failing record for each feature not marked yes, records for each yes", function()
    local bad, parents = {}, {}
    for _, e in ipairs(list) do
      parents[e.id:match("^(.-)%-%d+$") or ""] = true
    end
    for _, e in ipairs(list) do
      local t = tested[e.id]
      -- A feature with subfeatures is tested by theirs.
      if e.status == "yes" and not t and not parents[e.id] then
        bad[#bad + 1] = e.id .. " is yes and has no records"
      elseif (e.status == "partial" or e.status == "no") and t and #t.failures == 0 then
        bad[#bad + 1] = ("%s is %s and passes its %d records: mark it yes"):format(
          e.id,
          e.status,
          t.records
        )
      end
    end
    assert.are.same({}, bad)
  end)
end)
