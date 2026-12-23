-- `make slt`: sqllogictest's test files (deps/slt/test/, make deps-slt) run on flatql, as
-- the "sqlite" database of their skipif / onlyif lines. A report, not a test: it prints how
-- many records passed, failed and were skipped (a statement or query flatql refuses as
-- UNSUPPORTED, e.g. a join before phase 2), by directory, and writes the first failures
-- of each file to deps/slt/report.txt. LuaJIT only.
--   deps/lua/jit/bin/luajit scripts/slt.lua [file or directory under deps/slt/test ...]
package.path = "./?.lua;./lua/?.lua;./lua/?/init.lua;" .. package.path
local tools = require("scripts.tools")
local md5 = require("scripts.md5")
local flatql = require("flatql")
local E = require("flatql.error")
local T = require("flatql.types")
local parser = require("flatql.parser")
local executor = require("flatql.executor")

local ROOT = "deps/slt/test"
local MAX_REPORTED = 3 -- failures written per file

-- Statements where flatql differs from SQLite on purpose, counted as skipped (so the
-- records after them in their file are tainted, not failed): file:line, and why.
local DELIBERATE = {
  -- 1<<63 is beyond flatql's integers (+-(2^53-1), doc/sql.md): a decimal, which a column
  -- declared INTEGER refuses (MISMATCH); the file then tests sum()'s overflow at 2^63.
  ["evidence/slt_lang_aggfunc.test:470"] = true,
  ["evidence/slt_lang_aggfunc.test:473"] = true,
  -- A view of one table's columns can be changed, as in the standard; SQLite refuses it.
  ["evidence/slt_lang_createview.test:69"] = true,
  ["evidence/slt_lang_createview.test:80"] = true,
  ["evidence/slt_lang_createview.test:90"] = true,
  ["evidence/slt_lang_createview.test:102"] = true,
  -- A column assigned twice in one SET: an error (9075-2 14.15 SR 8, PostgreSQL).
  ["evidence/slt_lang_update.test:88"] = true,
  -- 'insert or replace' is too long for its VARCHAR(16) column; SQLite checks no lengths.
  ["evidence/slt_lang_replace.test:38"] = true,
  ["evidence/slt_lang_replace.test:58"] = true,
}

-- Errors flatql gives on purpose where SQLite has none, wherever they are, counted the same.
local function deliberate_error(e)
  return e.message == "division by zero" -- SQLite's is NULL
    -- DROP VIEW is RESTRICT, as in the standard: SQLite leaves the views over it broken.
    or e.message:find("^cannot drop view .* because other objects depend on it$") ~= nil
end

