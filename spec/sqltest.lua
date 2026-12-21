-- The SQL test files (spec/sql/*.test): a simplified sqllogictest. Records are separated
-- by blank lines; lines starting with # are comments.
--
--   statement ok          the SQL must run
--   statement error       it must fail; after ----, SQLite's message
--   query [rowsort]       after ----, the rows as SQLite's `.mode quote` prints them
--                         ('text', 1, 1.0, x'00', NULL), sorted when rowsort
--
-- A record after `onlyif flatql` is flatql's alone (where it differs from SQLite on
-- purpose) and its results are written by hand; one after `skipif flatql` is SQLite's
-- alone (a comment before it says why flatql does not run it). `make golden` fills in
-- every other record's results by running the file through SQLite, in place. A `reset`
-- line before a record starts a new database (:memory:) for it and the records after.
--
-- spec/sql/sqlite/ has tests imported from SQLite's own (test/*.test, TCL), once.
--
-- spec/standard/*.test (the SQL standard's tests, spec/standard_spec.lua) have their
-- results from PostgreSQL instead, and two more lines: `feature E021-04` names the
-- standard's feature of the record and of those after it (each feature's records run on a
-- new database), `skipif postgresql` marks a record PostgreSQL cannot run, its results
-- written by hand, and `xfail flatql` one flatql is expected to fail (after a comment saying
-- what it lacks: spec/standardcheck.lua).
local M = {}

---The records of a test file: { kind, sort, sql, results = { lines }, onlyif, skipif,
---xfail, feature, reset, line }, and
---the file's lines that are not records' (comments), kept by position.
---@param text string
---@return table[]
function M.parse(text)
  local records = {}
  local lines = {}
  for line in (text:gsub("\r\n", "\n") .. "\n"):gmatch("(.-)\n") do
    lines[#lines + 1] = line
  end
  local i = 1
  local pending = {} -- comments and onlyif before a record
  while i <= #lines do
    local line = lines[i]
    if line == "" then
      if #pending > 0 and pending[#pending] ~= "" then
        pending[#pending + 1] = "" -- a comment block's blank line is kept
      end
      i = i + 1
    elseif
      line:match("^#")
      or line:match("^onlyif ")
      or line:match("^skipif ")
      or line:match("^xfail ")
      or line:match("^feature ")
      or line == "reset"
    then
      pending[#pending + 1] = line
      i = i + 1
    else
      local r = { line = i, head = line, pre = pending, results = {} }
      pending = {}
      for _, p in ipairs(r.pre) do
        local db = p:match("^onlyif (%S+)")
        if db then
          r.onlyif = db
        end
        r.skipif = r.skipif or p:match("^skipif (%S+)")
        r.xfail = r.xfail or p:match("^xfail (%S+)")
        r.reset = r.reset or p == "reset"
        r.feature = p:match("^feature (%S+)") or r.feature
      end
      local kind, rest = line:match("^(%S+)%s*(.-)%s*$")
      r.kind = kind == "query" and "query" or (rest == "ok" and "ok" or "error")
      if kind ~= "query" and kind ~= "statement" then
        error(("line %d: a record starts with statement or query, not %q"):format(i, line))
      end
      r.sort = rest == "rowsort"
      i = i + 1
      local sql = {}
      while i <= #lines and lines[i] ~= "" and lines[i] ~= "----" do
        sql[#sql + 1] = lines[i]
        i = i + 1
      end
      r.sql = table.concat(sql, "\n")
      if lines[i] == "----" then
        i = i + 1
        while i <= #lines and lines[i] ~= "" do
          r.results[#r.results + 1] = lines[i]
          i = i + 1
        end
      end
      records[#records + 1] = r
    end
  end
  records.trailing = pending
  return records
end

---A test file's text from its records.
---@param records table
---@return string
function M.format(records)
  local out = {}
  for _, r in ipairs(records) do
    for _, p in ipairs(r.pre) do
      out[#out + 1] = p
    end
    out[#out + 1] = r.head
    out[#out + 1] = r.sql
    if r.kind ~= "ok" then
      out[#out + 1] = "----"
      for _, l in ipairs(r.results) do
        out[#out + 1] = l
      end
    end
    out[#out + 1] = ""
  end
  for _, p in ipairs(records.trailing or {}) do
    out[#out + 1] = p
  end
  while out[#out] == "" do
    out[#out] = nil
  end
  return table.concat(out, "\n") .. "\n"
end

return M
