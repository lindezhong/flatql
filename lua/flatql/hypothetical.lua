-- The hypothetical set functions (9075-2 10.9, T612), PostgreSQL's too (orderedsetaggs.c); SQLite
-- has none: rank(a, ...) WITHIN GROUP (ORDER BY x, ...) is the rank a row of the values a, ...
-- would have among the group's rows in that order; dense_rank, percent_rank and cume_dist
-- likewise.
--
-- The parser makes it the aggregate "rank within group" of a, ..., x, ... (a name no call can
-- write, so rank() stays the window function), with the order's directions in opts.terms;
-- realm.lua finds its descriptor here. The planner gives ctx.compare, which orders the i-th of the
-- xs against its a.
local T = require("flatql.types")
local E = require("flatql.error")

local M = {}

M.SUFFIX = " within group"

-- rows: the group's; before, peers: those ahead of the hypothetical one, and those equal to it;
-- distinct, seen: how many different ones are ahead (for dense_rank).
local function init()
  return { rows = 0, before = 0, peers = 0, distinct = 0, seen = {} }
end

local function step(ctx, st, ...)
  local k = select("#", ...) / 2
  local keys, place = {}, 0
  local first = st.first or { ... }
  for i = 1, k do
    local a, x = (select(i, ...)), (select(k + i, ...))
    if st.first and not ctx.same(i, a, first[i]) then
      E.raise("ERROR", "the arguments of %s() are not the same for all input rows", ctx.name)
    end
    keys[i] = x
    if place == 0 then
      place = ctx.compare(i, x, a)
    end
  end
  st.first = first
  st.rows = st.rows + 1
  if place == 0 then
    st.peers = st.peers + 1
  elseif place < 0 then
    st.before = st.before + 1
    if ctx.dense then
      local key = T.tuple_key(keys, k, ctx.keyfns)
      if not st.seen[key] then
        st.seen[key], st.distinct = true, st.distinct + 1
      end
    end
  end
  return st
end

local function descriptor(affinity, dense, final)
  return {
    nargs = -1,
    hypothetical = true,
    trusted = true,
    no_distinct = true,
    dense = dense,
    affinity = affinity,
    init = init,
    step = step,
    final = function(_, st)
      return final(st)
    end,
  }
end

local FUNCTIONS = {
  rank = descriptor("integer", false, function(st)
    return st.before + 1
  end),
  dense_rank = descriptor("integer", true, function(st)
    return st.distinct + 1
  end),
  percent_rank = descriptor("real", false, function(st)
    return T.real(st.rows == 0 and 0 or st.before / st.rows)
  end),
  cume_dist = descriptor("real", false, function(st)
    return T.real((st.before + st.peers + 1) / (st.rows + 1))
  end),
}

---Whether a function of this name (in lower case) takes WITHIN GROUP so.
---@param name string
---@return boolean
function M.has(name)
  return FUNCTIONS[name] ~= nil
end

---The descriptor of "rank within group" and the others, nil for another name (in lower case).
---@param name string
---@return table?
function M.find(name)
  local base = name:match("^(%S+) within group$")
  return base and FUNCTIONS[base]
end

return M
