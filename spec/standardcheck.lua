-- The SQL standard's tests checked against spec/standard/features.tsv: what
-- spec/standard_spec.lua asserts and scripts/standard_report.lua prints (`make test`).
-- Nothing here writes features.tsv: a mismatch is reported, and the table is changed by
-- hand.
--
-- Each record has an expectation. A record runs on flatql and must give what the file says
-- (PostgreSQL's results; of an error the class of its SQLSTATE, the first two characters: the
-- rest is often a product's own), unless an `xfail flatql` line marks it, after a comment saying
-- what flatql lacks: then it must fail (it passing means the feature is done: remove the
-- line, update the table). The table's status agrees with the marks:
--
--   yes            no record marked xfail (and records, or subfeatures that have them)
--   partial, no    at least one record marked xfail; the others pass. Without records (its
--                  own or its subfeatures'), its note says `no records: ` and why
--   host, network  no records
local flatql = require("flatql")
local sqltest = require("spec.sqltest")
local std = require("spec.standardtest")
local T = require("flatql.types")

local M = {}

M.FEATURES = "spec/standard/features.tsv"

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
---@param db flatql.Database
---@param r table a record
---@return string?
function M.run(db, r)
  if r.kind == "ok" then
    local ok, err = db:exec(r.sql)
    return not ok and tostring(err) or nil
  elseif r.kind == "error" then
    local ok, err = db:exec(r.sql)
    local want = r.results[1] or ""
    if ok then
      return "no error, expected SQLSTATE " .. want
    end
    local state = assert(err).sqlstate
    if want ~= "" and state:sub(1, 2) ~= want:sub(1, 2) then
      return ("SQLSTATE %s, expected %s: %s"):format(state, want, tostring(err))
    end
    return nil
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

---The test files, in order.
---@return string[]
function M.files()
  local files = {}
  local p = assert(io.popen("ls spec/standard/*.test 2>/dev/null"))
  for path in p:lines() do
    files[#files + 1] = path
  end
  p:close()
  return files
end

-- Whether the lines before a record have a comment (the reason of its xfail).
local function commented(r)
  for _, p in ipairs(r.pre) do
    if p:match("^#") then
      return true
    end
  end
  return false
end

---Run one file's records: by feature id, { records, xfails, failures = { where: why },
---xpasses = { where }, xfailed = { where: why } }, added to tested; and the file's own
---problems ("where: what").
---@param path string
---@param by_id table<string, table> the table's features
---@param tested table feature id -> what its records gave (filled)
---@return string[] problems
function M.run_file(path, by_id, tested)
  local f = assert(io.open(path, "rb"))
  local records = sqltest.parse(f:read("*a"))
  f:close()
  local bad = {}
  for _, block in ipairs(std.blocks(records, path)) do
    local id = block.feature
    local e = by_id[id]
    local t = tested[id] or { records = 0, xfails = 0, failures = {}, xpasses = {}, xfailed = {} }
    tested[id] = t
    local first = ("%s:%d"):format(path, block.records[1].line)
    if not e then
      bad[#bad + 1] = ("%s: no feature %s in %s"):format(first, id, M.FEATURES)
    elseif e.status == "host" or e.status == "network" then
      bad[#bad + 1] = ("%s: %s is %s: it has no records"):format(first, id, e.status)
    end
    local status = e and e.status or "?"
    local db = assert(flatql.open(":memory:", {
      clock = function()
        return 1700000000123
      end,
    }))
    for _, r in ipairs(block.records) do
      local where = ("%s:%d"):format(path, r.line)
      if r.onlyif then
        bad[#bad + 1] = where .. ": onlyif in a standard test"
      end
      if r.xfail and r.xfail ~= "flatql" then
        bad[#bad + 1] = ("%s: xfail %s: only xfail flatql"):format(where, r.xfail)
      elseif r.xfail and not commented(r) then
        bad[#bad + 1] = where .. ": xfail without a comment saying what flatql lacks"
      end
      t.records = t.records + 1
      local why = M.run(db, r)
      if r.xfail then
        t.xfails = t.xfails + 1
        if why then
          t.xfailed[#t.xfailed + 1] = where .. ": " .. why
        else
          t.xpasses[#t.xpasses + 1] = where
          bad[#bad + 1] = (
            "%s: passes, but is marked xfail (%s is %s): remove the mark,"
            .. " and update %s by hand"
          ):format(where, id, status, M.FEATURES)
        end
      elseif why then
        t.failures[#t.failures + 1] = where .. ": " .. why
        bad[#bad + 1] = ("%s: %s (%s is %s)"):format(where, why, id, status)
      end
    end
    db:close()
  end
  return bad
end

---What of the table itself is wrong: each feature once, a known status, a note when not
---yes, a parent yes exactly when its subfeatures are.
---@param list table[]
---@return string[] problems
function M.table_problems(list)
  local bad, seen, all_yes = {}, {}, {}
  for _, e in ipairs(list) do
    if seen[e.id] then
      bad[#bad + 1] = ("%s:%d: %s again"):format(M.FEATURES, e.line, e.id)
    end
    seen[e.id] = true
    if not std.STATUSES[e.status] then
      bad[#bad + 1] = ("%s:%d: status %q"):format(M.FEATURES, e.line, e.status)
    end
    if e.status ~= "yes" and e.note == "" then
      bad[#bad + 1] = ("%s:%d: %s is %s without a note"):format(M.FEATURES, e.line, e.id, e.status)
    end
    local parent = e.id:match("^(.-)%-%d+$")
    if parent then
      all_yes[parent] = all_yes[parent] ~= false and e.status == "yes"
    end
  end
  for _, e in ipairs(list) do
    if all_yes[e.id] ~= nil and (e.status == "yes") ~= all_yes[e.id] then
      bad[#bad + 1] = ("%s is %s, its subfeatures %s"):format(
        e.id,
        e.status,
        all_yes[e.id] and "all yes" or "not all yes"
      )
    end
  end
  return bad
end

---Why a feature has no records: what its note says after `no records: `, or nil.
---@param e table a feature
---@return string?
function M.no_records(e)
  return e.note:match("no records: (.+)$")
end

---The ids of the features that have subfeatures.
---@param list table[]
---@return table<string, true>
function M.parents(list)
  local parents = {}
  for _, e in ipairs(list) do
    parents[e.id:match("^(.-)%-%d+$") or ""] = true
  end
  return parents
end

---Where the table's statuses and the records' marks disagree (after every file ran): a
---yes feature with xfail records or no records, a partial or no one whose records have
---no xfail, or that has no records and no reason for it in its note (or has both).
---@param list table[]
---@param tested table
---@return string[] problems
function M.status_problems(list, tested)
  local bad, parents = {}, M.parents(list)
  for _, e in ipairs(list) do
    local t = tested[e.id]
    if e.status == "yes" then
      if t and t.xfails > 0 then
        bad[#bad + 1] = ("%s is yes and has %d records marked xfail"):format(e.id, t.xfails)
      elseif not t and not parents[e.id] then
        bad[#bad + 1] = e.id .. " is yes and has no records" -- through subfeatures' only
      end
    elseif e.status == "partial" or e.status == "no" then
      if t and t.xfails == 0 then
        bad[#bad + 1] = (
          "%s is %s and none of its %d records is marked xfail: mark the"
          .. " failing ones, or mark it yes in %s by hand"
        ):format(e.id, e.status, t.records, M.FEATURES)
      end
      if t and M.no_records(e) then
        bad[#bad + 1] = ("%s has %d records and a note with `no records:`"):format(e.id, t.records)
      elseif not t and not parents[e.id] and not M.no_records(e) then
        bad[#bad + 1] = (
          "%s is %s and has no records: write some, or say why not in its note"
          .. " (`no records: ...`)"
        ):format(e.id, e.status)
      end
    end
  end
  return bad
end

---Everything: the table, each file's records, the statuses against the marks.
---@return table { list, by_id, tested, files = { path -> problems }, table, status }
function M.check()
  local list, by_id = std.features(M.FEATURES)
  local tested = {}
  local files = {}
  for _, path in ipairs(M.files()) do
    files[#files + 1] = { path = path, problems = M.run_file(path, by_id, tested) }
  end
  return {
    list = list,
    by_id = by_id,
    tested = tested,
    files = files,
    table = M.table_problems(list),
    status = M.status_problems(list, tested),
  }
end

return M
