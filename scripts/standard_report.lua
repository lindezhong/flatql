-- The SQL standard's report, after the specs (`make test`): flatql's features by status,
-- which have records, where the records and spec/standard/features.tsv disagree (also a
-- failure of spec/standard_spec.lua), and how many features have no records for a reason
-- their notes give (no test can see their status change). STANDARD_REPORT=1 adds each
-- feature's records marked xfail and why they fail, and those reasons. It reads, never
-- writes: the table is changed by hand.
--   deps/lua/jit/bin/luajit scripts/standard_report.lua
package.path = "lua/?.lua;lua/?/init.lua;./?.lua;" .. package.path
local check = require("spec.standardcheck")

local full = os.getenv("STANDARD_REPORT") == "1"
local r = check.check()
local out = {}
local function say(fmt, ...)
  out[#out + 1] = fmt:format(...)
end

local order = { "yes", "partial", "no", "host", "network" }
local count, with = {}, {}
local records, xfails = 0, 0
for _, e in ipairs(r.list) do
  count[e.status] = (count[e.status] or 0) + 1
  local t = r.tested[e.id]
  if t then
    with[e.status] = (with[e.status] or 0) + 1
    records, xfails = records + t.records, xfails + t.xfails
  end
end
local parts = {}
for _, s in ipairs(order) do
  parts[#parts + 1] = ("%d %s"):format(count[s] or 0, s)
end
say("standard: %s (%d features)", table.concat(parts, ", "), #r.list)
say(
  "  records: %d, %d marked xfail; features with records: %d yes, %d partial, %d no",
  records,
  xfails,
  with.yes or 0,
  with.partial or 0,
  with.no or 0
)

local problems = {}
for _, p in ipairs(r.table) do
  problems[#problems + 1] = p
end
for _, f in ipairs(r.files) do
  for _, p in ipairs(f.problems) do
    problems[#problems + 1] = p
  end
end
for _, p in ipairs(r.status) do
  problems[#problems + 1] = p
end
if #problems == 0 then
  say("  the records agree with %s", check.FEATURES)
else
  say("  %d disagreements with %s (change it by hand, or the code):", #problems, check.FEATURES)
  for _, p in ipairs(problems) do
    say("    %s", p)
  end
end

-- Features with no records, for the reason in their notes (without one: a disagreement).
local exempt = {}
for _, e in ipairs(r.list) do
  if not r.tested[e.id] and check.no_records(e) then
    exempt[#exempt + 1] = e
  end
end
say(
  "  without records, for the reason in their notes: %d%s",
  #exempt,
  full and "" or " (STANDARD_REPORT=1 lists them)"
)

if full then
  for _, e in ipairs(exempt) do
    say("    %s [%s] %s", e.id, e.status, check.no_records(e))
  end
  say("  records marked xfail, by feature:")
  for _, e in ipairs(r.list) do
    local t = r.tested[e.id]
    if t and #t.xfailed > 0 then
      say("    %s [%s] %s", e.id, e.status, e.note)
      for _, why in ipairs(t.xfailed) do
        say("      %s", why)
      end
    end
  end
end
print(table.concat(out, "\n"))
