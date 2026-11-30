-- measure(name, fn, opts): time and allocation of one benchmark case, run inside a busted
-- `it` (bench/*_bench.lua). busted finds, filters (--tags) and runs the cases; the timing
-- is ours: os.clock (CPU time), the median of several samples, each sample repeating fn
-- until it lasts long enough to be above the clock's resolution.
local report = require("bench.report")

local M = {}

---@class flatql.bench.Opts
---@field samples integer? timed samples (default 11; the median is kept)
---@field warmup integer? untimed samples first (default 2)
---@field min_time number? seconds a sample lasts at least (default 0.02)

---@param name string the case's name in the report and the baseline
---@param fn fun(): any? one operation (what it returns is ignored)
---@param opts flatql.bench.Opts?
---@return { name: string, ns: number, kb: number, samples: integer, ops: integer }
function M.measure(name, fn, opts)
  opts = opts or {}
  local samples, warmup, min_time = opts.samples or 11, opts.warmup or 2, opts.min_time or 0.02

  -- How many calls make a sample last min_time.
  local ops = 1
  while true do
    local t0 = os.clock()
    for _ = 1, ops do
      fn()
    end
    if os.clock() - t0 >= min_time or ops >= 2 ^ 30 then
      break
    end
    ops = ops * 2
  end

  local times = {}
  for s = 1, warmup + samples do
    collectgarbage("collect")
    local t0 = os.clock()
    for _ = 1, ops do
      fn()
    end
    local dt = os.clock() - t0
    if s > warmup then
      times[#times + 1] = dt / ops
    end
  end
  table.sort(times)

  -- Allocation of one call, with the collector stopped so that nothing is freed meanwhile.
  collectgarbage("collect")
  collectgarbage("stop")
  local before = collectgarbage("count")
  fn()
  local kb = collectgarbage("count") - before
  collectgarbage("restart")

  local r = {
    name = name,
    ns = times[math.floor((#times + 1) / 2)] * 1e9,
    kb = math.max(kb, 0),
    samples = samples,
    ops = ops,
  }
  report.add(r)
  return r
end

return M