local targets = {}
for i = 1, #arg do
  if arg[i] ~= "" then
    targets[#targets + 1] = arg[i]
  end
end
if #targets == 0 then
  targets = { ROOT }
end
local files = {}
for _, t in ipairs(targets) do
  local p = assert(io.popen("find " .. tools.q(t) .. " -name '*.test' | sort"))
  for path in p:lines() do
    files[#files + 1] = path
  end
  p:close()
end
if #files == 0 then
  io.stderr:write("slt: no .test files (run make deps-slt first)\n")
  os.exit(1)
end

-- A value as sqllogictest's SQLite driver prints it for its column type (slt_sqlite.c).
local function show(v, ty)
  if v == T.NULL then
    return "NULL"
  elseif ty == "I" then
    return ("%d"):format(T.intvalue(v))
  elseif ty == "R" then
    return ("%.3f"):format(T.realvalue(v))
  end
  local s = T.is_blob(v) and v.s or T.totext(v) --[[@as string]]
  if s == "" then
    return "(empty)"
  end
  return (s:gsub("[^\32-\126]", "@"))
end

local function run_sql(db, sql)
  return E.pcall(function()
    local last
    for _, s in ipairs(parser.parse(sql)) do
      last = executor.run(db, s, function()
        return T.NULL
      end)
    end
    return last
  end)
end

local function row_less(a, b)
  for i = 1, #a do
    if a[i] ~= b[i] then
      return a[i] < b[i]
    end
  end
  return false
end

local report = assert(io.open("deps/slt/report.txt", "wb"))
local groups, order = {}, {}
local total = { pass = 0, fail = 0, skip = 0, tainted = 0 }
local started = os.clock()

for _, path in ipairs(files) do
  local rel = path:sub(#ROOT + 2)
  local group = rel:match("^([^/]+)/") or rel:gsub("%d*%.test$", "")
  local g = groups[group]
  if not g then
    g = { pass = 0, fail = 0, skip = 0, tainted = 0, files = 0 }
    groups[group] = g
    order[#order + 1] = group
  end
  g.files = g.files + 1
  local f = assert(io.open(path, "rb"))
  local lines = {}
  for l in f:read("*a"):gsub("\r", ""):gmatch("([^\n]*)\n?") do
    lines[#lines + 1] = l
  end
  f:close()
  local db = assert(flatql.open(":memory:"))
  local threshold, reported = 0, 0
  local skipped_statement = false -- after one, the file's state is not SQLite's any more
  local function count(kind, line, what)
    if kind == "fail" and skipped_statement then
      kind = "tainted"
    end
    g[kind] = g[kind] + 1
    total[kind] = total[kind] + 1
    if kind == "fail" and reported < MAX_REPORTED then
      reported = reported + 1
      report:write(path, ":", line, ": ", what, "\n\n")
    end
  end
  local i, n = 1, #lines
  while i <= n do
    local line = lines[i]
    if line == "" or line:match("^#") then
      i = i + 1
    else
      local skip = false
      while line:match("^skipif ") or line:match("^onlyif ") do
        local cond, dbname = line:match("^(%S+) (%S+)")
        if (cond == "skipif") == (dbname == "sqlite") then
          skip = true
        end
        i = i + 1
        line = lines[i] or ""
      end
      local start = i
      i = i + 1
      local sql = {}
      while i <= n and lines[i] ~= "" and lines[i] ~= "----" do
        sql[#sql + 1] = lines[i]
        i = i + 1
      end
      local expected = {}
      if lines[i] == "----" then
        i = i + 1
        while i <= n and lines[i] ~= "" do
          expected[#expected + 1] = lines[i]
          i = i + 1
        end
      end
      local text = table.concat(sql, "\n")
      local head = line:match("^(%S+)")
      if head == "halt" then
        if not skip then
          break
        end
      elseif head == "hash-threshold" then
        threshold = tonumber(line:match("(%d+)")) or 0
      elseif skip then -- luacheck: ignore 542
      elseif head == "statement" then
        local ok, res = run_sql(db, text)
        local want_ok = line:match("^statement ok") ~= nil
        local deliberate = DELIBERATE[rel .. ":" .. start]
        if ok == want_ok then
          count("pass")
        elseif deliberate or not ok and (E.is(res, "UNSUPPORTED") or deliberate_error(res)) then
          count("skip")
          skipped_statement = skipped_statement or want_ok
        else
          count("fail", start, text .. "\n  " .. (ok and "no error" or tostring(res)))
        end
      elseif head == "query" then
        local types, mode = line:match("^query (%S+)%s*(%S*)")
        local ok, res = run_sql(db, text)
        if not ok then
          if E.is(res, "UNSUPPORTED") or deliberate_error(res) then
            count("skip")
          else
            count("fail", start, text .. "\n  " .. tostring(res))
          end
        else
          local rows = {}
          for r, vals in ipairs(res.rows or {}) do
            local row = {}
            for c = 1, #types do
              row[c] = show(vals[c] == nil and T.NULL or vals[c], types:sub(c, c))
            end
            rows[r] = row
          end
          local values = {}
          if mode == "rowsort" then
            table.sort(rows, row_less)
          end
          for _, row in ipairs(rows) do
            for _, v in ipairs(row) do
              values[#values + 1] = v
            end
          end
          if mode == "valuesort" then
            table.sort(values)
          end
          local nh, hash = (expected[1] or ""):match("^(%d+) values hashing to (%x+)$")
          local same
          if nh then
            same = tonumber(nh) == #values
              and md5.hex(#values > 0 and table.concat(values, "\n") .. "\n" or "") == hash
          else
            same = #values == #expected
            for k = 1, #values do
              same = same and values[k] == expected[k]
            end
          end
          if same then
            count("pass")
          else
            local got = table.concat(values, " ", 1, math.min(#values, 12))
            count(
              "fail",
              start,
              text
                .. "\n  got: "
                .. got
                .. "\n  expected: "
                .. table.concat(expected, " ", 1, math.min(#expected, 12))
            )
          end
        end
      end
      local _ = threshold
    end
  end
  db:close()
end
report:close()

-- tainted: failed after a statement of the file was skipped (its tables are not SQLite's).
local FMT = "%-12s %6s %9s %9s %9s %9s\n"
io.stdout:write(FMT:format("", "files", "passed", "failed", "skipped", "tainted"))
for _, name in ipairs(order) do
  local g = groups[name]
  io.stdout:write(FMT:format(name, g.files, g.pass, g.fail, g.skip, g.tainted))
end
io.stdout:write(FMT:format("total", #files, total.pass, total.fail, total.skip, total.tainted))
io.stdout:write(("%.0f s; failures: deps/slt/report.txt\n"):format(os.clock() - started))
