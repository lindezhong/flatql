-- Joins (design 14.5): the rows of a FROM with several tables, for planner.select. A row
-- is the tables' columns side by side (each table at its scope's offset). The tables are
-- joined one by one: in FROM's order when there is an outer join, else by their numbers
-- of rows when the query runs (join_order): the smallest first, then each next the
-- smallest that an `=` ties to those joined (the smallest of all when none is). Each
-- order is planned once. The terms of WHERE and ON are split at AND and each is used as
-- early as it can be:
--
-- - `left = right` between the tables before and the table joined is a hash join key
--   (the comparison's affinity and collation applied to both sides; a UNIQUE index of a
--   bare column is probed instead of building the hash);
-- - a term of the joined table alone filters its rows first (an index when it can);
-- - the rest is checked on each joined row.
--
-- An INNER JOIN's ON (and USING) is WHERE, as in SQLite, unless the FROM has a RIGHT or
-- FULL JOIN; a WHERE term is moved before a join only when no RIGHT or FULL JOIN follows
-- (it would decide which rows of the right table have no match).
--
-- The rows come one at a time, given to a function (planner each_row): a row of the first
-- table goes through every step before the next is taken, so that only the tables, their
-- hashes and the row itself are in memory, and a LIMIT stops the join. A streamed table that has
-- no room in work_mem is joined in parts, from a temporary file (partjoin.lua), in the same order.
--
-- A table with PARTITION BY (9075-2 7.7 GR 4; the standard's F403) is joined partition by
-- partition: a row of the other table without a match in one comes with its columns' values.
local M = {}

local E = require("flatql.error")
local index = require("flatql.index")
local T = require("flatql.types")
local planner = require("flatql.planner")
local spill = require("flatql.spill")
local lower = require("flatql.catalog").lower

local NULL, truth = T.NULL, T.truth
local NAN = {} -- a hash's key for a NaN, which Lua takes for none
local ONE = { 1 } -- as many candidates as a bucket that is a row's number
local compile, apply = planner.compile, planner.apply_affinity
local compare_affinity, collation = planner.compare_affinity, planner.collation
local is_row = planner.is_row

-- The ANDed terms of an expression.
local function conjuncts(e, out)
  if e.kind == "binary" and e.op == "AND" then
    conjuncts(e.left, out)
    conjuncts(e.right, out)
  else
    out[#out + 1] = e
  end
  return out
end

-- Compile with cx.used collecting the tables read: x, the set and its largest index.
local function compile_used(e, cx)
  local saved = cx.used
  cx.used = {}
  local x = compile(e, cx)
  local used = cx.used
  cx.used = saved
  local max = 0
  for k in pairs(used) do
    if k > max then
      max = k
    end
  end
  return x, used, max
end

local function only(used, j)
  for k in pairs(used) do
    if k ~= j then
      return false
    end
  end
  return next(used) ~= nil
end

-- Compile with table j at offset 0: an expression of that table alone, read from its own
-- rows.
local function compile_bare(e, cx, j)
  local sc = cx.scopes[j]
  local saved, plans = sc.offset, cx.sub_plans
  sc.offset, cx.sub_plans = 0, nil -- a subquery planned at the joined offsets is not this
  local ok, x = pcall(compile, e, cx)
  sc.offset, cx.sub_plans = saved, plans
  if not ok then
    error(x, 0)
  end
  return x
end

-- The USING columns of the join of table j (NATURAL: the right table's columns that a
-- table on the left has), as `left = right` terms (select.c sqlite3ProcessJoin). With a
-- RIGHT or FULL JOIN in the FROM, the left side is coalesce() of every table on the left
-- that has the column (each but the first must have it by USING).
-- hook: ALTER TABLE ... RENAME's (session.renaming.using), told of each name USING lists:
-- its token and the columns it joins, each { scope, cid }.
local function using_terms(scopes, j, has_right, hook)
  local sc = scopes[j]
  local names = sc.using
  if sc.natural then
    names = {}
    for _, col in ipairs(sc.def.columns) do
      for k = 1, j - 1 do
        local cid = not col.hidden and scopes[k].def.by_name[lower(col.name)]
        if cid and not scopes[k].def.columns[cid].hidden then
          names[#names + 1] = col.name
          break
        end
      end
    end
  end
  if not names then
    return {}
  end
  sc.using_set = {}
  local terms = {}
  for n, name in ipairs(names) do
    local lname = lower(name)
    local rcid = sc.def.by_name[lname]
    local lk
    for k = 1, j - 1 do
      if scopes[k].def.by_name[lname] then
        lk = k
        break
      end
    end
    if not rcid or not lk then
      E.raise("ERROR", "cannot join using column %s - column not present in both tables", name)
    end
    sc.using_set[lname] = true
    local tok = hook and not sc.natural and sc.from and sc.from.using_toks
    if tok then
      local joined = {}
      for k = 1, j do
        local cid = scopes[k].def.by_name[lname]
        if cid then
          joined[#joined + 1] = { scopes[k], cid }
        end
      end
      hook(tok[n], joined)
    end
    local left = { kind = "colref", src = lk, cid = scopes[lk].def.by_name[lname] }
    if has_right then
      local args = { left }
      for k = lk + 1, j - 1 do
        local cid = scopes[k].def.by_name[lname]
        if cid then
          if not (scopes[k].using_set and scopes[k].using_set[lname]) then
            E.raise("ERROR", "ambiguous reference to %s in USING()", name)
          end
          args[#args + 1] = { kind = "colref", src = k, cid = cid }
        end
      end
      if #args > 1 then
        left = { kind = "call", name = "coalesce", args = args, defer = true }
      end
    end
    terms[#terms + 1] = {
      kind = "binary",
      op = "=",
      left = left,
      right = { kind = "colref", src = j, cid = rcid },
    }
  end
  return terms
end

---Set up the scopes' join fields (using_set first: names resolve by it) before any
---expression of the SELECT is compiled.
---@param scopes table[]
---@param hook fun(tok: table, joined: table[])? ALTER TABLE ... RENAME's (using_terms)
---@return table[][] per table, its USING terms
function M.prepare(scopes, hook)
  local has_right = false
  for j = 2, #scopes do
    has_right = has_right or scopes[j].right
  end
  local using = {}
  for j = 2, #scopes do
    using[j] = using_terms(scopes, j, has_right, hook)
  end
  return using
end

---Resolve PARTITION BY's columns (sc.partition: cids, sc.parted: { [cid] = true }), of the
---table itself and none that a USING or NATURAL joins (9075-2 7.7 SR 8, 9 c).
---@param cx table
function M.partitions(cx)
  for j, sc in ipairs(cx.scopes) do
    local list = sc.from and sc.from.partition
    if list then
      local other = cx.scopes[j == 1 and 2 or j]
      local own = setmetatable({ scopes = { sc } }, { __index = cx })
      local cids, parted = {}, {}
      sc.partition, sc.parted = cids, parted
      for i, e in ipairs(list) do
        local x = planner.lookup_name(e, own)
        if not x then
          local name = (e.table and e.table .. "." or "") .. e.name
          E.raise("ERROR", "no such column: %s", name)
        end
        ---@cast x table
        if other.using_set and other.using_set[lower(sc.def.columns[x.cid].name)] then
          E.raise("ERROR", "column %s joins the tables: it cannot partition one", e.name)
        end
        cids[i], parted[x.cid] = x.cid, true
      end
      if j > 1 and sc.lateral then
        E.raise("ERROR", "a table that reads the tables before it cannot be partitioned")
      end
    end
  end
end

-- The partitions of a table's rows: the number of each row's, and a row of each. Without
-- PARTITION BY it is one, even of no rows.
local function partitions_of(sc, rows, off)
  if not sc.partition then
    return nil, { {} }
  end
  local keyfns, of, some, seen = {}, {}, {}, {}
  local n = #sc.partition
  for i, cid in ipairs(sc.partition) do
    local coll = sc.def.columns[cid].collation
    keyfns[i] = coll and lower(coll) ~= "binary" and sc.realm:collation(coll).key or nil
  end
  for ri, r in ipairs(rows) do
    local vals = {}
    for i, cid in ipairs(sc.partition) do
      vals[i] = r[off + cid]
    end
    local key = T.tuple_key(vals, n, keyfns)
    if not seen[key] then
      some[#some + 1] = r
      seen[key] = #some
    end
    of[ri] = seen[key]
  end
  return of, some
end

-- A streamed table is loaded for an index of its when the table joined first has fewer rows than
-- this part of its own.
local FEW = 100

local index_rows

local function all_true_pre(pre, row)
  for i = 1, #pre do
    if not truth(pre[i].f(row)) then
      return false
    end
  end
  return true
end

---The indexes of a table of FROM: a streamed one's are those it would have if it were loaded.
---@param sc table
---@return table[]
function M.indexes(sc)
  local stream = sc.columns and sc.store.stream
  return stream and stream.shape or sc.store.idx
end

-- How many rows a table of FROM has.
local function count(sc)
  local stream = sc.columns and sc.store.stream
  return stream and stream.count or #sc.store.rows
end

-- The rows of a streamed table that is looked up, while the query runs: the columns it uses, an
-- array of each (a table a row takes many times the memory). at(i) is row i, in one table that
-- the next call writes over; release() lets the arrays go (LuaJIT's compiled code keeps at).
-- mem: the statement's account (spill.account). When it has no room for more the fourth result is
-- the bytes these rows take, and rows has the others.
local function held(rows, pre, used, mem)
  local cids, cols, n, kept, full = {}, {}, 0, 0, nil
  for cid in pairs(used) do
    cids[#cids + 1], cols[#cols + 1] = cid, {}
  end
  for r in rows do
    if all_true_pre(pre, r) then
      n = n + 1
      local size = 40 + 16 * #cids
      for i = 1, #cids do
        local v = r[cids[i]]
        cols[i][n] = v
        if type(v) == "string" then
          size = size + 24 + #v
        elseif type(v) == "table" and v ~= NULL then
          size = size + 120
        end
      end
      if mem then
        kept, mem.used = kept + size, mem.used + size
        if mem.used > mem.limit and kept * 8 >= mem.limit then
          if spill.available(mem) then
            full = kept
            break
          end
          mem = nil
        end
      end
    end
  end
  local row = {}
  return n,
    function(ri)
      for i = 1, #cids do
        row[cids[i]] = cols[i][ri]
      end
      return row
    end,
    function()
      cols = {}
    end,
    full
end

-- The rows of table j that a term `column = constant` finds by a UNIQUE index, or nil
-- (planner.lookup's rule; none NOT INDEXED, only that one INDEXED BY).
function index_rows(sc, terms, only_index)
  local store = sc.store
  if #M.indexes(sc) == 0 or sc.not_indexed then
    return nil
  end
  for _, t in ipairs(terms) do
    local l, r = t.bl, t.br
    if l then
      if r.cid and l.const then
        l, r = r, l
      end
      if l.cid and r.const then
        local coll = collation(l, r)
        local keyfn = coll and lower(coll.name) ~= "binary" and coll.key or nil
        for _, ix in ipairs(M.indexes(sc)) do
          if
            ix.map
            and ix.eq
            and not ix.where
            and (not sc.indexed_by or ix == sc.indexed_by)
            and #ix.cols == 1
            and ix.cols[1] == l.cid
            and ix.keyfns[1] == keyfn
          then
            if only_index then
              return ix -- which index (EXPLAIN QUERY PLAN)
            elseif sc.columns and store.stream then
              local _ = store.idx -- an index answers: loaded, and its own indexes asked
              return index_rows(sc, terms)
            end
            local _, v = apply(compare_affinity(l.aff, r.aff), NULL, r.value)
            if T.equals_none(v) then
              return {}
            elseif index.misses(ix, 1, v) then
              return nil
            end
            return { ix.map[T.tuple_key({ v }, 1, ix.keyfns)] }
          end
        end
      end
    end
  end
  return nil
end

local function all_true(terms, row)
  for i = 1, #terms do
    if not truth(terms[i](row)) then
      return false
    end
  end
  return true
end

-- The order to join the tables in (positions to scope indexes). With an outer join, the
-- FROM's order; else each next table is the first in FROM order that an `=` term ties to
-- the tables joined so far (the FROM's next when none is: a cross product), as SQLite's
-- planner avoids cross products by reordering inner joins (where.c).
local function join_order(scopes, terms, outer)
  local n = #scopes
  local order = {}
  for t = 1, n do
    order[t] = t
  end
  if outer then
    -- FROM's order, a table-valued function moved after the tables to its right it
    -- reads: not past a RIGHT or FULL JOIN, nor a LEFT JOIN's table (select.c
    -- selectCheckOnClausesExpr).
    local has_right, moved = false, false
    for t = 2, n do
      has_right = has_right or scopes[t].right
    end
    for t = 1, n do
      for k in pairs(scopes[t].lateral and scopes[t].lateral.deps or {}) do
        if k > t then
          if has_right or scopes[k].left then
            E.raise("ERROR", "table-function argument references tables to its right")
          end
          moved = true
        end
      end
    end
    if not moved then
      return order
    end
    order = {}
    local done, waiting = {}, {}
    local function ready(t)
      for k in pairs(scopes[t].lateral and scopes[t].lateral.deps or {}) do
        if not done[k] then
          return false
        end
      end
      return true
    end
    for t = 1, n do
      waiting[#waiting + 1] = t
      local again = true
      while again do
        again = false
        for i, w in ipairs(waiting) do
          if ready(w) then
            order[#order + 1] = w
            done[w] = true
            table.remove(waiting, i)
            again = true
            break
          end
        end
      end
    end
    return order
  end
  local size = {}
  for t = 1, n do
    size[t] = count(scopes[t])
  end
  local joined = {}
  -- A table-valued function reading other tables comes after them (its rows are made for
  -- each of their rows).
  local function ready(t)
    for k in pairs(scopes[t].lateral and scopes[t].lateral.deps or {}) do
      if not joined[k] then
        return false
      end
    end
    return true
  end
  -- The smallest of rest (FROM's order between equals) that ok allows: its index.
  local function smallest(rest, ok)
    local pick
    for i, t in ipairs(rest) do
      if ready(t) and (not ok or ok(t)) and (not pick or size[t] < size[rest[pick]]) then
        pick = i
      end
    end
    return pick
  end
  local rest = {}
  for t = 1, n do
    rest[t] = t
  end
  local first = table.remove(rest, smallest(rest))
  order[1] = first
  joined[first] = true
  local function tied(t)
    for _, term in ipairs(terms) do
      local lu, ru = term.lu, term.ru
      if lu then
        for _ = 1, 2 do
          local ok = next(lu) ~= nil and only(ru, t)
          for k in pairs(lu) do
            ok = ok and joined[k] == true
          end
          if ok then
            return true
          end
          lu, ru = ru, lu
        end
      end
    end
    return false
  end
  for p = 2, n do
    local pick = smallest(rest, tied) or smallest(rest)
    local t = table.remove(rest, pick)
    order[p] = t
    joined[t] = true
  end
  return order
end

---Plan the joins: a function giving the joined rows that pass WHERE, each to put, until it says
---that it has enough.
---@param cx table the SELECT's context (scopes with offsets, aliases)
---@param where table? WHERE's expression
---@param using table[][] from M.prepare
---@return fun(put: fun(row: table): boolean?) run
---@return fun(): table[] describe how each table is read, in the order joined (EXPLAIN)
function M.plan(cx, where, using)
  local scopes, session = cx.scopes, cx.session
  local n = #scopes
  local width = scopes[n].offset + #scopes[n].def.columns
  local has_right, outer = false, false
  for j = 2, n do
    has_right = has_right or scopes[j].right
    outer = outer or scopes[j].left or scopes[j].right
  end

  -- The terms: WHERE's, then each join's USING and ON (an ON of its own join when the
  -- join is outer, or any join is RIGHT or FULL; else WHERE's).
  local terms = {}
  local function add(e, on)
    local x, used = compile_used(e, cx)
    local t = { e = e, x = x, used = used, on = on }
    -- A comparison of row values is a term as a whole (not a hash key).
    if e.kind == "binary" and e.op == "=" and not (is_row(e.left, cx) or is_row(e.right, cx)) then
      t.lx, t.lu = compile_used(e.left, cx)
      t.rx, t.ru = compile_used(e.right, cx)
      if
        (t.lx.aff == "row" or t.rx.aff == "row")
        and not require("flatql.sqlrow").alike(t.lx, t.rx, session)
      then
        t.lx, t.lu, t.rx, t.ru = nil, nil, nil, nil -- equal rows may have different keys
      end
    end
    terms[#terms + 1] = t
  end
  if where then
    for _, e in ipairs(conjuncts(where, {})) do
      add(e)
    end
  end
  cx.in_on = true -- an UPDATE's target is not seen (planner lookup_name)
  for j = 2, n do
    local sc = scopes[j]
    local list = {}
    for _, e in ipairs(using[j]) do
      list[#list + 1] = e
    end
    if sc.on then
      conjuncts(sc.on, list)
    end
    for _, e in ipairs(list) do
      add(e, (sc.left or sc.right or has_right) and j or nil)
    end
    if sc.on and cx.session and cx.session.flagging then
      require("flatql.typeflag").condition(sc.on, cx, "ON")
    end
  end
  cx.in_on = nil

  -- The plan of one order.
  local function build(order)
    local pos = {}
    for p, t in ipairs(order) do
      pos[t] = p
    end
    local function last(used)
      local m = 0
      for k in pairs(used) do
        if pos[k] > m then
          m = pos[k]
        end
      end
      return m
    end
    local function before(used, p)
      return next(used) ~= nil and last(used) < p
    end
    local right_after = {} -- right_after[p]: a RIGHT or FULL JOIN after position p
    local seen_right = false
    for p = n, 1, -1 do
      right_after[p] = seen_right
      seen_right = seen_right or (p > 1 and scopes[order[p]].right) or false
    end

    local steps = {}
    for p = 1, n do
      steps[p] = { match = {}, post = {} }
    end
    local final = {}
    for _, t in ipairs(terms) do
      local m = last(t.used)
      if t.on then
        if m > pos[t.on] then
          E.raise("ERROR", "ON clause references tables to its right")
        end
        local st = steps[pos[t.on]].match
        st[#st + 1] = t
      else
        local p = m > 0 and m or 1
        local sc = scopes[order[p]]
        if right_after[p] then
          final[#final + 1] = t.x.f
        elseif p == 1 or not (sc.left or sc.right) then
          local st = steps[p].match
          st[#st + 1] = t
        else
          local st = steps[p].post
          st[#st + 1] = t.x.f
        end
      end
    end

    -- Each step's terms: hash keys, filters of the table alone, the rest.
    for p = 1, n do
      local st, j = steps[p], order[p]
      local sc = scopes[j]
      st.keys, st.pre, st.rest = {}, {}, {}
      local prefilter = p == 1 or not (sc.right or sc.partition)
      for _, t in ipairs(sc.lateral and st.match or {}) do
        st.rest[#st.rest + 1] = t.x.f -- its rows differ for each row: checked joined
      end
      for _, t in ipairs(not sc.lateral and st.match or {}) do
        local e = t.e
        local placed = false
        if p > 1 and t.lx then
          local lx, lu, ru, re = t.lx, t.lu, t.ru, e.right
          -- The comparison's affinity and collation, from the sides as written.
          local aff, coll = compare_affinity(t.lx.aff, t.rx.aff), collation(t.lx, t.rx)
          if only(lu, j) and before(ru, p) then
            lx, re = t.rx, e.left
            lu, ru = ru, lu
          end
          if before(lu, p) and only(ru, j) then
            st.keys[#st.keys + 1] = {
              l = lx.f,
              r = compile_bare(re, cx, j),
              aff = aff,
              cmp = coll and coll.compare or nil,
              keyfn = coll and lower(coll.name) ~= "binary" and coll.key or false,
            }
            placed = true
          end
        end
        if not placed and prefilter and (p == 1 or only(t.used, j)) then
          local pf = { f = compile_bare(e, cx, j).f }
          if t.lx then
            pf.bl, pf.br = compile_bare(e.left, cx, j), compile_bare(e.right, cx, j)
          end
          st.pre[#st.pre + 1] = pf
          placed = true
        end
        if not placed then
          st.rest[#st.rest + 1] = t.x.f
        end
      end
      st.bare_keys = true
      for _, k in ipairs(st.keys) do
        -- k.r is a bare column of the table when its compiled form says so.
        local x = k.r
        if x.cid and x.src == j and not x.outer then
          k.rx = x
        else
          st.bare_keys = false
        end
        k.r = x.f
      end
    end

    -- The rows of table j that its own terms (those of step p) allow: a list; or of a streamed
    -- table an iterator of all of its rows, and true.
    local function table_rows(p, j)
      local st, sc = steps[p], scopes[j]
      local rows = index_rows(sc, st.pre)
      if not rows and not sc.partition then
        rows = planner.scanned(session, sc)
        if rows then
          return rows, true
        end
      end
      rows = rows or sc.store.rows
      if #st.pre == 0 then
        return rows
      end
      local out = {}
      for _, r in ipairs(rows) do
        if all_true_pre(st.pre, r) then
          out[#out + 1] = r
        end
      end
      return out
    end

    -- A UNIQUE index that gives the matches of the single key, when there is one.
    local key_index
    function key_index(st, sc)
      if sc.right or sc.partition or sc.not_indexed or #st.keys ~= 1 or #st.pre > 0 then
        return nil
      end
      local k = st.keys[1]
      local rx = k.rx
      if not rx then
        return nil
      end
      -- A UNIQUE index on the column alone first, then any whose first term it is (a hash
      -- one: alone).
      local found
      for _, ix in ipairs(M.indexes(sc)) do
        if
          not ix.where
          and (not sc.indexed_by or ix == sc.indexed_by)
          and ix.cols[1] == rx.cid
          and (ix.keyfns[1] or false) == k.keyfn
          and ix.eq
          and (#ix.cols == 1 or ix.ordered)
        then
          if ix.map and #ix.cols == 1 then
            found = ix
            break
          end
          found = found or ix
        end
      end
      local first = scopes[order[1]]
      if found and sc.columns and sc.store.stream then
        -- Of a streamed table: to find a few of its rows it is loaded, for the next queries too;
        -- for many, a hash of the columns used takes less than its rows. (EXPLAIN QUERY PLAN has
        -- no rows of a subquery to count.)
        if (first.schema or not session.eqp) and count(first) * FEW > count(sc) then
          return nil
        elseif not session.eqp then
          local _ = sc.store.idx
          return key_index(st, sc)
        end
      end
      return found
    end

    -- EXPLAIN QUERY PLAN: how each table is read (planner select_once writes the lines):
    -- j, and ix (an index probed, by the first table's own terms or the key) or auto (the
    -- hash of the keys, SQLite's automatic index: "a=? AND b=?").
    local info = {}
    for p = 1, n do
      local st, j = steps[p], order[p]
      local sc = scopes[j]
      local d = { j = j }
      if p == 1 then
        d.ix = index_rows(sc, st.pre, true)
      elseif key_index(st, sc) then
        d.ix = key_index(st, sc)
      elseif #st.keys > 0 then
        local names = {}
        for i, k in ipairs(st.keys) do
          local c = k.rx and sc.def.columns[k.rx.cid]
          names[i] = (c and c.name or "<expr>") .. "=?"
        end
        d.auto = table.concat(names, " AND ")
      end
      info[p] = d
    end

    -- The joined rows, one at a time: a row of the first table goes through every step before
    -- the next is taken, in one scratch row that each step puts its table's columns in. put gets
    -- a copy, its own, and says whether it has enough.
    return function(put)
      local scratch, stopped = {}, false
      local first_rows, first_streamed = table_rows(1, order[1])
      local feed = function() -- the last step's: WHERE's terms after a RIGHT or FULL JOIN
        if #final == 0 or all_true(final, scratch) then
          local row = {}
          for i = 1, width do
            row[i] = scratch[i]
          end
          stopped = put(row) or false
        end
      end
      local finish = function() end -- the rows of a RIGHT or FULL JOIN that met none
      for p = n, 2, -1 do
        local after, after_finish = feed, finish
        local st, j = steps[p], order[p]
        local sc = scopes[j]
        local off, ncol = sc.offset, #sc.def.columns
        local rest, post, keys = st.rest, st.post, st.keys
        local nkeys = #keys
        local function emit()
          if all_true(post, scratch) then
            after()
          end
        end
        -- The probe key of a row: nil when a value is NULL, or an array with a NULL element.
        local keyfns, kbuf = {}, {}
        for i, k in ipairs(keys) do
          keyfns[i] = k.keyfn
        end
        local function key_of(row, side)
          if nkeys == 1 then
            -- One key is the hash's itself: a number, or a string that is there already.
            local k = keys[1]
            local v = (apply(k.aff, k[side](row), NULL))
            if v == NULL or type(v) == "table" and T.equals_none(v) then
              return nil
            end
            kbuf[1] = v
            if keyfns[1] and type(v) == "string" then
              v = keyfns[1](v)
            end
            local key = T.key(v)
            return key == key and key or NAN
          end
          for i = 1, nkeys do
            local k = keys[i]
            local v = (apply(k.aff, k[side](row), NULL))
            if v == NULL or type(v) == "table" and T.equals_none(v) then
              return nil
            end
            kbuf[i] = v
          end
          return T.tuple_key(kbuf, nkeys, keyfns)
        end

        -- Text beside a date/time value or an array is read as its type, so the keys of two such
        -- values differ though they may be equal: which keys hold texts (1) and such values (2)
        -- of the joined table, and whether the key in kbuf meets the other kind. So do values
        -- with a time zone and without (T.meets_other; zones: which ones hold each key).
        local kinds
        local function see(set)
          for i = 1, nkeys do
            local v = kbuf[i]
            local kind = type(v) == "string" and 1 or T.reads_text(v) and 2
            if kind then
              set[kind][i] = true
              local zone = T.zone_kind(v)
              if zone then
                set.zones[i] = set.zones[i] or {}
                set.zones[i][zone] = true
              end
            end
          end
        end
        local function mixed(set)
          for i = 1, nkeys do
            local v = kbuf[i]
            local t = type(v)
            if t == "string" and set[2][i] or t == "table" and set[1][i] and T.reads_text(v) then
              return true
            elseif t == "table" and set.zones[i] and T.meets_other(v, set.zones[i]) then
              return true
            end
          end
          return false
        end
        -- Then the rows are compared one by one: the positions of those that match.
        local function same_keys(l, r)
          for _, k in ipairs(keys) do
            local a, b = k.l(l), k.r(r)
            if T.equals_none(a) or T.equals_none(b) then
              return false
            end
            a, b = apply(k.aff, a, b)
            if T.compare(a, b, k.cmp) ~= 0 then
              return false
            end
          end
          return true
        end
        local function compared(l, n_rows, at)
          local found = {}
          for ri = 1, n_rows do
            if same_keys(l, at(ri)) then
              found[#found + 1] = ri
            end
          end
          return found
        end

        -- The step with its table in parts on disk (partjoin.lua), when work_mem has no room.
        local late
        local function in_parts(mem, a_row)
          local places, cids = {}, {}
          for q = 1, p - 1 do
            local b = scopes[order[q]]
            for i = 1, #b.def.columns do
              if not b.columns or b.columns[i] then
                places[#places + 1] = b.offset + i
              end
            end
          end
          for cid in pairs(sc.columns) do
            cids[#cids + 1] = cid
          end
          kinds = { {}, {}, zones = {} }
          return require("flatql.partjoin").new({
            mem = mem,
            parts = require("flatql.partjoin").parts_for(a_row * count(sc), mem),
            scratch = scratch,
            before = places,
            cids = cids,
            off = off,
            width = width,
            key_of = function(row, side)
              local k = key_of(row, side)
              if k and side == "r" then
                see(kinds)
              end
              return k
            end,
            odd = function()
              return mixed(kinds)
            end,
            same = same_keys,
            passes = function()
              return all_true(rest, scratch)
            end,
            left = sc.left,
            right = sc.right,
            emit = emit,
            stopped = function()
              return stopped
            end,
          })
        end

        local lateral = sc.lateral
        local ix = not lateral and key_index(st, sc)
        local rrows, buckets
        local nrows = 0 -- how many of the table, and one of them:
        local function row_at(ri) ---@type fun(ri: integer): table
          return rrows[ri]
        end
        if lateral then
          rrows = {}
        elseif not ix then
          local streamed
          rrows, streamed = table_rows(p, j)
          if streamed then
            local release
            local whole = nkeys == 0 or sc.partition or p == 2 and scopes[order[1]].partition
            local mem = not whole and spill.account(session) or nil
            local taken
            nrows, row_at, release, taken = held(rrows --[[@as function]], st.pre, sc.columns, mem)
            if mem and taken then
              late = in_parts(mem, taken / nrows)
              for ri = 1, nrows do
                late.table_row(ri, row_at(ri))
              end
              release()
              mem.used = mem.used - taken
              for r in rrows do
                if all_true_pre(st.pre, r) then
                  nrows = nrows + 1
                  late.table_row(nrows, r)
                end
              end
              nrows = 0
            end
            session.hashed = session.hashed or {}
            session.hashed[{
              release = function()
                release()
                buckets = nil
              end,
            }] =
              true
          else
            nrows = #rrows
          end
          -- The hash of the table's rows, kept while the statement runs (executor M.run
          -- drops it at the end: session.hashed) and nothing writes the table, when it
          -- depends on nothing else (no filter of its own, each key a column): a recursive
          -- CTE's step, a correlated subquery, run the join again for each row.
          local store, hc = sc.store, st.hash
          local cacheable = nkeys > 0 and st.bare_keys and #st.pre == 0 and not streamed
          if
            cacheable
            and hc
            and hc.run == session.runs
            and hc.rows == rrows
            and hc.n == nrows
            and hc.writes == store.writes
          then
            buckets, kinds = hc.buckets, hc.kinds
          elseif nkeys > 0 and not late then
            buckets, kinds = {}, { {}, {}, zones = {} }
            for ri = 1, nrows do
              local k = key_of(row_at(ri), "r")
              if k then
                see(kinds)
                -- (a row's number; a list of them from the second on)
                local b = buckets[k]
                if not b then
                  buckets[k] = ri
                elseif type(b) == "number" then
                  buckets[k] = { b, ri }
                else
                  b[#b + 1] = ri
                end
              end
            end
            if cacheable then
              st.hash = {
                run = session.runs,
                rows = rrows,
                n = nrows,
                writes = store.writes,
                buckets = buckets,
                kinds = kinds,
              }
              session.hashed = session.hashed or {}
              session.hashed[st] = true
            end
          end
        end
        local matched = sc.right and not lateral and {} or nil
        -- The partitions of the rows before (of the first table) and of this table's.
        local first = scopes[order[1]]
        local lsc = p == 2 and first.partition and first or nil
        local lof, lparts = nil, nil
        if lsc then
          lof, lparts = partitions_of(lsc, first_rows, 0)
        end
        local rof, rparts = nil, nil
        if sc.partition then
          rof, rparts = partitions_of(sc, rrows, 0)
        end
        local all = {}
        if not ix and not buckets and not lateral then
          for ri = 1, nrows do
            all[ri] = ri
          end
        end
        local function try(r)
          for i = 1, ncol do
            scratch[off + i] = r[i]
          end
          if not all_true(rest, scratch) then
            return false
          end
          emit()
          return true
        end
        -- (li: the number of the first table's row, to its partition)
        feed = function(li)
          local found = false
          local met = rof and {} -- the partitions with a match
          if lateral then
            for _, r in ipairs(lateral.rows(scratch)) do
              found = try(r) or found
              if stopped then
                return
              end
            end
          elseif ix then
            local v = (apply(keys[1].aff, keys[1].l(scratch), NULL))
            if T.equals_none(v) then
              found = false -- nothing equals NULL
            elseif index.misses(ix, 1, v) then
              local list = sc.store.rows
              local function at(ri)
                return list[ri]
              end
              for _, ri in ipairs(compared(scratch, #list, at)) do
                found = try(list[ri]) or found
                if stopped then
                  return
                end
              end
            elseif ix.map and #ix.cols == 1 then
              local r = ix.map[T.tuple_key({ v }, 1, ix.keyfns)]
              if r and try(r) then
                found = true
              end
            elseif not ix.ordered then
              for _, r in ipairs(index.find(sc.store, ix, { v })) do
                found = try(r) or found
                if stopped then
                  return
                end
              end
            else
              -- An ordered index's rows of one first value: in the table's order when
              -- it is alone, else by the next terms: put in the table's order.
              local list, lo, hi = index.scan(sc.store, ix, { v })
              local rs = {}
              for i = lo, hi do
                rs[#rs + 1] = list[i]
              end
              if #ix.cols > 1 then
                index.table_order(sc.store, rs)
              end
              for _, r in ipairs(rs) do
                found = try(r) or found
                if stopped then
                  return
                end
              end
            end
          else
            local cands
            if buckets then
              local k = key_of(scratch, "l")
              cands = k and (mixed(kinds) and compared(scratch, nrows, row_at) or buckets[k])
            else
              cands = all
            end
            local one = type(cands) == "number" and cands or nil
            cands = one and ONE or cands or {}
            for i = 1, #cands do
              local ri = one or cands[i]
              if try(row_at(ri)) then
                found = true
                if met and rof then
                  met[rof[ri]] = true
                end
                if matched and lof then
                  matched[ri] = matched[ri] or {}
                  matched[ri][lof[li]] = true
                elseif matched then
                  matched[ri] = true
                end
              end
              if stopped then
                return
              end
            end
          end
          if met and rparts and sc.left then
            for g, some in ipairs(rparts) do
              if not met[g] then
                for i = 1, ncol do
                  scratch[off + i] = NULL
                  if sc.parted[i] then
                    scratch[off + i] = some[i] -- (which may be false)
                  end
                end
                emit()
                if stopped then
                  return
                end
              end
            end
          end
          if not found and sc.left and not met then
            for i = 1, ncol do
              scratch[off + i] = NULL
            end
            emit()
          end
        end
        if late then
          feed = function()
            late.row()
          end
        end
        finish = function()
          if late then
            late.finish()
            if stopped then
              return
            end
          elseif matched then
            local loff = lsc and lsc.offset or 0
            for g, some in ipairs(lparts or { {} }) do
              for ri = 1, nrows do
                local m = matched[ri]
                if not m or lof and not m[g] then
                  local r = row_at(ri)
                  -- The tables before are NULL (those after are filled in later), but a
                  -- partition's columns.
                  for i = 1, width do
                    scratch[i] = NULL
                  end
                  for _, cid in ipairs(lsc and lsc.partition or {}) do
                    scratch[loff + cid] = some[cid]
                  end
                  for i = 1, ncol do
                    scratch[off + i] = r[i]
                  end
                  emit()
                  if stopped then
                    return
                  end
                end
              end
            end
          end
          after_finish()
        end
      end
      local off, ncol = scopes[order[1]].offset, #scopes[order[1]].def.columns
      if first_streamed then
        local pre = steps[1].pre
        for r in first_rows do
          if all_true_pre(pre, r) then
            for i = 1, ncol do
              scratch[off + i] = r[i]
            end
            feed(0) -- (no partition: not streamed)
            if stopped then
              return
            end
          end
        end
      else
        for li, r in
          ipairs(first_rows --[[@as table[] ]])
        do
          for i = 1, ncol do
            scratch[off + i] = r[i]
          end
          feed(li)
          if stopped then
            return
          end
        end
      end
      finish()
    end,
      info
  end

  local plans, infos = {}, {}
  local function planned()
    local order = join_order(scopes, terms, outer)
    local key = table.concat(order, ",")
    local run = plans[key]
    if not run then
      run, infos[key] = build(order)
      plans[key] = run
    end
    return run, infos[key]
  end
  return function(put)
    planned()(put)
  end, function()
    return select(2, planned())
  end
end

return M
