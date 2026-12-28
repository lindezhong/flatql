-- Window functions (window.c): the values of f(...) OVER (window) for the rows of a query,
-- after WHERE, GROUP BY and HAVING. The planner compiles each call into a function of
-- this module's form (below); compute() sorts the rows by each window's PARTITION BY and
-- ORDER BY, finds every row's frame and computes the functions over it.
--
-- A window, as the planner gives it:
--   { partition = { fs, terms }, order = { fs, terms }, frame = { type = "rows" | "range"
--     | "groups", start, finish, exclude }, offsets = function giving the frame's offsets,
--     match? }
--   match (R020, rowpattern.lua M.window): the frame of a row is then what the row pattern matches
--   from it on, nothing without a match; compute() keeps those of a partition in w.reduced.
--   (fs: functions of a row; terms: order_compare's terms; a bound is { kind, x })
-- A function:
--   { window, name (built-in) or d (an aggregate) and ctx, args = { f... }, filter?,
--     nested? } or { window, measure }: the match's measure of that number
-- nested (T619): the arguments have nested window functions (planner.lua nested_window). They
-- read there the partition's rows and the places in it of the rows their markers name.
local M = {}

local E = require("flatql.error")
local T = require("flatql.types")
local realm = require("flatql.realm")
local sort = require("flatql.sort")

local NULL = T.NULL

-- The built-in window functions that are not aggregates (window.c sqlite3WindowFunctions),
-- by name: their numbers of arguments, and whether the frame decides their value (the
-- others ignore it, window.c sqlite3WindowUpdate).
M.BUILTIN = {
  row_number = { nargs = { [0] = true } },
  rank = { nargs = { [0] = true } },
  dense_rank = { nargs = { [0] = true } },
  percent_rank = { nargs = { [0] = true } },
  cume_dist = { nargs = { [0] = true } },
  ntile = { nargs = { [1] = true } },
  first_value = { nargs = { [1] = true }, framed = true },
  last_value = { nargs = { [1] = true }, framed = true },
  nth_value = { nargs = { [2] = true }, framed = true },
  lead = { nargs = { [1] = true, [2] = true, [3] = true } },
  lag = { nargs = { [1] = true, [2] = true, [3] = true } },
}

local function truth(v)
  local t = T.truth(v)
  return t == true
end

---A value as an integer the way OP_MustBeInt / OP_SeekRowid take it (numeric affinity, a
---REAL only when integral), or nil.
---@param v flatql.Value
---@return number?
local function as_int(v)
  local a = T.numeric_affinity(v)
  local t = T.typeof(a)
  if t == "integer" then
    return a --[[@as number]]
  elseif t == "boolean" then
    return a and 1 or 0
  elseif t == "decimal" or t == "decfloat" then
    return T.coerce(a, "INTEGER") --[[@as number?]]
  elseif t == "real" then
    local n = a.n
    if n == math.floor(n) and math.abs(n) <= 2 ^ 53 then
      return n
    end
  end
  return nil
end

local OFFSET_ERRORS = {
  start = {
    int = "frame starting offset must be a non-negative integer",
    num = "frame starting offset must be a non-negative number",
  },
  finish = {
    int = "frame ending offset must be a non-negative integer",
    num = "frame ending offset must be a non-negative number",
  },
}

M.integer = as_int

---A frame offset's value, checked as window.c windowCheckValue does: ROWS and GROUPS take
---a non-negative integer, RANGE a non-negative number.
---@param v flatql.Value
---@param range boolean
---@param which "start"|"finish"
---@return flatql.Value
function M.offset(v, range, which)
  if range then
    local a = T.numeric_affinity(v)
    local t = T.typeof(a)
    if t == "boolean" then
      return a and 1 or 0
    elseif t == "integer" and a >= 0 or T.is_boxed(a) and a.n >= 0 then
      return a
    end
    E.raise("ERROR", OFFSET_ERRORS[which].num)
  end
  local n = as_int(v)
  if not n or n < 0 then
    E.raise("ERROR", OFFSET_ERRORS[which].int)
  end
  ---@cast n number
  return n
end

-- v moved by n (RANGE offsets, window.c windowCodeRangeTest): numbers add, any other value
-- (NULL, text, a blob) stays as it is.
local function shift(v, n, sign)
  if type(v) == "number" or type(v) == "boolean" or T.is_boxed(v) then
    return T.arith(sign > 0 and "+" or "-", v, n)
  end
  return v
end

-- The frame of position j of a partition of m rows: its first and last positions (empty
-- when first > last). peer: position -> its peer group; gs, ge: a group's first and last
-- positions; ov: position -> ORDER BY values; cmp1: the first ORDER BY term's comparison.
local function frame_of(w, j, m, peer, gs, ge, ngroups, ov, cmp1, off)
  if w.reduced then
    return w.reduced.first[j], w.reduced.last[j]
  end
  local f = w.frame
  local ty = f.type
  local g = peer[j]
  local function bound(b, n, start)
    local kind = b.kind
    if kind == "unbounded" then
      return start and 1 or m
    elseif kind == "current" then
      if ty == "rows" then
        return j
      end
      return start and gs[g] or ge[g]
    end
    local sign = kind == "preceding" and -1 or 1
    if ty == "rows" then
      return j + sign * n
    elseif ty == "groups" then
      local h = g + sign * n
      if start then
        if h < 1 then
          return 1
        end
        return h > ngroups and m + 1 or gs[h]
      end
      if h > ngroups then
        return m
      end
      return h < 1 and 0 or ge[h]
    end
    -- RANGE: the first row not before (a start) or the last row not after (an end) the
    -- current row's value moved by n, in the window's order (its NULLs and DESC).
    local desc = cmp1.desc
    local target = shift(ov[j][1], n, (desc and -sign or sign))
    local lo, hi = 1, m
    if start then
      local ans = m + 1
      while lo <= hi do
        local mid = math.floor((lo + hi) / 2)
        if cmp1.compare(ov[mid][1], target) >= 0 then
          ans, hi = mid, mid - 1
        else
          lo = mid + 1
        end
      end
      return ans
    end
    local ans = 0
    while lo <= hi do
      local mid = math.floor((lo + hi) / 2)
      if cmp1.compare(ov[mid][1], target) <= 0 then
        ans, lo = mid, mid + 1
      else
        hi = mid - 1
      end
    end
    return ans
  end
  local s = bound(f.start, off.start, true)
  local e = bound(f.finish, off.finish, false)
  if s < 1 then
    s = 1
  end
  if e > m then
    e = m
  end
  return s, e
end

-- Whether position p is left out of j's frame by EXCLUDE.
local function excluded(ex, p, j, peer)
  if ex == "current row" then
    return p == j
  elseif ex == "group" then
    return peer[p] == peer[j]
  elseif ex == "ties" then
    return p ~= j and peer[p] == peer[j]
  end
  return false
end

local function real(x)
  return T.real(x)
end

---The argument of ntile, from the partition's first row, as a number of tiles.
---@param v any
---@return number
function M.tiles(v)
  local n = T.intvalue(v)
  if n <= 0 then
    E.raise("ERROR", "argument of ntile must be a positive integer")
  end
  return n
end

---The tile, of n, that row j of m is in (window.c ntileStepFunc / ntileValueFunc).
---@param n number
---@param j integer
---@param m integer
---@return integer
function M.tile(n, j, m)
  local size, i = math.floor(m / n), j - 1
  if size == 0 then
    return i + 1
  end
  local large = m - n * size
  local small = large * (size + 1)
  if i < small then
    return 1 + math.floor(i / (size + 1))
  end
  return 1 + large + math.floor((i - small) / size)
end

---What steps an aggregate fn over the rows of a frame: step(state, row), the state after it.
---DISTINCT (T627; PostgreSQL has none): a value the frame stepped already is skipped (of the
---frame's state: anew() for another one).
---@param fn table
---@return fun(st: any, row: table): any step
---@return fun() anew
function M.stepper(fn)
  local d, ctx, filter, args = fn.d, fn.ctx, fn.filter, fn.args
  local n, buf = #args, {}
  local seen = fn.distinct and {} or nil
  return function(st, row)
    if filter and not truth(filter(row)) then
      return st
    end
    for i = 1, n do
      buf[i] = args[i](row)
    end
    if seen then
      local key = T.tuple_key(buf, 1, fn.keyfns)
      if seen[key] then
        return st
      end
      seen[key] = true
    end
    return (realm.step(d, ctx, st, buf, n))
  end, function()
    seen = seen and {}
  end
end

-- The values of fn for one partition (rows: the partition's rows in order), into out[k]
-- for each row (out: row -> results).
local function partition_values(fn, k, rows, m, peer, gs, ge, ngroups, ov, cmp1, off, out)
  local w = fn.window
  local name = fn.name
  local args = fn.args
  local ex = w.frame and w.frame.exclude
  if ex == "no others" then
    ex = nil
  end
  local function each_in_frame(j, visit)
    local s, e = frame_of(w, j, m, peer, gs, ge, ngroups, ov, cmp1, off)
    for p = s, e do
      if not (ex and excluded(ex, p, j, peer)) then
        if visit(p) then
          return
        end
      end
    end
  end
  if fn.measure then
    for j = 1, m do
      local v = w.reduced.values[j]
      if v then
        out[rows[j]][k] = v[fn.measure]
      else
        out[rows[j]][k] = NULL
      end
    end
  elseif name == "row_number" then
    for j = 1, m do
      out[rows[j]][k] = j
    end
  elseif name == "rank" then
    for j = 1, m do
      out[rows[j]][k] = gs[peer[j]]
    end
  elseif name == "dense_rank" then
    for j = 1, m do
      out[rows[j]][k] = peer[j]
    end
  elseif name == "percent_rank" then
    for j = 1, m do
      out[rows[j]][k] = real(m > 1 and (gs[peer[j]] - 1) / (m - 1) or 0)
    end
  elseif name == "cume_dist" then
    for j = 1, m do
      out[rows[j]][k] = real(ge[peer[j]] / m)
    end
  elseif name == "ntile" then
    local n = M.tiles(args[1](rows[1]))
    for j = 1, m do
      out[rows[j]][k] = M.tile(n, j, m)
    end
  elseif name == "lead" or name == "lag" then
    -- window.c: the row at the current one's rowid plus (lead) or minus (lag) the offset,
    -- in the partition; else the default (NULL without one), both of the current row.
    -- IGNORE NULLS (T616, PostgreSQL's): the offset counts the rows whose value is not NULL.
    local sign = name == "lead" and 1 or -1
    for j = 1, m do
      local row = rows[j]
      local d = 1 ---@type number?
      if args[2] then
        d = as_int(args[2](row))
      end
      local v
      local t = d and j + sign * d
      if t and fn.ignore_nulls and d ~= 0 then
        local dir, left = d > 0 and sign or -sign, math.abs(d)
        t = j
        repeat
          t = t + dir
          if t >= 1 and t <= m and args[1](rows[t]) ~= NULL then
            left = left - 1
          end
        until left == 0 or t < 1 or t > m
      end
      if t and t >= 1 and t <= m then
        v = args[1](rows[t])
      elseif args[3] then
        v = args[3](row)
      else
        v = NULL
      end
      out[row][k] = v
    end
  elseif fn.ignore_nulls or fn.from_last then
    -- first_value, last_value, nth_value with IGNORE NULLS or FROM LAST (T618): the frame's
    -- rows (without those whose value is NULL), the Nth from its start or end.
    for j = 1, m do
      local n = 1 ---@type number?
      if name == "nth_value" then
        n = as_int(args[2](rows[j]))
        if not n or n <= 0 then
          E.raise("ERROR", "second argument to nth_value must be a positive integer")
        end
      end
      local vals = {}
      each_in_frame(j, function(p)
        local v = args[1](rows[p])
        if not (fn.ignore_nulls and v == NULL) then
          vals[#vals + 1] = v
        end
      end)
      local at = n
      if name == "last_value" or fn.from_last then
        at = #vals - n + 1
      end
      out[rows[j]][k] = (at >= 1 and vals[at]) or NULL
    end
  elseif name == "last_value" then
    for j = 1, m do
      -- (the frame's last row alone is read: from the end, past those EXCLUDE leaves out)
      local v = NULL
      local s, e = frame_of(w, j, m, peer, gs, ge, ngroups, ov, cmp1, off)
      while ex and e >= s and excluded(ex, e, j, peer) do
        e = e - 1
      end
      if e >= s then
        v = args[1](rows[e])
      end
      out[rows[j]][k] = v
    end
  elseif name == "first_value" or name == "nth_value" then
    -- The frame's Nth row, N of the current row (window.c windowReturnOneRow; with EXCLUDE,
    -- windowFullScan steps nth_value with the current row's N).
    for j = 1, m do
      local n = 1 ---@type number?
      if name == "nth_value" then
        n = as_int(args[2](rows[j]))
        if not n or n <= 0 then
          E.raise("ERROR", "second argument to nth_value must be a positive integer")
        end
      end
      local v = NULL
      if ex then
        local step = 0
        each_in_frame(j, function(p)
          step = step + 1
          if step == n then
            v = args[1](rows[p])
            return true
          end
        end)
      else
        local s, e = frame_of(w, j, m, peer, gs, ge, ngroups, ov, cmp1, off)
        local p = s + n - 1
        if p <= e then
          v = args[1](rows[p])
        end
      end
      out[rows[j]][k] = v
    end
  else
    -- An aggregate over the frame. From the partition's first row with no EXCLUDE, the
    -- frame only grows: its rows are stepped once and the value taken at each row (a
    -- built-in aggregate's final leaves its state as it was); else each frame is computed
    -- anew (window.c uses xInverse; flatql's aggregates have none yet).
    local d, ctx, filter = fn.d, fn.ctx, fn.filter
    local n = #args
    local step, anew_seen = M.stepper(fn)
    local growing = w.frame.start.kind == "unbounded" and not ex and d.trusted
    if fn.nested then
      -- The arguments may depend on the current row and its frame: each frame is computed anew.
      local at = fn.nested
      at.rows, at.begin_partition, at.end_partition = rows, 1, m
      for j = 1, m do
        local frame = {}
        each_in_frame(j, function(p)
          frame[#frame + 1] = p
        end)
        at.current_row, at.begin_frame, at.end_frame = j, frame[1], frame[#frame]
        local st = realm.init(d, ctx)
        anew_seen()
        for _, p in ipairs(frame) do
          at.frame_row = p
          st = step(st, rows[p])
        end
        out[rows[j]][k] = realm.final(d, ctx, st)
      end
    elseif not growing and d.inverse and not ex and not fn.distinct then
      -- A frame that slides (window.c windowCodeOp): the rows entering it are stepped,
      -- those leaving it taken out by inverse, with the arguments they were stepped with;
      -- the frame is computed anew when the aggregate cannot take a row out exactly
      -- (inverse gives nil) or the frame moves back.
      local st, cs, ce -- the state, of positions cs..ce (nil: none yet)
      local stepped = {} -- position -> its arguments, false when FILTER left it out
      local function enter(p)
        local row = rows[p]
        if filter and not truth(filter(row)) then
          stepped[p] = false
          return
        end
        local a = {}
        for i = 1, n do
          a[i] = args[i](row)
        end
        stepped[p] = a
        st = realm.step(d, ctx, st, a, n)
      end
      local function anew(s, e)
        st, stepped = realm.init(d, ctx), {}
        for p = s, e do
          enter(p)
        end
        cs, ce = s, e
      end
      for j = 1, m do
        local s, e = frame_of(w, j, m, peer, gs, ge, ngroups, ov, cmp1, off)
        if e < s then
          s, e = s, s - 1 -- empty
        end
        if not cs or s < cs or e < ce or s > ce + 1 then
          anew(s, e)
        else
          for p = ce + 1, e do
            enter(p)
          end
          ce = e
          local p = cs
          while p < s do
            local a = stepped[p]
            stepped[p] = nil
            if a then
              local nst = realm.inverse(d, ctx, st, a, n)
              if nst == nil then
                anew(s, e)
                break
              end
              st = nst
            end
            p = p + 1
            cs = p
          end
        end
        out[rows[j]][k] = realm.value(d, ctx, st)
      end
    elseif growing then
      local st, last = realm.init(d, ctx), 0
      for j = 1, m do
        local _, e = frame_of(w, j, m, peer, gs, ge, ngroups, ov, cmp1, off)
        for p = last + 1, e do
          st = step(st, rows[p])
        end
        if e > last then
          last = e
        end
        out[rows[j]][k] = realm.final(d, ctx, st)
      end
    else
      for j = 1, m do
        local st = realm.init(d, ctx)
        anew_seen()
        each_in_frame(j, function(p)
          st = step(st, rows[p])
        end)
        out[rows[j]][k] = realm.final(d, ctx, st)
      end
    end
  end
end

---The windows of fns, by their first appearance, and the numbers of each one's functions.
---@param fns table[]
---@return table[] windows
---@return table<table, integer[]> of
function M.grouped(fns)
  local windows, of = {}, {}
  for k, fn in ipairs(fns) do
    local w = fn.window
    if not of[w] then
      of[w] = {}
      windows[#windows + 1] = w
    end
    local list = of[w]
    list[#list + 1] = k
  end
  return windows, of
end

-- A partition (rows in their order; ov: row -> its ORDER BY values): its peers are the runs of
-- equal ORDER BY values.
local function partition_of(rows, ov, ocmp)
  local peer, gs, ge, povs, ng = {}, {}, {}, {}, 0
  for q, row in ipairs(rows) do
    povs[q] = ov[row]
    if q == 1 or ocmp(povs[q], povs[q - 1]) ~= 0 then
      ng = ng + 1
      gs[ng] = q
    end
    peer[q], ge[ng] = ng, q
  end
  return { rows = rows, peer = peer, gs = gs, ge = ge, ng = ng, ov = povs }
end

-- What window w's frames need of the first ORDER BY term.
local function first_term(w, order_compare)
  local t1 = w.order.terms[1]
  if not t1 then
    return nil
  end
  local single = order_compare({ t1 })
  return {
    desc = t1.desc,
    compare = function(a, b)
      return single({ a }, { b })
    end,
  }
end

-- The row pattern's matches in a partition (w.match), in part.reduced.
local function reduce(w, part, cmp1, off)
  local n = #part.rows
  w.reduced = nil
  local first, last, values = w.match.reduce(part.rows, function(j)
    local _, e = frame_of(w, j, n, part.peer, part.gs, part.ge, part.ng, part.ov, cmp1, off)
    return e
  end, w.frame.finish.kind == "unbounded")
  part.reduced = { first = first, last = last, values = values }
end

local function values_of(w, fn, k, part, cmp1, off, out)
  w.reduced = part.reduced
  local rows = part.rows
  local peer, gs, ge, ng, ov = part.peer, part.gs, part.ge, part.ng, part.ov
  partition_values(fn, k, rows, #rows, peer, gs, ge, ng, ov, cmp1, off, out)
end

-- Whether fn needs its frame's offsets.
local function framed(fn)
  return not fn.name or M.BUILTIN[fn.name].framed
end

---The values of a window's functions (their numbers: ks) for one of its partitions, into
---out[row][k] (windowparts.lua). state: a table kept for the window's partitions.
---@param w table
---@param ks integer[]
---@param fns table[]
---@param rows table[] in the window's order
---@param ov table<table, table> row -> its ORDER BY values
---@param order_compare fun(terms: table[]): fun(a: table, b: table): integer
---@param state table
---@param out table<table, table>
function M.partition(w, ks, fns, rows, ov, order_compare, state, out)
  if not state.ocmp then
    state.ocmp, state.cmp1 = order_compare(w.order.terms), first_term(w, order_compare)
  end
  local part = partition_of(rows, ov, state.ocmp)
  if w.match then
    state.off = state.off or w.offsets()
    reduce(w, part, state.cmp1, state.off)
  end
  for _, k in ipairs(ks) do
    if framed(fns[k]) then
      state.off = state.off or w.offsets()
    end
    values_of(w, fns[k], k, part, state.cmp1, state.off, out)
  end
end

---The values of the window functions fns for rows: results[row][k] for fns[k], and the
---rows in the order SQLite gives them. As in window.c, functions of the same window (by
---their first appearance) are computed together; the windows' sorts are done from the
---last window to the first, each on the order the one before left (a stable sort), so the
---first window's order is the rows' order, its ties in the next window's.
---@param rows table[] the query's rows (after WHERE, GROUP BY, HAVING)
---@param fns table[]
---@param order_compare fun(terms: table[]): fun(a: table, b: table): integer
---@return table results, table[] rows
function M.compute(rows, fns, order_compare)
  local out = {}
  for _, row in ipairs(rows) do
    out[row] = {}
  end
  if #rows == 0 then
    return out, rows
  end
  local windows, of = M.grouped(fns)
  local list = {}
  for i, row in ipairs(rows) do
    list[i] = row
  end
  for wi = #windows, 1, -1 do
    local w = windows[wi]
    local pv, ov = {}, {}
    local pfs, ofs = w.partition.fs, w.order.fs
    for _, row in ipairs(rows) do
      local p, o = {}, {}
      for i, f in ipairs(pfs) do
        p[i] = f(row)
      end
      for i, f in ipairs(ofs) do
        o[i] = f(row)
      end
      pv[row], ov[row] = p, o
    end
    local pcmp = order_compare(w.partition.terms)
    local ocmp = order_compare(w.order.terms)
    sort.sort(list, function(a, b)
      local c = pcmp(pv[a], pv[b])
      if c ~= 0 then
        return c
      end
      return ocmp(ov[a], ov[b])
    end)
    -- Partitions: runs of equal PARTITION BY values; peers: of equal ORDER BY values.
    local parts = {}
    local i = 1
    while i <= #list do
      local j = i
      while j < #list and pcmp(pv[list[j + 1]], pv[list[i]]) == 0 do
        j = j + 1
      end
      local prows = {}
      for p = i, j do
        prows[p - i + 1] = list[p]
      end
      parts[#parts + 1] = partition_of(prows, ov, ocmp)
      i = j + 1
    end
    local cmp1 = first_term(w, order_compare)
    local off
    if w.match then
      off = w.offsets()
      for _, part in ipairs(parts) do
        reduce(w, part, cmp1, off)
      end
    end
    for _, k in ipairs(of[w]) do
      if framed(fns[k]) then
        off = off or w.offsets()
      end
      for _, part in ipairs(parts) do
        values_of(w, fns[k], k, part, cmp1, off, out)
      end
    end
  end
  return out, list
end

return M
