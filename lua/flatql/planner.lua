-- The planner (ARCHITECTURE.md#a-statement): names resolved as SQLite's resolve.c does,
-- expressions compiled into closures over a row, and a SELECT turned into a plan that the
-- executor runs. A row is an array of values by column (cid, from 1); in an aggregate
-- query, the row an expression sees is the group's row followed by the aggregates' results.
--
-- A compiled expression is a table: f(row) -> value, and what comparisons need of it:
-- aff (its affinity: "numeric", "text", "blob" or nil), coll (a collation descriptor) and
-- explicit (the collation comes from COLLATE); const and value when it does not depend on
-- the row; cid and name for a column.
local M = {}

local E = require("flatql.error")
local T = require("flatql.types")
local U8 = require("flatql.utf8util")
local pattern = require("flatql.pattern")
local realm = require("flatql.realm")
local sort = require("flatql.sort")
local lower = require("flatql.catalog").lower

local NULL = T.NULL
local truth, compare = T.truth, T.compare

-- A column's affinity in comparisons (datatype3.html, 4.2): ANY and BLOB columns convert
-- nothing (SQLite's BLOB affinity); BOOLEAN acts as a number (design 13.10); a JSON column
-- reads text that is JSON as JSON (design 13.11).
local AFFINITY = {
  INTEGER = "numeric",
  REAL = "numeric",
  NUMERIC = "numeric",
  BOOLEAN = "numeric",
  JSON = "json",
  TEXT = "text",
  BLOB = "blob",
  ANY = "blob",
}
M.AFFINITY = AFFINITY

local function const(v)
  return {
    f = function()
      return v
    end,
    const = true,
    value = v,
  }
end

-- Affinities and collations of comparisons ----------------------------------------------

-- sqlite3CompareAffinity (expr.c): both sides have one -> numeric if either is, else none;
-- else the one there is.
local COMPARISON =
  { ["="] = true, ["!="] = true, ["<"] = true, ["<="] = true, [">"] = true, [">="] = true }

local function compare_affinity(a, b)
  if a and b then
    if a == "numeric" or b == "numeric" then
      return "numeric"
    elseif a == "json" or b == "json" then
      return "json"
    end
    return nil
  end
  return a or b
end
M.compare_affinity = compare_affinity

-- applyNumericAffinity (vdbe.c): text that is a number, all of it, becomes that number.
local function numeric_aff(v)
  if type(v) ~= "string" then
    return v
  end
  local r, full, _, nonint = T.atof(v)
  if not full then
    return v
  end
  if not nonint then
    local i, rc = T.atoi(v)
    if rc == 0 then
      return i
    end
  end
  return T.real(r)
end

local function text_aff(v)
  local t = type(v)
  if t == "number" or t == "boolean" or T.is_real(v) then
    return T.totext(v)
  end
  return v
end

-- JSON affinity (design 13.11): text that is JSON compares as JSON.
local function json_aff(v)
  if type(v) == "string" then
    return T.parse_json(v) or v
  end
  return v
end

local function apply(aff, a, b)
  if aff == "numeric" then
    return numeric_aff(a), numeric_aff(b)
  elseif aff == "text" then
    return text_aff(a), text_aff(b)
  elseif aff == "json" then
    return json_aff(a), json_aff(b)
  end
  return a, b
end
M.apply_affinity = apply

-- sqlite3BinaryCompareCollSeq (expr.c): an explicit COLLATE on the left, then on the right,
-- then the left column's, then the right one's.
-- A column has a collation even when it declares none (BINARY, nil here): it wins over
-- the right side's (expr.c sqlite3ExprCollSeq).
local function collation(l, r)
  if l.explicit then
    return l.coll
  elseif r.explicit then
    return r.coll
  elseif l.coll or l.column then
    return l.coll
  end
  return r.coll
end
M.collation = collation

local function cmpfn(coll)
  return coll and coll.compare or nil
end

-- The text of a value for string functions and LIKE: a blob's bytes, else its text.
---@return string
local function text(v)
  if T.is_blob(v) then
    return v.s
  end
  return T.totext(v) --[[@as string]]
end

-- Names ------------------------------------------------------------------------------

-- Whether a qualifier (schema?, table) names the scope's table: its alias when it has one,
-- else its name (resolve.c lookupName).
local function scope_matches(scope, schema, tname)
  if schema and lower(schema) ~= scope.schema then
    return false
  end
  local visible = scope.alias or scope.def.name
  return lower(visible) == lower(tname)
end
M.scope_matches = scope_matches

local function qualified(e)
  local parts = {}
  for _, p in ipairs({ e.schema or false, e.table or false, e.name }) do
    if p then
      parts[#parts + 1] = p
    end
  end
  return table.concat(parts, ".")
end

local ORDINAL_SUFFIX = { "st", "nd", "rd" }
local function ordinal(n)
  local suffix = "th"
  if n % 100 < 11 or n % 100 > 13 then
    suffix = ORDINAL_SUFFIX[n % 10] or "th"
  end
  return n .. suffix
end

local compile

-- A column of a table of FROM: its value at the table's offset in the row (the tables'
-- columns side by side, design 14.5). cx.used, when there is one, collects the tables an
-- expression reads.
local function colref(scope, cid, cx)
  local col = scope.def.columns[cid]
  if cx and cx.used then
    cx.used[scope.index] = true
  end
  local at = scope.offset + cid
  return {
    f = function(row)
      return row[at]
    end,
    aff = AFFINITY[col.affinity],
    coll = col.collation and scope.realm:collation(col.collation) or nil,
    cid = cid,
    src = scope.index,
    name = col.name,
    column = true,
  }
end

-- resolve.c lookupName over the tables of FROM: a name in two tables is ambiguous, unless
-- the second joins it by USING (or NATURAL): then an INNER or LEFT JOIN takes the left
-- table's column, a RIGHT JOIN the right one's, a FULL JOIN coalesce() of both.
local function lookup_name(e, cx)
  local lname = lower(e.name)
  local cnt, fj = 0, nil
  local msc, mcid ---@type table, integer
  for _, sc in ipairs(cx.scopes) do
    if not e.table or scope_matches(sc, e.schema, e.table) then
      local cid = sc.def.by_name[lname]
      if cid then
        local skip = false
        if cnt > 0 then
          if not (sc.using_set and sc.using_set[lname]) then
            fj = nil -- ambiguous
          elseif not sc.right then
            skip = true -- INNER or LEFT JOIN: the left-most table
          elseif not sc.left then
            cnt, fj = 0, nil -- RIGHT JOIN: the right-most table
          else
            fj = fj or {}
            fj[#fj + 1] = { kind = "colref", src = msc.index, cid = mcid }
          end
        end
        if not skip then
          cnt = cnt + 1
          msc, mcid = sc, cid
        end
      end
    end
  end
  if cnt == 1 then
    return colref(msc, mcid, cx)
  elseif cnt > 1 then
    if fj and #fj == cnt - 1 then
      fj[#fj + 1] = { kind = "colref", src = msc.index, cid = mcid }
      local x = compile({ kind = "call", name = "coalesce", args = fj, defer = true }, cx)
      x.name = msc.def.columns[mcid].name
      return x
    end
    E.raise("ERROR", "ambiguous column name: %s", qualified(e))
  end
  return nil
end

local function resolve_column(e, cx)
  local found = lookup_name(e, cx)
  if found then
    return found
  end
  if not e.table then
    -- A result column's alias (WHERE, GROUP BY, HAVING; resolve.c resolveAlias).
    local alias = cx.aliases and cx.aliases[lower(e.name)]
    if alias and not alias.busy then
      alias.busy = true
      local ok, x = pcall(compile, alias.ast, cx)
      alias.busy = false
      if not ok then
        error(x, 0)
      end
      return x
    end
    -- A double-quoted name that is no column is a string (DQS, SQLite's default).
    if e.quoted == '"' then
      return const(e.name)
    end
    -- TRUE and FALSE are names first, then booleans (resolve.c:760, design 13.10).
    if not e.quoted then
      local l = lower(e.name)
      if l == "true" then
        return const(true)
      elseif l == "false" then
        return const(false)
      end
    end
  end
  if cx.default_of then
    E.raise("ERROR", "default value of column [%s] is not constant", cx.default_of)
  end
  E.raise("ERROR", "no such column: %s", qualified(e))
end

-- Expressions ------------------------------------------------------------------------

local function fold(x, f)
  -- An expression of constants is computed once (keeping its affinity and collation).
  if x.const then
    local c = const(f(nil))
    c.aff, c.coll, c.explicit = x.aff, x.coll, x.explicit
    return c
  end
  return x
end

local function comparison(op, l, r)
  local aff, coll = compare_affinity(l.aff, r.aff), cmpfn(collation(l, r))
  local lf, rf = l.f, r.f
  local test
  if op == "=" then
    test = function(c)
      return c == 0
    end
  elseif op == "!=" then
    test = function(c)
      return c ~= 0
    end
  elseif op == "<" then
    test = function(c)
      return c < 0
    end
  elseif op == "<=" then
    test = function(c)
      return c <= 0
    end
  elseif op == ">" then
    test = function(c)
      return c > 0
    end
  else
    test = function(c)
      return c >= 0
    end
  end
  local x = {
    f = function(row)
      local a, b = lf(row), rf(row)
      if a == NULL or b == NULL then
        return NULL
      end
      a, b = apply(aff, a, b)
      return test(compare(a, b, coll)) and 1 or 0
    end,
    const = l.const and r.const,
  }
  return fold(x, x.f)
end

-- Row values ---------------------------------------------------------------------------

local function vector_items(e, cx)
  if e.kind ~= "vector" then
    return nil
  end
  local xs = {}
  for i, a in ipairs(e.list) do
    if a.kind == "vector" then
      E.raise("ERROR", "row value misused")
    end
    xs[i] = compile(a, cx)
  end
  return xs
end

-- A comparison of two row values (codeVectorCompare, expr.c:764): = and != element by
-- element as AND; <, <=, >, >= by the first elements that differ, NULL when one of those
-- is NULL; IS / IS NOT with NULL equal to NULL. Each pair compares with its own affinity
-- and collation.
local function vector_compare(op, ls, rs)
  local n = #ls
  if #rs ~= n then
    E.raise("ERROR", "row value misused")
  end
  local lf, rf, affs, colls = {}, {}, {}, {}
  local allconst = true
  for i = 1, n do
    lf[i], rf[i] = ls[i].f, rs[i].f
    affs[i] = compare_affinity(ls[i].aff, rs[i].aff)
    colls[i] = cmpfn(collation(ls[i], rs[i]))
    allconst = allconst and ls[i].const and rs[i].const
  end
  -- The comparison of pair i: nil when one side is NULL.
  local function cmp(i, row)
    local a, b = lf[i](row), rf[i](row)
    if a == NULL or b == NULL then
      return nil, a == b
    end
    a, b = apply(affs[i], a, b)
    return compare(a, b, colls[i])
  end
  local f
  if op == "is" or op == "is not" then
    local want = op == "is"
    f = function(row)
      for i = 1, n do
        local c, both_null = cmp(i, row)
        if not (c == 0 or both_null) then
          return want and 0 or 1
        end
      end
      return want and 1 or 0
    end
  elseif op == "=" or op == "!=" then
    local eq, ne = op == "=" and 1 or 0, op == "=" and 0 or 1
    f = function(row)
      local null = false
      for i = 1, n do
        local c = cmp(i, row)
        if c == nil then
          null = true
        elseif c ~= 0 then
          return ne
        end
      end
      if null then
        return NULL
      end
      return eq
    end
  else
    local test = ({
      ["<"] = function(c)
        return c < 0
      end,
      ["<="] = function(c)
        return c <= 0
      end,
      [">"] = function(c)
        return c > 0
      end,
      [">="] = function(c)
        return c >= 0
      end,
    })[op]
    f = function(row)
      for i = 1, n do
        local c = cmp(i, row)
        if c == nil then
          return NULL
        elseif c ~= 0 or i == n then
          return test(c) and 1 or 0
        end
      end
    end
  end
  local x = { f = f, const = allconst }
  return fold(x, x.f)
end

local function logical(op, l, r)
  local lf, rf = l.f, r.f
  local x
  if op == "AND" then
    x = {
      f = function(row)
        local a = truth(lf(row))
        if a == false then
          return 0
        end
        local b = truth(rf(row))
        if b == false then
          return 0
        elseif a == nil or b == nil then
          return NULL
        end
        return 1
      end,
    }
  else
    x = {
      f = function(row)
        local a = truth(lf(row))
        if a == true then
          return 1
        end
        local b = truth(rf(row))
        if b == true then
          return 1
        elseif a == nil or b == nil then
          return NULL
        end
        return 0
      end,
    }
  end
  x.const = l.const and r.const
  return fold(x, x.f)
end

-- The statement's time, for the date functions: the session's clock read once a statement
-- (sqlite3StmtCurrentTime), in milliseconds since 1970; executor.run forgets it.
local function now(session)
  return function()
    local t = session.now
    if not t then
      t = (session.clock or require("flatql.date").clock)()
      session.now = t
    end
    return t
  end
end

local function call(e, cx)
  local n = e.star and 0 or #e.args
  local lname = lower(e.name)
  if (lname == "iif" or lname == "if") and not e.star and not e.distinct then
    -- iif(c1, v1 [, c2, v2 ...] [, else]) is a CASE, its branches computed only when chosen
    -- (func.c INLINEFUNC_iif).
    if n < 2 then
      E.raise("ERROR", "wrong number of arguments to function %s()", e.name)
    end
    local node = { kind = "case", whens = {} }
    local k = 1
    while k + 1 <= n do
      node.whens[#node.whens + 1] = { when = e.args[k], ["then"] = e.args[k + 1] }
      k = k + 2
    end
    if k == n then
      node["else"] = e.args[n]
    end
    return compile(node, cx)
  end
  local kind, d = cx.realm:find_function(e.name, n)
  if e.star and lower(e.name) ~= "count" then
    E.raise("ERROR", "wrong number of arguments to function %s()", e.name)
  end
  if kind == "aggregate" then
    if cx.in_agg then
      E.raise("ERROR", "misuse of aggregate function %s()", e.name)
    elseif cx.clause == "group" then
      E.raise("ERROR", "aggregate functions are not allowed in the GROUP BY clause")
    elseif not cx.agg then
      E.raise("ERROR", "misuse of aggregate: %s()", e.name)
    end
    if e.distinct and n ~= 1 then
      E.raise("ERROR", "DISTINCT aggregates must have exactly one argument")
    end
    cx.in_agg = true
    local args = {}
    for i = 1, n do
      args[i] = compile(e.args[i], cx)
    end
    cx.in_agg = false
    local slots = cx.agg.slots
    local k = #slots + 1
    local coll = args[1] and args[1].coll
    -- f(x ORDER BY y): the rows' arguments kept and stepped in that order at the end
    -- (SQLite 3.44, select.c: the aggregate's ORDER BY).
    local order
    if e.order_by then
      cx.in_agg = true
      order = {}
      for i, o in ipairs(e.order_by) do
        local ox = compile(o.expr, cx)
        local desc = o.desc == true
        local nulls_first = not desc
        if o.nulls then
          nulls_first = o.nulls == "first"
        end
        order[i] = { x = ox, cmp = cmpfn(ox.coll), desc = desc, nulls_first = nulls_first }
      end
      cx.in_agg = false
    end
    slots[k] = {
      d = d,
      args = args,
      n = n,
      order = order,
      distinct = e.distinct,
      keyfns = coll and { coll.key } or nil,
      ctx = { types = T, name = e.name, collate = cmpfn(coll) },
      buf = {},
    }
    local at = cx.agg.base + k
    return {
      f = function(row)
        return row[at]
      end,
      aff = d.affinity,
    }
  end
  local args, fs, allconst = {}, {}, true
  -- The first argument with a collation (a column has BINARY at least; expr.c:5846).
  local coll, found = nil, false
  for i = 1, n do
    local a = compile(e.args[i], cx)
    args[i], fs[i] = a, a.f
    allconst = allconst and a.const
    if not found and (a.coll or a.column or a.explicit) then
      coll, found = a.coll, true
    end
  end
  local ctx =
    { types = T, name = e.name, collate = cmpfn(coll), now = cx.session and now(cx.session) }
  local buf = {}
  local x = {
    f = function(row)
      for i = 1, n do
        buf[i] = fs[i](row)
      end
      return realm.call(d, ctx, buf, n)
    end,
    const = allconst and d.deterministic,
    aff = d.affinity, -- "json" for a function that returns JSON (design 13.11)
  }
  if e.defer and args[1] then
    -- A coalesce() made for a FULL JOIN's USING column: its first column's affinity and
    -- collation (expr.c SQLITE_AFF_DEFER).
    x.aff, x.coll = args[1].aff, args[1].coll
  end
  return fold(x, x.f)
end

local function like(e, cx)
  local op = e.op
  if op == "REGEXP" or op == "MATCH" then
    E.raise("ERROR", "no such function: %s", op)
  end
  if op == "GLOB" and e.escape then
    E.raise("UNSUPPORTED", "GLOB ... ESCAPE is not supported")
  end
  local x, p = compile(e.expr, cx), compile(e.pattern, cx)
  local esc = e.escape and compile(e.escape, cx)
  local xf, pf, ef = x.f, p.f, esc and esc.f
  local neg = e.negated
  local match = op == "GLOB" and function(p_, s_)
    return pattern.glob(p_, s_)
  end or pattern.like
  local r = {
    f = function(row)
      local s, pat = xf(row), pf(row)
      local c
      if ef then
        local ev = ef(row)
        if ev == NULL then
          return NULL
        end
        local es = text(ev)
        if U8.length(es) ~= 1 then
          E.raise("ERROR", "ESCAPE expression must be a single character")
        end
        c = U8.read(es, 1)
      end
      if s == NULL or pat == NULL then
        return NULL
      end
      local m = match(text(pat), text(s), c)
      if neg then
        m = not m
      end
      return m and 1 or 0
    end,
    const = x.const and p.const and (not esc or esc.const),
  }
  return fold(r, r.f)
end

-- CASE (expr.c sqlite3ExprCodeTarget, TK_CASE): with a base, each WHEN is base = WHEN,
-- with that comparison's affinity and collation, the base computed once per row; without,
-- each WHEN is a truth value. No WHEN matching: ELSE, or NULL.
local function case(e, cx)
  local n = #e.whens
  local tests, thens = {}, {}
  local allconst = true
  local cur
  local base = e.base and compile(e.base, cx)
  local bf
  if base then
    allconst = base.const
    bf = base.f
    local v = { aff = base.aff, coll = base.coll, explicit = base.explicit, column = base.column }
    v.f = function()
      return cur
    end
    for i, w in ipairs(e.whens) do
      local wx = compile(w.when, cx)
      allconst = allconst and wx.const
      tests[i] = comparison("=", v, wx).f
    end
  else
    for i, w in ipairs(e.whens) do
      local wx = compile(w.when, cx)
      allconst = allconst and wx.const
      tests[i] = wx.f
    end
  end
  for i, w in ipairs(e.whens) do
    local tx = compile(w["then"], cx)
    allconst = allconst and tx.const
    thens[i] = tx.f
  end
  local ex = e["else"] and compile(e["else"], cx)
  local ef = ex and ex.f
  allconst = allconst and (not ex or ex.const)
  local r = {
    f = function(row)
      if bf then
        cur = bf(row)
      end
      for i = 1, n do
        if truth(tests[i](row)) then
          return thens[i](row)
        end
      end
      if ef then
        return ef(row)
      end
      return NULL
    end,
    const = allconst,
  }
  return fold(r, r.f)
end

local function inlist(e, cx)
  local ls = vector_items(e.expr, cx)
  if ls then
    -- (a, b) IN ((1, 2), (3, 4)): the equalities joined by OR.
    local r = const(0)
    for _, item in ipairs(e.list) do
      local rs = vector_items(item, cx)
      if not rs then
        E.raise("ERROR", "row value misused")
      end
      r = logical("OR", r, vector_compare("=", ls, rs))
    end
    if e.negated then
      return compile({ kind = "unary", op = "NOT", expr = { kind = "compiled", x = r } }, cx)
    end
    return r
  end
  local x = compile(e.expr, cx)
  local list = {}
  local allconst = x.const
  for i, a in ipairs(e.list) do
    local y = compile(a, cx)
    list[i] = y.f
    allconst = allconst and y.const
  end
  -- The left side's affinity and collation (expr.c exprINAffinity, sqlite3ExprCodeIN).
  local aff, coll = x.aff, cmpfn(x.coll)
  local xf, neg, n = x.f, e.negated, #list
  local r = {
    f = function(row)
      if n == 0 then
        return neg and 1 or 0
      end
      local v = xf(row)
      if v == NULL then
        return NULL
      end
      local null = false
      for i = 1, n do
        local w = list[i](row)
        if w == NULL then
          null = true
        else
          local a, b = apply(aff, v, w)
          if compare(a, b, coll) == 0 then
            return neg and 0 or 1
          end
        end
      end
      if null then
        return NULL
      end
      return neg and 1 or 0
    end,
    const = allconst,
  }
  return fold(r, r.f)
end

function compile(e, cx)
  local k = e.kind
  if k == "compiled" then
    return e.x
  elseif k == "vector" then
    E.raise("ERROR", "row value misused")
  elseif k == "case" then
    return case(e, cx)
  elseif k == "cast" then
    local x = compile(e.expr, cx)
    local f, name = x.f, e.type
    local decl = T.affinity(name)
    local r = {
      f = function(row)
        return T.cast(f(row), name)
      end,
      aff = AFFINITY[decl == "ANY" and "NUMERIC" or decl],
      -- A CAST keeps its operand's collation (expr.c sqlite3ExprCollSeq).
      coll = x.coll,
      explicit = x.explicit,
      column = x.column,
      const = x.const,
    }
    return fold(r, r.f)
  elseif k == "literal" then
    return const(e.value)
  elseif k == "param" then
    return const(cx.param(e))
  elseif k == "column" then
    return resolve_column(e, cx)
  elseif k == "colref" then
    return colref(cx.scopes[e.src or 1], e.cid, cx)
  elseif k == "unary" then
    local x = compile(e.expr, cx)
    local f = x.f
    if e.op == "+" then
      return x
    elseif e.op == "-" then
      return fold({
        f = function(row)
          return T.negate(f(row))
        end,
        const = x.const,
      }, function()
        return T.negate(f())
      end)
    end
    local r = {
      f = function(row)
        local t = truth(f(row))
        if t == nil then
          return NULL
        end
        return t and 0 or 1
      end,
      const = x.const,
    }
    return fold(r, r.f)
  elseif k == "binary" then
    local op = e.op
    if e.left.kind == "vector" or e.right.kind == "vector" then
      local ls, rs = vector_items(e.left, cx), vector_items(e.right, cx)
      if not (ls and rs) or not COMPARISON[op] then
        E.raise("ERROR", "row value misused")
      end
      return vector_compare(op, ls, rs)
    end
    local l, r = compile(e.left, cx), compile(e.right, cx)
    if op == "AND" or op == "OR" then
      return logical(op, l, r)
    elseif op == "||" then
      local lf, rf = l.f, r.f
      local x = {
        f = function(row)
          local a, b = lf(row), rf(row)
          if a == NULL or b == NULL then
            return NULL
          end
          return text(a) .. text(b)
        end,
        const = l.const and r.const,
      }
      return fold(x, x.f)
    elseif op == "->" or op == "->>" then
      -- json.c jsonExtractFunc with JSON_ABPATH: -> gives JSON, ->> an SQL value.
      local arrow, sql = require("flatql.json").arrow, op == "->>"
      local lf, rf = l.f, r.f
      local x = {
        f = function(row)
          return arrow(lf(row), rf(row), sql)
        end,
        const = l.const and r.const,
        aff = not sql and "json" or nil,
      }
      return fold(x, x.f)
    elseif op == "+" or op == "-" or op == "*" or op == "/" or op == "%" then
      local lf, rf = l.f, r.f
      local x = {
        f = function(row)
          return T.arith(op, lf(row), rf(row))
        end,
        const = l.const and r.const,
      }
      return fold(x, x.f)
    end
    return comparison(op, l, r)
  elseif k == "is" then
    if e.left.kind == "vector" or e.right.kind == "vector" then
      local ls, rs = vector_items(e.left, cx), vector_items(e.right, cx)
      if not (ls and rs) then
        E.raise("ERROR", "row value misused")
      end
      local want = not e.negated
      if e.distinct_from then
        want = not want
      end
      return vector_compare(want and "is" or "is not", ls, rs)
    end
    local l, r = compile(e.left, cx), compile(e.right, cx)
    local aff, coll = compare_affinity(l.aff, r.aff), cmpfn(collation(l, r))
    local lf, rf = l.f, r.f
    local want = not e.negated
    if e.distinct_from then
      want = not want -- IS DISTINCT FROM is IS NOT
    end
    local x = {
      f = function(row)
        local a, b = lf(row), rf(row)
        local same
        if a == NULL or b == NULL then
          same = a == b
        else
          a, b = apply(aff, a, b)
          same = compare(a, b, coll) == 0
        end
        return same == want and 1 or 0
      end,
      const = l.const and r.const,
    }
    return fold(x, x.f)
  elseif k == "isnull" then
    local x = compile(e.expr, cx)
    local f, neg = x.f, e.negated
    local r = {
      f = function(row)
        local isnull = f(row) == NULL
        return isnull ~= neg and 1 or 0
      end,
      const = x.const,
    }
    return fold(r, r.f)
  elseif k == "between" then
    if e.expr.kind == "vector" then
      -- (a, b) BETWEEN x AND y: x <= (a, b) AND (a, b) <= y, the row value computed twice.
      local both = {
        kind = "binary",
        op = "AND",
        left = { kind = "binary", op = ">=", left = e.expr, right = e.low },
        right = { kind = "binary", op = "<=", left = e.expr, right = e.high },
      }
      if e.negated then
        return compile({ kind = "unary", op = "NOT", expr = both }, cx)
      end
      return compile(both, cx)
    end
    local x, lo, hi = compile(e.expr, cx), compile(e.low, cx), compile(e.high, cx)
    -- x >= low AND x <= high, each comparison with its own affinity and collation.
    local v = { f = nil, aff = x.aff, coll = x.coll, explicit = x.explicit, column = x.column }
    local cur
    v.f = function()
      return cur
    end
    local ge, le = comparison(">=", v, lo), comparison("<=", v, hi)
    local both = logical("AND", ge, le)
    local xf, neg = x.f, e.negated
    local bf = both.f ---@type fun(row: table): flatql.Value
    local r = {
      f = function(row)
        cur = xf(row)
        local t = bf(row)
        if neg and t ~= NULL then
          return t == 1 and 0 or 1
        end
        return t
      end,
      const = x.const and lo.const and hi.const,
    }
    return fold(r, r.f)
  elseif k == "inlist" then
    return inlist(e, cx)
  elseif k == "like" then
    return like(e, cx)
  elseif k == "collate" then
    local x = compile(e.expr, cx)
    return {
      f = x.f,
      aff = x.aff,
      coll = cx.realm:collation(e.collation),
      explicit = true,
      const = x.const,
      value = x.value,
      cid = x.cid,
      name = x.name,
    }
  elseif k == "call" then
    return call(e, cx)
  end
  error("unknown expression " .. tostring(k))
end
M.compile = compile

---Whether an expression has an aggregate call (outside nested aggregates' arguments).
---@param e table
---@param rlm table the realm
---@return boolean
local function has_agg(e, rlm)
  if type(e) ~= "table" then
    return false
  end
  if e.kind == "call" then
    local n = e.star and 0 or #e.args
    local ok, kind = pcall(rlm.find_function, rlm, e.name, n)
    if ok and kind == "aggregate" then
      return true
    end
  end
  for _, key in ipairs({
    "expr",
    "left",
    "right",
    "low",
    "high",
    "pattern",
    "escape",
    "base",
    "else",
  }) do
    if e[key] and has_agg(e[key], rlm) then
      return true
    end
  end
  for _, key in ipairs({ "args", "list" }) do
    for _, a in ipairs(e[key] or {}) do
      if has_agg(a, rlm) then
        return true
      end
    end
  end
  for _, w in ipairs(e.whens or {}) do
    if has_agg(w.when, rlm) or has_agg(w["then"], rlm) then
      return true
    end
  end
  return false
end

---A context to compile expressions in.
---@param session table { dbs, realm }
---@param scope table? { def, schema, alias, store }
---@param param fun(e: table): flatql.Value
function M.context(session, scope, param)
  local scopes = {}
  if scope then
    scope.realm, scope.index, scope.offset = session.realm, 1, scope.offset or 0
    scopes[1] = scope
  end
  return { realm = session.realm, scopes = scopes, param = param, session = session }
end

---A column's DEFAULT value (NULL without one), compiled once per definition.
---@param session table { realm }
---@param def table
---@param cid integer
function M.default_value(session, def, cid)
  local col = def.columns[cid]
  if not col.default_sql then
    return NULL
  end
  if not col.default_x then
    local e = require("flatql.parser").parse("SELECT " .. col.default_sql)[1].columns[1].expr
    local cx = M.context(session, nil, function()
      return NULL
    end)
    cx.default_of = col.name
    col.default_x = compile(e, cx)
  end
  return col.default_x.f({})
end

---The value of a constant expression (LIMIT, OFFSET, VALUES, DEFAULT).
function M.value(e, cx)
  return compile(e, cx).f({})
end

---The rows an index can give for a WHERE, instead of a scan (design 14.4): a conjunct
---`column = constant` on the only column of a UNIQUE index (the PRIMARY KEY included),
---with the comparison's affinity and collation those of the index. nil when none applies.
---@return table[]? rows
function M.lookup(where, cx, store)
  if not where or not store or #store.idx == 0 then
    return nil
  end
  local function try(e)
    if e.kind == "binary" and e.op == "AND" then
      return try(e.left) or try(e.right)
    end
    if e.kind ~= "binary" or e.op ~= "=" then
      return nil
    end
    local l, r = compile(e.left, cx), compile(e.right, cx)
    if r.cid and l.const then
      l, r = r, l
    end
    if not (l.cid and r.const) then
      return nil
    end
    local coll = collation(l, r)
    local keyfn = coll and lower(coll.name) ~= "binary" and coll.key or nil
    for _, ix in ipairs(store.idx) do
      if #ix.cols == 1 and ix.cols[1] == l.cid and ix.keyfns[1] == keyfn then
        local _, v = apply(compare_affinity(l.aff, r.aff), NULL, r.value)
        if v == NULL then
          return {}
        end
        local row = ix.map[T.tuple_key({ v }, 1, ix.keyfns)]
        return { row }
      end
    end
    return nil
  end
  return try(where)
end

-- SELECT -----------------------------------------------------------------------------

-- Order of values for ORDER BY: NULLs first ascending, last descending, unless NULLS
-- FIRST / LAST says otherwise.
local function order_compare(terms)
  return function(a, b)
    for i, t in ipairs(terms) do
      local x, y = a[i], b[i]
      local c
      if x == NULL or y == NULL then
        if x == y then
          c = 0
        else
          c = (x == NULL) == t.nulls_first and -1 or 1
        end
      else
        c = compare(x, y, t.cmp)
        if t.desc then
          c = -c
        end
      end
      if c ~= 0 then
        return c
      end
    end
    return 0
  end
end

-- LIMIT and OFFSET must be integers (vdbe.c OP_MustBeInt): text that is a number counts,
-- a REAL only when it is integral.
local function limit_value(e, cx)
  local v = numeric_aff(M.value(e, cx))
  if type(v) == "boolean" then
    return v and 1 or 0
  elseif type(v) == "number" then
    return v
  elseif T.is_real(v) and v.n == math.floor(v.n) then
    return v.n
  end
  E.raise("MISMATCH", "datatype mismatch")
end

---Plan a SELECT: the names of its columns and a function giving its rows (arrays).
---@param session table { dbs, realm }
---@param s table the select statement
---@param param fun(e: table): flatql.Value
---@return table plan { names, run }
function M.select(session, s, param)
  local rlm = session.realm
  local cx = M.context(session, nil, param)
  local scopes = cx.scopes
  local ncols = 0
  for k, f in ipairs(s.from or {}) do
    local schema, def, store = session.dbs:find(f.schema, f.name)
    scopes[k] = {
      def = def,
      schema = schema,
      alias = f.alias,
      store = store,
      realm = rlm,
      index = k,
      offset = ncols,
      left = f.join == "left" or f.join == "full",
      right = f.join == "right" or f.join == "full",
      natural = f.natural,
      using = f.using,
      on = f.on,
    }
    ncols = ncols + #def.columns
  end
  local scope = scopes[1]
  local joins = #scopes > 1 and require("flatql.join")
  local using = joins and joins.prepare(scopes)

  -- Result columns, * expanded (select.c selectExpander).
  local cols = {}
  for _, c in ipairs(s.columns) do
    if c.star then
      if not scope then
        E.raise("ERROR", "no tables specified")
      end
      local seen = false
      for k, sc in ipairs(scopes) do
        if not c.table or scope_matches(sc, nil, c.table) then
          seen = true
          -- With a RIGHT or FULL JOIN after it, a USING column is the name (coalesce()).
          local right_after, later_using = false, {}
          for m = k + 1, #scopes do
            right_after = right_after or scopes[m].right
            for name in pairs(scopes[m].using_set or {}) do
              later_using[name] = true
            end
          end
          for cid, col in ipairs(sc.def.columns) do
            local lname = lower(col.name)
            local ast
            if not joins then
              ast = { kind = "colref", cid = cid }
            elseif not c.table and k > 1 and sc.using_set and sc.using_set[lname] then
              ast = nil -- the right table's USING column: once, from the left
            elseif not c.table and right_after and later_using[lname] then
              ast = { kind = "column", name = col.name }
            else
              local visible = sc.alias or sc.def.name
              ast = { kind = "column", schema = sc.schema, table = visible, name = col.name }
            end
            if ast then
              cols[#cols + 1] = { ast = ast, name = col.name }
            end
          end
        end
      end
      if not seen then
        E.raise("ERROR", "no such table: %s", c.table)
      end
    else
      cols[#cols + 1] = { ast = c.expr, alias = c.alias, text = c.text }
    end
  end
  local aliases = {}
  for i, c in ipairs(cols) do
    if c.alias and not aliases[lower(c.alias)] then
      aliases[lower(c.alias)] = { ast = c.ast, index = i }
    end
  end
  cx.aliases = aliases

  local is_agg = s.group_by ~= nil or s.having ~= nil
  for _, c in ipairs(cols) do
    is_agg = is_agg or has_agg(c.ast, rlm)
  end
  for _, o in ipairs(s.order_by or {}) do
    is_agg = is_agg or has_agg(o.expr, rlm)
  end

  cx.clause = "where"
  local where, joined
  if joins then
    joined = joins.plan(cx, s.where, using --[[@as table[][] ]])
  else
    where = s.where and compile(s.where, cx)
  end
  if is_agg then
    cx.agg = { slots = {}, base = ncols }
  end

  -- GROUP BY: expressions, result column numbers, aliases.
  local groups
  if s.group_by then
    cx.clause = "group"
    groups = {}
    for i, g in ipairs(s.group_by) do
      local ast = g
      if g.kind == "literal" and type(g.value) == "number" then
        if g.value < 1 or g.value > #cols then
          E.raise(
            "ERROR",
            "%s GROUP BY term out of range - should be between 1 and %d",
            ordinal(i),
            #cols
          )
        end
        ast = cols[g.value].ast
      end
      groups[i] = compile(ast, cx)
    end
  end

  cx.clause = "result"
  local names = {}
  for i, c in ipairs(cols) do
    c.x = compile(c.ast, cx)
    names[i] = c.alias or c.name or (c.ast.kind == "column" and c.x.name) or c.text
  end
  cx.clause = "having"
  local having = s.having and compile(s.having, cx)

  -- ORDER BY: result column numbers, aliases (first), expressions.
  local terms, keys = {}, {}
  cx.clause = "order"
  for i, o in ipairs(s.order_by or {}) do
    local e = o.expr
    local t = { desc = o.desc == true }
    if o.nulls then
      t.nulls_first = o.nulls == "first"
    else
      t.nulls_first = not t.desc
    end
    local base = e.kind == "collate" and e.expr or e
    if base.kind == "literal" and type(base.value) == "number" then
      if base.value < 1 or base.value > #cols then
        E.raise(
          "ERROR",
          "%s ORDER BY term out of range - should be between 1 and %d",
          ordinal(i),
          #cols
        )
      end
      t.col = base.value
    elseif base.kind == "column" and not base.table and aliases[lower(base.name)] then
      t.col = aliases[lower(base.name)].index
    end
    if t.col then
      local x = cols[t.col].x
      local coll = x.coll
      if e.kind == "collate" then
        coll = rlm:collation(e.collation)
      end
      t.cmp = cmpfn(coll)
    else
      local x = compile(e, cx)
      t.cmp, t.x = cmpfn(x.coll), x
    end
    terms[i] = t
    keys[i] = t
  end

  local lcx = M.context(session, nil, param)
  local limit = s.limit and limit_value(s.limit, lcx)
  local offset = s.offset and limit_value(s.offset, lcx) or 0
  if offset < 0 then
    offset = 0
  end
  if limit and limit < 0 then
    limit = nil ---@diagnostic disable-line: cast-local-type
  end

  local ncol = #cols
  local fs = {}
  for i, c in ipairs(cols) do
    fs[i] = c.x.f
  end
  local distinct_keyfns = {}
  for i, c in ipairs(cols) do
    distinct_keyfns[i] = c.x.coll and c.x.coll.key or false
  end

  local function emit(out, row)
    local vals = {}
    for i = 1, ncol do
      vals[i] = fs[i](row)
    end
    local k = {}
    for i, t in ipairs(terms) do
      if t.col then
        k[i] = vals[t.col]
      else
        k[i] = t.x.f(row)
      end
    end
    out[#out + 1] = { vals = vals, keys = k }
  end

  local function source()
    if not scope then
      return { {} }
    elseif joined then
      return joined()
    end
    return M.lookup(s.where, cx, scope.store) or scope.store.rows
  end

  local function run()
    local out = {}
    local rows = source()
    if not is_agg then
      -- Stop early when nothing reorders or removes rows.
      local stop = (#terms == 0 and not s.distinct and limit) and (limit + offset) or nil
      for _, row in ipairs(rows) do
        if not where or truth(where.f(row)) then
          emit(out, row)
          if stop and #out >= stop then
            break
          end
        end
      end
    else
      local slots = cx.agg.slots
      local minmax = #slots == 1
        and (slots[1].d.name == "min" or slots[1].d.name == "max")
        and not slots[1].order
      local gkeyfns = {}
      for i, g in ipairs(groups or {}) do
        gkeyfns[i] = g.coll and g.coll.key or false
      end
      local by, list = {}, {}
      local function new_group(gvals, row)
        local g = { vals = gvals, states = {}, seen = {}, pending = {}, rep = row }
        for k, slot in ipairs(slots) do
          g.states[k] = realm.init(slot.d, slot.ctx)
        end
        list[#list + 1] = g
        return g
      end
      for _, row in ipairs(rows) do
        if not where or truth(where.f(row)) then
          local gkey, gvals = "", nil
          if groups then
            gvals = {}
            for i, g in ipairs(groups) do
              gvals[i] = g.f(row)
            end
            gkey = T.tuple_key(gvals, #groups, gkeyfns)
          end
          local g = by[gkey]
          if not g then
            g = new_group(gvals, row)
            by[gkey] = g
          end
          for k, slot in ipairs(slots) do
            local buf = slot.buf
            for i = 1, slot.n do
              buf[i] = slot.args[i].f(row)
            end
            local skip = false
            if slot.distinct then
              local seen = g.seen[k] or {}
              g.seen[k] = seen
              local dk = T.tuple_key(buf, 1, slot.keyfns)
              skip = seen[dk] ~= nil
              seen[dk] = true
            end
            if not skip and slot.order then
              local args, okeys = {}, {}
              for i = 1, slot.n do
                args[i] = buf[i]
              end
              for i, o in ipairs(slot.order) do
                okeys[i] = o.x.f(row)
              end
              local pending = g.pending[k] or {}
              g.pending[k] = pending
              pending[#pending + 1] = { args = args, keys = okeys }
            elseif not skip then
              local st, chosen = realm.step(slot.d, slot.ctx, g.states[k], buf, slot.n)
              g.states[k] = st
              if minmax and chosen then
                g.rep, g.chosen = row, true
              end
            end
          end
          if not (minmax and g.chosen) then
            g.rep = row
          end
        end
      end
      if not groups and #list == 0 then
        local nulls = {}
        for i = 1, ncols do
          nulls[i] = NULL
        end
        new_group(nil, nulls)
      end
      if groups then
        local gterms = {}
        for i, g in ipairs(groups) do
          gterms[i] = { cmp = cmpfn(g.coll), nulls_first = true }
        end
        local cmp = order_compare(gterms)
        sort.sort(list, function(a, b)
          return cmp(a.vals, b.vals)
        end)
      end
      for _, g in ipairs(list) do
        local env = {}
        for i = 1, ncols do
          env[i] = g.rep[i]
        end
        for k, slot in ipairs(slots) do
          local pending = g.pending[k]
          if pending then
            local cmp = order_compare(slot.order)
            sort.sort(pending, function(a, b)
              return cmp(a.keys, b.keys)
            end)
            for _, p in ipairs(pending) do
              g.states[k] = realm.step(slot.d, slot.ctx, g.states[k], p.args, slot.n)
            end
          end
          env[ncols + k] = realm.final(slot.d, slot.ctx, g.states[k])
        end
        if not having or truth(having.f(env)) then
          emit(out, env)
        end
      end
    end
    if s.distinct then
      local seen, kept = {}, {}
      for _, r in ipairs(out) do
        local k = T.tuple_key(r.vals, ncol, distinct_keyfns)
        if not seen[k] then
          seen[k] = true
          kept[#kept + 1] = r
        end
      end
      out = kept
    end
    if #terms > 0 then
      local cmp = order_compare(keys)
      sort.sort(out, function(a, b)
        return cmp(a.keys, b.keys)
      end)
    end
    local result = {}
    local last = limit and (offset + limit) or #out
    for i = offset + 1, last < #out and last or #out do
      result[#result + 1] = out[i].vals
    end
    return result
  end

  return { names = names, run = run }
end

return M
