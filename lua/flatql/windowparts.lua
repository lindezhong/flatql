-- Window functions of rows that work_mem has no room for (ARCHITECTURE.md#temporary-files): what
-- window.compute does, one partition at a time. The rows are sorted in a temporary file by a
-- window's PARTITION BY and ORDER BY (spill.sorter), from the last window to the first, as there. A
-- partition with room is given to window.partition; one without goes through stages that keep a few
-- of its rows, or have them in a file, when its functions can be computed so (PostgreSQL has a
-- partition in a tuplestore, nodeWindowAgg.c): row_number, rank, dense_rank, percent_rank,
-- cume_dist, ntile; first_value, last_value and the built-in aggregates over a frame that begins
-- with the partition; those over a ROWS frame of a bounded length; lag and lead with a constant
-- offset. Others have it in memory.
--
-- A record is a row's columns (1 to width), its functions' values, then for the window at hand the
-- PARTITION BY and ORDER BY values, and its place in what is kept of a partition.
local realm = require("flatql.realm")
local spill = require("flatql.spill")
local T = require("flatql.types")
local window = require("flatql.window")

local NULL = T.NULL

local M = {}

-- The longest lag, lead and frame whose rows are kept, the rows a hold has without a sorter, and
-- those that slide at a time, at least.
local FAR, FEW, SLIDE = 1000, 200, 500

-- How far before and after a row its ROWS frame can reach; nil when that has no bound (or its peers
-- are left out).
local function reach(w)
  local f = w.frame
  local a, b = f.start.kind, f.finish.kind
  if f.type ~= "rows" or a == "unbounded" or b == "unbounded" then
    return nil
  elseif f.exclude == "ties" or f.exclude == "group" then
    return nil
  end
  local off, before, after = w.offsets(), 0, 0
  for which, kind in pairs({ start = a, finish = b }) do
    if kind == "preceding" then
      before = math.max(before, off[which])
    elseif kind == "following" then
      after = math.max(after, off[which])
    end
  end
  if before > FAR or after > FAR then
    return nil
  end
  return before, after
end

-- Which stage gives a function its value: "slide" (from the rows of its frame), "row" (from those
-- before), "peers" (after the row's last peer), "partition" (after its last row) or "lead"; nil
-- when none can. rec: the partition's first row.
local function stage_of(fn, w, rec)
  local name, f = fn.name, w.frame
  local framed = not name or window.BUILTIN[name].framed
  if w.match or fn.nested or fn.measure then
    return nil
  elseif framed and reach(w) then
    return "slide"
  elseif fn.ignore_nulls or fn.from_last then
    return nil
  elseif name == "lag" or name == "lead" then
    local d = 1 ---@type number?
    if fn.args[2] then
      if not fn.const[2] then
        return nil
      end
      d = window.integer(fn.args[2](rec))
    end
    if d and math.abs(d) > FAR then
      return nil
    end
    return d and d * (name == "lead" and 1 or -1) > 0 and "lead" or "row"
  elseif name == "cume_dist" then
    return "peers"
  elseif not framed then
    return "row"
  end
  local last = f.finish.kind
  if f.start.kind ~= "unbounded" or f.exclude and f.exclude ~= "no others" then
    return nil
  elseif last ~= "unbounded" and last ~= "current" or name == "nth_value" then
    return nil
  elseif name == "first_value" then
    return "row"
  elseif fn.d and not fn.d.trusted then
    return nil
  end
  return last == "unbounded" and "partition" or f.type == "rows" and "row" or "peers"
end

---What computes the window functions fns for rows it is given one at a time, or nil when no file
---can be made or it does not take the first row.
---@param o table { mem, fns, width = the rows' columns, order_compare, give(row, values): boolean?
---  (given each row, in the order of window.compute; true: enough) }
---@param row table the first row (which is not added)
---@return { add: fun(row: table), finish: fun() }?
function M.new(o, row)
  local mem, fns, width = o.mem, o.fns, o.width
  local windows, of = window.grouped(fns)
  local base = width + #fns -- the window's values come after it
  local wide = 0
  for _, w in ipairs(windows) do
    wide = math.max(wide, #w.partition.fs + #w.order.fs)
  end
  local n = base + wide + 1
  local sorters, pcmps, ocmps = {}, {}, {}
  local stopped = false

  for wi, w in ipairs(windows) do
    local terms, at = {}, {}
    local np = #w.partition.terms
    for i = 1, np + #w.order.terms do
      terms[i], at[i] = w.partition.terms[i] or w.order.terms[i - np], base + i
    end
    local function part(from, to)
      local some, places = {}, {}
      for i = from, to do
        some[#some + 1], places[#places + 1] = terms[i], at[i]
      end
      return o.order_compare(some, places)
    end
    sorters[wi] = function()
      return spill.sorter(mem, n, o.order_compare(terms, at))
    end
    pcmps[wi], ocmps[wi] = part(1, np), part(np + 1, #terms)
  end

  -- A record to a window's sorter.
  local function put(wi, sorter, rec)
    local w = windows[wi]
    local np = #w.partition.fs
    for i = 1, wide do
      local f = w.partition.fs[i] or w.order.fs[i - np]
      rec[base + i] = f and f(rec)
    end
    rec[n] = nil
    sorter.add(rec)
  end
  -- The window's values of a record, as another record that is compared with it.
  local function key_of(rec)
    local key = {}
    for i = base + 1, base + wide do
      key[i] = rec[i]
    end
    return key
  end

  -- Records kept until there are all: add(rec), then each(fn) in their order.
  local function hold()
    local list, m, sorter = {}, 0, nil
    local function to_sorter(rec, place) ---@cast sorter table
      rec[n] = place
      sorter.add(rec)
    end
    return {
      add = function(rec)
        m = m + 1
        if sorter then
          return to_sorter(rec, m)
        end
        list[m] = rec
        if m == FEW then
          sorter = spill.sorter(mem, n, function(a, b)
            return a[n] - b[n]
          end)
          for i = 1, m do
            to_sorter(list[i], i)
          end
          list = {}
        end
      end,
      each = function(fn)
        if sorter then
          for rec in sorter.rows() do
            fn(rec)
            if stopped then
              break
            end
          end
          sorter = nil
        else
          for i = 1, m do
            fn(list[i])
            list[i] = nil
          end
        end
        m = 0
      end,
    }
  end

  -- An aggregate's steps over a partition (window.lua's of a frame that grows).
  local function stepper(fn)
    local d, ctx = fn.d, fn.ctx
    local step = window.stepper(fn)
    local st = realm.init(d, ctx)
    return function(rec)
      st = step(st, rec)
    end, function()
      return (realm.final(d, ctx, st))
    end
  end

  -- What window.partition computes of the functions ks for records that are together in memory.
  local function small(wi, ks, list, state)
    local w, order, out = windows[wi], {}, {}
    local np = #w.partition.fs
    for _, rec in ipairs(list) do
      local vals = {}
      for j = 1, #w.order.fs do
        vals[j] = rec[base + np + j]
      end
      order[rec], out[rec] = vals, {}
    end
    window.partition(w, ks, fns, list, order, o.order_compare, state, out)
    return out
  end

  -- What takes a partition's records one at a time (add, finish) and gives them on to sink. stages:
  -- each function's, by its number. count: one needs the number of the partition's rows.
  local function streamed(wi, stages, sink, count)
    local ocmp = ocmps[wi]
    local by = { slide = {}, row = {}, peers = {}, partition = {}, lead = {} }
    for k, name in pairs(stages) do
      table.insert(by[name], k)
    end
    local total -- the partition's rows, once the partition's stage has them

    -- lead: a record waits for the one as far after it as the farthest needs.
    local lead = { add = sink, finish = function() end }
    if #by.lead > 0 then
      local queue, from, m, far, dist = {}, 1, 0, 0, {}
      local function release()
        local rec = queue[from]
        for _, k in ipairs(by.lead) do
          if from + dist[k] > m then
            local default = fns[k].args[3]
            rec[width + k] = NULL
            if default then
              rec[width + k] = default(rec)
            end
          end
        end
        queue[from] = nil
        from = from + 1
        sink(rec)
      end
      lead.add = function(rec)
        m = m + 1
        queue[m] = rec
        for _, k in ipairs(by.lead) do
          local args = fns[k].args
          if m == 1 then
            dist[k] = math.abs(args[2] and window.integer(args[2](rec)) or 1)
            far = math.max(far, dist[k])
          end
          local to = queue[m - dist[k]]
          if to then
            to[width + k] = args[1](rec)
          end
        end
        if m - far >= from then
          release()
        end
      end
      lead.finish = function()
        while from <= m and not stopped do
          release()
        end
      end
    end

    -- row: what a record has from those before it, and from the partition's length.
    local rows
    do
      local m, start, dense, key = 0, 0, 0, nil
      local first, back, tiles = nil, {}, {}
      local aggs, far = {}, 0
      for _, k in ipairs(by.row) do
        if fns[k].d then
          local step, final = stepper(fns[k])
          aggs[k] = { step = step, final = final }
        elseif fns[k].name == "lag" or fns[k].name == "lead" then
          far = FAR
        end
      end
      local value = {
        row_number = function()
          return m
        end,
        rank = function()
          return start
        end,
        dense_rank = function()
          return dense
        end,
        percent_rank = function()
          return T.real(total > 1 and (start - 1) / (total - 1) or 0)
        end,
        ntile = function(k, fn)
          tiles[k] = tiles[k] or window.tiles(fn.args[1](first))
          return window.tile(tiles[k], m, total)
        end,
        first_value = function(_, fn)
          return fn.args[1](first)
        end,
        last_value = function(_, fn, rec)
          return fn.args[1](rec)
        end,
        lag = function(_, fn, rec)
          local args = fn.args
          local d = 1 ---@type number?
          if args[2] then
            d = window.integer(args[2](rec))
          end
          local other = d and back[m - math.abs(d)]
          if other then
            return args[1](other)
          elseif args[3] then
            return args[3](rec)
          end
          return NULL
        end,
      }
      value.lead = value.lag
      rows = {
        add = function(rec)
          m = m + 1
          if not key or ocmp(key, rec) ~= 0 then
            key, start, dense = key_of(rec), m, dense + 1
          end
          first = first or rec
          if far > 0 then
            back[m], back[m - far - 1] = rec, nil
          end
          for _, k in ipairs(by.row) do
            local agg = aggs[k]
            if agg then
              agg.step(rec)
              rec[width + k] = agg.final()
            else
              rec[width + k] = value[fns[k].name](k, fns[k], rec)
            end
          end
          lead.add(rec)
        end,
        finish = lead.finish,
      }
    end

    -- peers and partition: records wait for the last peer, or row, whose values are theirs too.
    local function waiting(ks, whole, next_stage)
      if #ks == 0 and not (whole and count) then
        return next_stage
      end
      local held, key, m, last = hold(), nil, 0, nil
      local steps, finals = {}, {}
      for _, k in ipairs(ks) do
        if fns[k].d then
          steps[#steps + 1], finals[k] = stepper(fns[k])
        end
      end
      local function flush()
        local vals = {}
        for _, k in ipairs(ks) do
          local fn = fns[k]
          if finals[k] then
            vals[k] = finals[k]()
          elseif fn.name == "last_value" then
            vals[k] = fn.args[1](last)
          elseif fn.name == "cume_dist" then
            vals[k] = T.real(m / total)
          end
        end
        if whole then
          total = m
        end
        held.each(function(rec)
          for k, v in pairs(vals) do
            rec[width + k] = v
          end
          next_stage.add(rec)
        end)
      end
      return {
        add = function(rec)
          if not whole and (not key or ocmp(key, rec) ~= 0) then
            if key then
              flush()
            end
            key = key_of(rec)
          end
          m, last = m + 1, rec
          for _, step in ipairs(steps) do
            step(rec)
          end
          held.add(rec)
        end,
        finish = function()
          flush()
          if not stopped then
            next_stage.finish()
          end
        end,
      }
    end
    local first = waiting(by.partition, true, waiting(by.peers, false, rows))
    if #by.slide == 0 then
      return first
    end

    -- slide: some rows at a time, with those before and after them that their frames can have.
    local before, after = reach(windows[wi])
    ---@cast before integer
    ---@cast after integer
    local size = before + after + math.max(SLIDE, 4 * (before + after))
    local list, m, done = {}, 0, 0 -- (done: of the list, given already)
    local state = {}
    local function some(upto)
      local out = small(wi, by.slide, list, state)
      for i = done + 1, upto do
        local rec = list[i]
        for _, k in ipairs(by.slide) do
          rec[width + k] = out[rec][k]
        end
        first.add(rec)
        if stopped then
          return
        end
      end
      local from = math.max(upto - before, 0)
      local rest = {}
      for i = from + 1, m do
        rest[#rest + 1] = list[i]
      end
      list, m, done = rest, #rest, upto - from
    end
    return {
      add = function(rec)
        m = m + 1
        list[m] = rec
        if m >= size then
          some(m - after)
        end
      end,
      finish = function()
        some(m)
        if not stopped then
          first.finish()
        end
      end,
    }
  end

  -- The stages of a window's functions for a partition with that first record; nil: in memory.
  local function stages_of(wi, rec)
    local stages, count = {}, false
    for _, k in ipairs(of[windows[wi]]) do
      local name = fns[k].name
      stages[k] = stage_of(fns[k], windows[wi], rec)
      if not stages[k] then
        return nil
      end
      count = count or name == "ntile" or name == "percent_rank" or name == "cume_dist"
    end
    return stages, count
  end

  -- The partitions of a window's sorted records, each computed and given to sink.
  local function run(wi, sorter, sink)
    local ks, pcmp, state = of[windows[wi]], pcmps[wi], {}
    local rows = sorter.rows()
    local rec = rows()
    while rec and not stopped do
      local key = key_of(rec)
      local list, bytes, stream = {}, 0, nil
      local tried = false
      repeat
        if stream then
          stream.add(rec)
        else
          list[#list + 1] = rec
          bytes = bytes + spill.size(rec, base)
          if not tried and bytes > mem.limit / 2 then
            tried = true
            local stages, count = stages_of(wi, list[1])
            stream = stages and streamed(wi, stages, sink, count)
            if stream then
              for i = 1, #list do
                stream.add(list[i])
              end
              list = {}
            end
          end
        end
        rec = rows()
      until stopped or not rec or pcmp(key, rec) ~= 0
      if stream then
        if not stopped then
          stream.finish()
        end
      else
        local out = small(wi, ks, list, state)
        for _, r in ipairs(list) do
          local vals = out[r]
          for _, k in ipairs(ks) do
            r[width + k] = vals[k]
          end
          sink(r)
          if stopped then
            break
          end
        end
      end
    end
  end

  local last = sorters[#windows]()
  if not last.ready(row, width) then
    return nil
  end
  return {
    add = function(rec)
      put(#windows, last, rec)
    end,
    finish = function()
      local sorter = last
      for wi = #windows, 1, -1 do
        local before = wi > 1 and sorters[wi - 1]() or nil
        local vals = {}
        run(wi, sorter, before and function(rec)
          put(wi - 1, before, rec)
        end or function(rec)
          for k = 1, #fns do
            vals[k] = rec[width + k]
          end
          stopped = o.give(rec, vals) or false
        end)
        sorter = before
      end
    end,
  }
end

return M
