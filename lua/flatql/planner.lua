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
local eqp = require("flatql.eqp")
local T = require("flatql.types")
local U8 = require("flatql.utf8util")
local pattern = require("flatql.pattern")
local realm = require("flatql.realm")
local spill = require("flatql.spill")
local window = require("flatql.window")
local lower = require("flatql.catalog").lower
local unpack = rawget(_G, "unpack") or rawget(table, "unpack")
local index = require("flatql.index")
local distinct = require("flatql.distinct")
local paramtype = require("flatql.paramtype")
local usercast = require("flatql.usercast")
local collations = require("flatql.collation")
local overload = require("flatql.overload")
local xtype = require("flatql.xtype")

local NULL = T.NULL
local truth, compare = T.truth, T.compare

-- A column's affinity in comparisons (datatype3.html, 4.2): the numeric ones act as one, but
-- a decimal beside a REAL column is made a REAL (types.real_affinity), and text beside a
-- DECFLOAT one a DECFLOAT; ANY and BLOB columns convert
-- nothing (SQLite's BLOB affinity); BOOLEAN acts as a number (design 13.10); a JSON column
-- reads text that is JSON as JSON (design 13.11); a date/time column reads text as its
-- type's (PostgreSQL's unknown literal, given the column's type).
local AFFINITY = {
  INTEGER = "integer",
  REAL = "real",
  DECIMAL = "decimal",
  DECFLOAT = "decfloat",
  NUMERIC = "numeric",
  BOOLEAN = "numeric",
  JSON = "json",
  TEXT = "text",
  BLOB = "blob",
  ANY = "blob",
  DATE = "date",
  TIME = "time",
  TIMETZ = "timetz",
  TIMESTAMP = "timestamp",
  TIMESTAMPTZ = "timestamptz",
  INTERVAL = "interval",
  ARRAY = "array",
  MULTISET = "multiset",
  ROW = "row",
  OBJECT = "object",
  XML = "xml",
}
local DATETIME_AFF = {
  date = true,
  time = true,
  timetz = true,
  timestamp = true,
  timestamptz = true,
  interval = true,
}
M.DATETIME_AFF = DATETIME_AFF
local NUMERIC_AFF = { integer = true, real = true, decimal = true, numeric = true, decfloat = true }
M.AFFINITY = AFFINITY
M.ROWS = { row = true, object = true } -- the affinities of values with fields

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
  if a == "xml" or b == "xml" then
    T.no_xml()
  elseif a == "row" or b == "row" then
    return "row" -- (its fields compare as they are; a text beside one is read as its type)
  elseif a == "object" or b == "object" then
    return "object"
  end
  if a == "array" or b == "array" then
    if a == "multiset" or b == "multiset" then
      E.raise("ERROR", "an array cannot be compared with a multiset")
    end
    return "array" -- text beside one is read as its type (types.beside)
  elseif a == "multiset" or b == "multiset" then
    return "multiset"
  end
  local da, db = DATETIME_AFF[a], DATETIME_AFF[b]
  if da or db then
    -- Two date/time values compare as they are (one time line); text beside one reads as
    -- its type.
    if da and db then
      return nil
    end
    return da and a or b
  end
  if a == "decfloat" or b == "decfloat" then
    return "decfloat"
  elseif a == "real" or b == "real" then
    return "real"
  elseif a and b then
    if NUMERIC_AFF[a] or NUMERIC_AFF[b] then
      return "numeric"
    elseif a == "json" or b == "json" then
      return "json"
    end
    return nil
  end
  return a or b
end
M.compare_affinity = compare_affinity

-- The affinity of column i of a compound of these SELECTs: the first's that has one. Numeric
-- ones that differ are "decimal" (integers and decimals) or "numeric"; mixed: whether no one
-- type holds the column's values as they are (a SELECT without affinity, decimals with REALs,
-- DECFLOATs with others).
---@param cores table[]
---@param i integer
---@param n integer how many of them
---@return string? aff, boolean mixed
local function compound_affinity(cores, i, n)
  local aff, seen, none = nil, {}, false
  for k = 1, n do
    local a = cores[k].cols[i] and cores[k].cols[i].aff
    if a then
      aff = aff or a
      seen[a] = true
    else
      none = true
    end
  end
  if not aff or not NUMERIC_AFF[aff] then
    return aff, false
  elseif seen.decfloat and (none or next(seen, next(seen))) then
    return "decfloat", true
  elseif none then
    return next(seen, next(seen)) == nil and aff == "real" and aff or "numeric", true
  end
  seen[aff] = nil
  local other = next(seen)
  if not other then
    return aff, false
  end
  seen[aff] = true
  if seen.real or seen.numeric or not seen.decimal then
    return "numeric", seen.decimal == true
  end
  return "decimal", false
end

local numeric_aff, real_aff = T.numeric_affinity, T.real_affinity

local function text_aff(v)
  local t = type(v)
  if t == "number" or t == "boolean" or T.is_boxed(v) then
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

-- A date/time affinity: text read as the type (an error when it is none, as PostgreSQL's).
local function datetime_aff(kind, v)
  if type(v) == "string" then
    return require("flatql.datetime").parse(kind, v)
  end
  return v
end

local function apply(aff, a, b)
  if not DATETIME_AFF[aff] and (type(a) == "table" or type(b) == "table") then
    a, b = T.beside(a, b)
  end
  if aff == "real" then
    return real_aff(a), real_aff(b)
  elseif aff == "decfloat" then
    return T.decfloat_affinity(a), T.decfloat_affinity(b)
  elseif NUMERIC_AFF[aff] then
    return numeric_aff(a), numeric_aff(b)
  elseif aff == "text" then
    return text_aff(a), text_aff(b)
  elseif aff == "json" then
    return json_aff(a), json_aff(b)
  elseif DATETIME_AFF[aff] then
    a, b = datetime_aff(aff, a), datetime_aff(aff, b)
    return T.alike(a, b)
  elseif aff == "object" then
    return require("flatql.rowvalue").objects(a, b)
  end
  return a, b
end
M.apply_affinity = apply

-- The collation two sides are compared with (collation.lua).
local collation = collations.of
M.collation = collation

-- The collation of x IN (list): what x and all of the list have together.
local function list_collation(x, list)
  local coll, explicit = collations.merge(list)
  return collation(x, { coll = coll, explicit = explicit })
end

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

-- Whether a qualifier names the table a column of joins in parentheses came from (its
-- alias, else its name: select.c's ENAME_TAB names of an SF_NestedFrom subquery).
local function qual_matches(col, schema, tname)
  local q = col.qual
  return q ~= nil
    and lower(q.table) == lower(tname)
    and (not schema or (q.schema ~= nil and lower(schema) == q.schema))
end

-- The columns of a scope a name (and its qualifier) may be: one at most, but every
-- column of that name in joins in parentheses without an alias (resolve.c lookupName
-- counts each, so a name of two of their tables is ambiguous).
local function name_matches(sc, e, lname)
  local def = sc.def
  if not def.nested then
    if not e.table or scope_matches(sc, e.schema, e.table) then
      local cid = def.by_name[lname]
      return cid and { cid } or nil
    end
    return nil
  end
  local whole = e.table and sc.alias and scope_matches(sc, e.schema, e.table)
  local found
  for cid, col in ipairs(def.columns) do
    if
      lower(col.name) == lname and (not e.table or whole or qual_matches(col, e.schema, e.table))
    then
      found = found or {}
      found[#found + 1] = cid
    end
  end
  return found
end

M.name_matches = name_matches

-- The scope and the number of the table's column that column cid of a scope is (MATCH_RECOGNIZE's,
-- a polymorphic function's), { scope, cid }, or nil.
function M.origin_of(sc, cid)
  local from = sc.origin and sc.origin[cid]
  while from and from[1].base and from[2] > #from[1].from.columns do
    from = { from[1].base, from[2] }
  end
  return from
end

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
M.ordinal = ordinal

local compile, subquery, exists, in_select, lookup_name, grouping_term, grouping_ref
local grouping_call, returning
local search_cycle
local sample_where, sub_plan

-- Grouping sets ------------------------------------------------------------------------

-- The GROUP BY term an expression is (its number), or nil: the same text (dump_expr), or
-- the same column of the same table (PostgreSQL's equal() after resolution). Literals and
-- parameters are no term.
function grouping_term(e, cx)
  local gs = cx.gsets
  local k = e.kind
  if k == "literal" or k == "param" or k == "compiled" or not gs then
    return nil
  end
  if cx.session and cx.session.renaming then
    -- ALTER TABLE ... RENAME notes the names an expression reads as it compiles: so it
    -- compiles, as it would without grouping sets.
    local noting = gs.noting
    gs.noting = true
    local ok, err = pcall(compile, e, cx)
    gs.noting = noting
    if not ok then
      error(err, 0)
    end
  end
  local dump = require("flatql.parser").dump_expr
  local ok, mine = pcall(dump, e)
  for i, ast in ipairs(gs.asts) do
    local ok2, t2 = pcall(dump, ast)
    if ok and ok2 and mine == t2 then
      return i
    end
  end
  if k == "column" then
    local x = lookup_name(e, cx)
    if x and x.cid then
      for i, gx in ipairs(gs.xs) do
        if gx.cid == x.cid and gx.src == x.src and not gx.outer then
          return i
        end
      end
    end
  end
  return nil
end

-- A GROUP BY term's value in a row of grouping sets: the group's, NULL when the row's set
-- does not have the term (PostgreSQL nodeAgg.c prepare_projection_slot).
function grouping_ref(gs, gi)
  local gx = gs.xs[gi]
  return {
    f = function(row)
      local g = row.gs
      if g then
        return g[gi]
      end
      return NULL
    end,
    aff = gx.aff,
    coll = gx.coll,
    xtype = gx.xtype,
    name = gx.name,
    type = gx.type,
    column = gx.column,
    explicit = gx.explicit,
  }
end

-- A column of a table of FROM: its value at the table's offset in the row (the tables'
-- columns side by side, design 14.5). cx.used, when there is one, collects the tables an
-- expression reads. With env, a column of an outer query: read from the outer row that
-- the subquery is computed for (env.row, set by the subquery's expression).
local function colref(scope, cid, cx, env)
  local col = scope.def.columns[cid]
  if cx and cx.used then
    cx.used[scope.index] = true
  end
  if scope.columns then
    scope.columns[cid] = true -- (what M.scanned reads)
  end
  local at = scope.offset + cid
  local f
  if env then
    f = function()
      return env.row[at]
    end
  else
    f = function(row)
      return row[at]
    end
  end
  local xt = col.xtype and not col.xtype.missing and col.xtype or nil
  return {
    f = f,
    aff = AFFINITY[col.affinity],
    t = (col.affinity == "ROW" or col.affinity == "OBJECT") and col.domain and col.domain.key
      or col.affinity == "ROW" and overload.designator(cx and cx.session, col.type)
      or (col.affinity == "ROW" or col.affinity == "OBJECT") and col.meta and overload.of_column(
        cx and cx.session,
        col.meta
      )
      or nil,
    -- A data type that orders its values does so over the column's collation (16.10).
    coll = xt and xt.coll or col.undetermined or collations.of_column(scope.realm, col),
    xtype = xt,
    cid = cid,
    src = scope.index,
    name = col.name,
    -- its declared type (a view's columns show it: select.c:2040); an array's of a domain its base
    type = col.domain and col.domain.composite and not col.domain.key and col.domain.base
      or col.domain and not col.domain.key and cx and cx.session and require("flatql.usercharset").column_type(
        cx.session,
        col.domain,
        col.type
      )
      or col.type,
    meta = col.meta, -- (overload.lua type_of)
    distinct = col.domain and col.domain.key and col.domain or nil,
    column = true,
    outer = env ~= nil or nil, -- an outer query's column
  }
end

-- resolve.c lookupName over the tables of FROM: a name in two tables is ambiguous, unless
-- the second joins it by USING (or NATURAL): then an INNER or LEFT JOIN takes the left
-- table's column, a RIGHT JOIN the right one's, a FULL JOIN coalesce() of both.
function lookup_name(e, cx, env)
  local lname = lower(e.name)
  if e.table and not e.schema then
    -- j.x of JOIN ... USING (x) AS j: x as the join's tables up to it give it unqualified.
    local lt = lower(e.table)
    for k, sc in ipairs(cx.scopes) do
      local ua = sc.from and sc.from.using_alias
      if ua and lower(ua) == lt then
        if not (sc.using_set and sc.using_set[lname]) then
          E.raise("ERROR", "no such column: %s", qualified(e))
        end
        local sub = setmetatable({ scopes = { unpack(cx.scopes, 1, k) } }, { __index = cx })
        return lookup_name({ kind = "column", name = e.name }, sub, env)
      end
    end
  end
  local cnt, fj = 0, nil
  local msc, mcid ---@type table, integer
  for _, sc in ipairs(cx.scopes) do
    -- An upsert's excluded. only by that name, and only when no table of FROM has it
    -- (resolve.c lookupName: pUpsert when cnt==0, so a table named excluded wins). The
    -- target of an UPDATE ... FROM not from FROM's ON clauses (parse.y:1025 makes those
    -- tables a subquery).
    local visible = (not sc.qualified_only or (e.table and cnt == 0))
      and not (sc.target and cx.in_on)
    if sc.hidden then
      -- A MERGE's table a WHEN clause may not read: the target in NOT MATCHED [BY
      -- TARGET], the source in NOT MATCHED BY SOURCE (parse_merge.c
      -- setNamespaceForMergeWhen; parse_relation.c errorMissingRTE).
      if e.table and scope_matches(sc, e.schema, e.table) then
        E.raise("ERROR", 'invalid reference to FROM-clause entry for table "%s"', e.table)
      end
      visible = false
    end
    for _, cid in ipairs(visible and name_matches(sc, e, lname) or {}) do
      do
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
            fj[#fj + 1] = { kind = "colref", scope = msc, cid = mcid, env = env }
          end
        end
        if not skip then
          cnt = cnt + 1
          msc, mcid = sc, cid
        end
      end
    end
  end
  local rn = cnt > 0 and cx.session and cx.session.renaming
  if rn then -- ALTER TABLE ... RENAME notes the names it renames (rename.lua)
    local base = msc.base
    local from = M.origin_of(msc, mcid)
    if from and msc.def.ptf then
      rn.column(e, from[1], from[2]) -- (its qualifier is that table's name)
    elseif from then
      rn.column({ kind = "column", name = e.name, tok = e.tok }, from[1], from[2])
    elseif base and mcid > #msc.from.columns then
      -- A column of a table with AS alias (columns) that the list leaves its name: the
      -- table's own.
      rn.column(e, base, mcid)
    else
      rn.column(e, msc, mcid)
    end
  end
  if cnt == 1 then
    return colref(msc, mcid, cx, env)
  elseif cnt > 1 then
    if fj and #fj == cnt - 1 then
      fj[#fj + 1] = { kind = "colref", scope = msc, cid = mcid, env = env }
      local x = compile({ kind = "call", name = "coalesce", args = fj, defer = true }, cx)
      x.name = msc.def.columns[mcid].name
      x.using = fj -- (nullable.lua)
      return x
    end
    E.raise("ERROR", "ambiguous column name: %s", qualified(e))
  end
  return nil
end
M.lookup_name = lookup_name

-- Whether an expression has a window function (outside its subqueries).
local function has_window(e)
  if type(e) ~= "table" then
    return false
  elseif e.over then
    return true
  end
  for k, v in pairs(e) do
    if k ~= "select" and type(v) == "table" and has_window(v) then
      return true
    end
  end
  return false
end

-- resolve.c lookupName: an alias of a result column with a window function, where window
-- functions may not be or in a subquery.
local function window_alias(e, aliases)
  local alias = not e.table and aliases and aliases[lower(e.name)]
  if alias and has_window(alias.ast) then
    E.raise("ERROR", "misuse of aliased window function %s", e.name)
  end
end

-- NEW.x and OLD.x in a trigger (resolve.c lookupName, pParse->pTriggerTab), or the names
-- REFERENCING gives them: the row the trigger fires for, session.trig_frame's, read when
-- evaluated. NEW in an INSERT or UPDATE trigger, OLD in an UPDATE or DELETE one; a BEFORE
-- INSERT's NEW of an INTEGER PRIMARY KEY not given yet is -1, as SQLite's rowid there (NULL
-- in the standard's form).
local function trigger_column(e, tg, cx)
  local which = lower(e.table)
  if which == tg.new_name and tg.has_new then
    which = "new"
  elseif which == tg.old_name and tg.has_old then
    which = "old"
  else
    return nil
  end
  local def = tg.def
  local cid = def.by_name[lower(e.name)]
  if not cid then
    return nil
  end
  local session = cx.session
  local rn = session.renaming
  if rn then
    rn.column(e, { def = def, trigger = true }, cid)
  end
  local col = def.columns[cid]
  local rowid = def.rowid == cid and which == "new" and not tg.std
  local xt = col.xtype and not col.xtype.missing and col.xtype or nil
  return {
    f = function()
      local fr = session.trig_frame
      local v = fr[which][cid]
      if rowid and v == NULL and fr.unset then
        return -1
      end
      return v
    end,
    aff = AFFINITY[col.affinity],
    coll = xt and xt.coll or col.undetermined or collations.of_column(cx.realm, col),
    xtype = xt,
    name = col.name,
    type = col.type,
    param = true, -- one value for the statement, as a parameter's
  }
end

-- The standard's session values, names first as TRUE (F321, F762, F763): one user, named
-- flatql (no authorization); the catalog, every database of the handle, named flatql too;
-- the schema, the current database (USE, SET SCHEMA).
local function user()
  return const("flatql")
end
local SESSION_VALUES = {
  current_user = user,
  session_user = user,
  system_user = user,
  current_catalog = user,
  current_schema = function(session)
    local dbs = session and session.dbs
    return {
      f = function()
        return dbs and dbs.current or "main"
      end,
      aff = AFFINITY.TEXT,
    }
  end,
  current_default_transform_group = function(session)
    return {
      f = function()
        return require("flatql.transform").group(session.transforms)
      end,
      aff = AFFINITY.TEXT,
    }
  end,
  current_path = function(session)
    local path = require("flatql.sqlpath")
    return {
      f = function()
        return path.format(session.dbs and path.current(session) or { "main", "temp" })
      end,
      aff = AFFINITY.TEXT,
    }
  end,
}

-- A parameter of the routine whose body is being compiled (routine.lua): a name no column
-- has (PostgreSQL's: columns first), f.p (the function's name qualifying it), or $n. Every
-- query from here out to the body depends on it: correlated, not computed once.
local function routine_param(e, cx)
  local root = cx
  while root.outer do
    root = root.outer
  end
  local r = root.routine or (cx.session and cx.session.routine_body)
  if not r then
    return nil
  end
  local k
  if e.kind == "routine_param" then
    k = e.n
  elseif e.schema then
    return nil
  elseif e.table then
    k = lower(e.table) == r.fname and r.own[lower(e.name)] or nil
  else
    k = r.names[lower(e.name)]
  end
  if not k then
    return nil
  end
  if root.point then -- 7.6 SR 1 c
    E.raise("ERROR", "FOR SYSTEM_TIME cannot have a parameter of a routine")
  end
  local rn = cx.session and cx.session.renaming
  if rn and rn.param then
    rn.param(e) -- ALTER TABLE ... RENAME: a column's new name may be a parameter's
  end
  local c = cx
  while c do
    c.correlated = true
    c = c.outer
  end
  return r.ref(k)
end

-- What a column's name is, or nil: a column of this query, an alias, a column of an outer
-- query, a trigger's row's, a routine's parameter.
local function find_column(e, cx)
  if cx.match then -- in MATCH_RECOGNIZE (rowpattern.lua): no alias, no query outside it
    local x = cx.match.column(e, cx)
    if x then
      return x
    end
    cx = cx.match.outer
  end
  local found = lookup_name(e, cx)
  if found then
    return found
  end
  if not e.table then
    -- A result column's alias (WHERE, GROUP BY, HAVING; resolve.c resolveAlias).
    local alias = cx.aliases and cx.aliases[lower(e.name)]
    if alias and not alias.busy then
      if cx.clause ~= "result" and cx.clause ~= "order" then
        window_alias(e, cx.aliases)
      end
      alias.busy = true
      local ok, x = pcall(compile, alias.ast, cx)
      alias.busy = false
      if not ok then
        error(x, 0)
      end
      return x
    end
  end
  -- A column of an outer query (resolve.c lookupName goes on to pNC->pNext): the queries
  -- in between depend on the outer row (correlated).
  local level = cx.outer
  while level do
    level.env = level.env or {}
    local x
    local lgs = level.gsets
    local gi = lgs
      and lgs.on
      and lgs.active
      and not lgs.noting
      and not level.in_agg
      and grouping_term(e, level)
    if gi then
      -- A GROUP BY term of an outer query with grouping sets: its value there, NULL when
      -- the outer row's set does not have it.
      local env, ref = level.env, grouping_ref(lgs, gi)
      local f = ref.f
      ref.f = function()
        return f(env.row)
      end
      ref.outer, x = true, ref
    else
      x = lookup_name(e, level, level.env)
    end
    if x then
      local c = cx
      while c ~= level do
        c.correlated = true
        c = c.outer
      end
      return x
    end
    window_alias(e, level.aliases)
    level = level.outer
  end
  local tg = e.table and not e.schema and cx.session and cx.session.trigger
  if tg then
    local x = trigger_column(e, tg, cx)
    if x then
      return x
    end
  end
  return routine_param(e, cx)
end

-- The column an accessor's call (parsejson.lua accessor) reads, and its path after $: of
-- a.b.c.d the column c of the table b in the schema a if there is one, else b of the table a.
local function accessor_base(e, cx)
  local base, s = e.args[1], e.accessor.schema
  if base.kind ~= "column" then -- a view's column, an expression there (viewwrite.lua)
    return compile(base, cx), nil
  elseif s then
    local full = { kind = "column", schema = base.table, table = base.name, name = s.name }
    full.tok, full.ttok, full.stok = s.tok, base.tok, base.ttok
    local x = find_column(full, cx)
    if x then
      return x, s.steps
    end
  end
  return find_column(base, cx), nil
end

-- sqlrow.lua: what is done with values that are rows.
local function sqlrow()
  return require("flatql.sqlrow")
end

-- Whether a column found is JSON (a routine's parameter, with no affinity, says so).
local function is_json(x)
  return x ~= nil and (x.aff == "json" or x.json == true)
end

-- t.j.a[1].integer(), the simplified accessor (T860-T864): the call it stands for, over a
-- column that is JSON.
local function accessor(e, cx)
  local x, steps = accessor_base(e, cx)
  if not x then
    E.raise("ERROR", "no such column: %s", qualified(e.args[1]))
  end
  ---@cast x table
  if M.ROWS[x.aff] or x.aff == "array" and e.accessor.has_field then
    local r = sqlrow().walk(e, x, steps and 2 or 1, cx)
    r.name = e.accessor.name or x.name
    return r
  end
  if x.aff == "array" and e.accessor.element then
    e.accessor.is_element = true
    local r = compile(e.accessor.element, cx)
    r.name = x.name
    return r
  end
  if e.accessor.failed then
    error(e.accessor.failed, 0)
  elseif not is_json(x) then
    E.raise("ERROR", "the column %s is not JSON: it has no members", qualified(e.args[1]))
  end
  local path = steps and { kind = "literal", value = "lax $" .. steps } or e.args[2]
  local node = { kind = "call", name = e.name, std = e.std, opts = e.opts }
  node.args = { { kind = "compiled", x = x }, path }
  local r = compile(node, cx)
  r.name = e.accessor.name or x.name
  return r
end

-- A result column t.c [1] (parser.lua result_columns): a subscript when c is JSON or an array,
-- else the alias "1", as in SQLite; x [1] of any other expression when that is an array. And
-- s.t.*: the columns of the table t of s, if FROM has it.
local function subscripted(c, cx)
  local all = c.star_of
  if all then
    for _, sc in ipairs(cx.scopes) do
      if scope_matches(sc, all.schema, all.table) then
        return all
      end
    end
    return c
  elseif not c.accessor then
    return c
  end
  local node = c.accessor.node
  local ok, x ---@type boolean, any
  if node.kind == "element" then
    local base = node.expr
    while base.kind == "element" do -- x[1] [2]
      base = base.expr
    end
    if base.kind == "subquery" then
      overload.note_columns(base, sub_plan(base, cx).last)
    elseif
      base.kind == "call"
      and cx.session
      and cx.session.dbs
      and require("flatql.routine").find(cx.session, base.name, base.home or cx.home, base.schema)
    then
      compile(base, cx)
    end
    ok, x = pcall(overload.type_of, node.expr, cx)
    ok = ok and overload.element_type(overload.plain(cx.session, x)) ~= nil
  else
    ok, x = pcall(accessor_base, node, cx)
    if ok and x ~= nil and not is_json(x) then
      ok = M.ROWS[x.aff] or x.aff == "array" and node.accessor.element ~= nil
    else
      ok = ok and x ~= nil
    end
  end
  if ok then
    return { expr = c.accessor.expr, text = c.accessor.text }
  end
  if cx.session and cx.session.flagging then
    require("flatql.flagging").warn(cx.session, "[quoted] names")
  end
  return c
end

-- Result columns with the fields of rows in the place of (e).*, t.a.* and a.* (sqlrow.lua spread).
local function spread(cols, cx)
  local out
  local function named(c)
    for _, sc in ipairs(cx.scopes or {}) do
      if scope_matches(sc, c.schema, c.table) then
        return true
      end
      for _, col in ipairs(sc.def.nested and sc.def.columns or {}) do
        if qual_matches(col, c.schema, c.table) then
          return true
        end
      end
    end
    return false
  end
  for i, c in ipairs(cols) do
    local fields
    if c.all or c.star and c.table then
      if not (c.star_of and named(c.star_of)) then
        fields = sqlrow().spread(c, cx, named)
      end
    end
    if fields and not out then
      out = {}
      for k = 1, i - 1 do
        out[k] = cols[k]
      end
    end
    for _, f in ipairs(fields or {}) do
      out[#out + 1] = { expr = f.ast, alias = f.alias }
    end
    if out and not fields then
      out[#out + 1] = c
    end
  end
  return out or cols
end

local function resolve_column(e, cx)
  local found = find_column(e, cx)
  e.member = nil -- (same_expr's)
  if found then
    return found
  end
  if e.schema then
    -- a.b.c, no column c: the member c of the JSON column b of the table a.
    local base = { kind = "column", table = e.schema, name = e.table }
    base.tok, base.ttok, base.member_of = e.ttok, e.stok, e
    local x = find_column(base, cx)
    if x and is_json(x) then
      e.member = "json"
      local json = require("flatql.parsejson")
      local r = compile(json.accessor({ kind = "compiled", x = x }, json.member(e.name)), cx)
      r.name = e.name
      return r
    elseif x and M.ROWS[x.aff] then -- the field c of the column b
      e.member = true
      return (sqlrow().field(x, e.name, cx.session, nil, cx, e))
    end
  elseif e.table then
    -- a.b, no column b of a table a: the field b of the column a.
    local base = { kind = "column", name = e.table, tok = e.ttok, member_of = e }
    local x = find_column(base, cx)
    if x and M.ROWS[x.aff] then
      e.member = true
      return (sqlrow().field(x, e.name, cx.session, nil, cx, e))
    end
  end
  if not e.table then
    -- A double-quoted name that is no column is a string (DQS, SQLite's default).
    if e.quoted == '"' then
      if cx.session and cx.session.flagging then
        require("flatql.flagging").warn(cx.session, 'a "double-quoted" string')
      end
      return const(e.name)
    end
    -- TRUE, FALSE and UNKNOWN are names first, then booleans (resolve.c:760, design 13.10);
    -- LOCALTIME and LOCALTIMESTAMP names first, then the standard's values (a call).
    if not e.quoted then
      local l = lower(e.name)
      if l == "true" then
        return const(true)
      elseif l == "false" then
        return const(false)
      elseif l == "unknown" then
        return const(NULL) -- the standard's boolean literal UNKNOWN (T031)
      elseif l == "localtime" or l == "localtimestamp" then
        local x = compile({ kind = "call", name = l, args = {}, line = e.line, col = e.col }, cx)
        x.gives = l == "localtime" and "TIME" or "TIMESTAMP" -- (overload.type_of)
        return x
      elseif SESSION_VALUES[l] then
        return SESSION_VALUES[l](cx.session)
      end
    end
  end
  if cx.default_of then
    E.raise("ERROR", "default value of column [%s] is not constant", cx.default_of)
  end
  E.raise("ERROR", "no such column: %s", qualified(e))
end

-- Expressions ------------------------------------------------------------------------

-- RAISE(IGNORE | ROLLBACK | ABORT | FAIL, message) (expr.c:6201): only in a trigger. IGNORE
-- raises trigger.IGNORE, which the statement firing the trigger catches; the others fail
-- as a constraint does under that algorithm, with the message.
-- What RAISE does when evaluated.
---@return flatql.Value
local function raised(action, v)
  if action == "ignore" then
    error(require("flatql.trigger").IGNORE, 0)
  end
  local msg = v ~= NULL and T.totext(v) or ""
  local err = E.new("CONSTRAINT", type(msg) == "string" and msg or "")
  if action ~= "abort" then
    err.resolve = action -- M.run reads it, as a constraint's (executor violated)
  end
  error(err, 0)
end

local function raise(e, cx)
  if not (cx.session and cx.session.trigger) then
    E.raise("ERROR", "RAISE() may only be used within a trigger-program")
  end
  local action = e.action
  local msg = e.message and compile(e.message, cx)
  return {
    f = function(row)
      return raised(action, msg and msg.f(row) or NULL)
    end,
  }
end

local function fold(x, f)
  -- An expression of constants is computed once (keeping its affinity and collation).
  if x.const then
    local ok, v = pcall(f, nil)
    if not ok then
      -- 1 / 0: an error of the row that asks for it, if one does (a CASE may not).
      x.const = nil
      return x
    end
    local c = const(v)
    c.aff, c.coll, c.explicit = x.aff, x.coll, x.explicit
    return c
  end
  return x
end

-- A constant or parameter compared with an expression of a data type: its value as the
-- type holds it (design 16.10: '1.2.0' = v for a semver v), through the type's input. A
-- constant decimal beside a REAL is made the REAL it compares as here, not for each row.
---@param x table
---@param other table
---@return table
local function typed_const(x, other)
  local xt = other.xtype
  if x.const and other.aff == "real" then
    local v = x.f(nil)
    if T.is_decimal(v) then
      local c = const(T.real_affinity(v))
      c.aff, c.coll, c.explicit = x.aff, x.coll, x.explicit
      return c
    end
  end
  if not (xt and xt.input and (x.const or x.param) and not x.xtype) then
    return x
  end
  local input, storage = xt.input, xt.affinity
  if x.param then
    local f = x.f
    return {
      f = function(row)
        local v = f(row)
        if v == NULL then
          return NULL
        end
        return input(T.coerce(v, storage) or v)
      end,
      param = true,
      aff = other.aff,
      xtype = xt,
    }
  end
  local v = x.f(nil)
  if v == NULL then
    return x
  end
  local c = const(input(T.coerce(v, storage) or v))
  c.aff, c.coll, c.explicit, c.xtype = other.aff, x.coll, x.explicit, xt
  return c
end
M.typed_const = typed_const

local function comparison(op, l, r)
  l, r = typed_const(l, r), typed_const(r, l)
  local aff, coll = compare_affinity(l.aff, r.aff), cmpfn(collation(l, r))
  local lf, rf = l.f, r.f
  local test
  local equality = op == "=" or op == "!="
  if aff == "multiset" and not equality then
    T.no_multiset(op)
  end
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
      if type(a) == "table" then
        if equality and T.unknown(a, b) then
          return NULL -- arrays, multisets with NULL elements
        elseif not equality and T.is_multiset(a) then
          T.no_multiset(op)
        elseif not equality and T.is_row(a) and a.ty.object and T.unknown(a, b) then
          return NULL -- by the function of an ordering
        end
      end
      return test(compare(a, b, coll)) and 1 or 0
    end,
    const = l.const and r.const,
  }
  return fold(x, x.f)
end
M.comparison = comparison

-- Arrays ------------------------------------------------------------------------------

-- x[i] (the standard's S091, 9075-2 6.24): the i-th element of an array, NULL when x or i is; an
-- index that is none's is an error.
local function element(e, cx)
  local x, ix = compile(e.expr, cx), compile(e.index, cx)
  local t = overload.collection(cx.session, overload.type_of(e.expr, cx))
  local of, kind = overload.element_type(t)
  if t and kind ~= "ARRAY" and (x.aff ~= "array" or overload.distinct(t)) then
    E.raise("ERROR", "cannot subscript type %s: it is no array", overload.name(t))
  end
  local ti = overload.type_of(e.index, cx)
  if ti and not (ti == "INTEGER" or ti == "BIGINT" or ti == "SMALLINT") then
    E.raise("ERROR", "an array's subscript must be an integer, not type %s", overload.name(ti))
  end
  local f, g = x.f, ix.f
  local get = require("flatql.array").element
  local r = {
    f = function(row)
      local v, i = f(row), g(row)
      if v == NULL or i == NULL then
        return NULL
      elseif not T.is_array(v) then
        E.raise("ERROR", "cannot subscript type %s: it is no array", T.type_name(v))
      end
      local n = T.coerce(i, "INTEGER")
      if not n then
        E.raise("ERROR", "an array's subscript must be an integer, not type %s", T.type_name(i))
      end
      return get(v --[[@as table]], n --[[@as integer]])
    end,
    const = x.const and ix.const,
    aff = of and AFFINITY[T.affinity(overload.plain(cx.session, of))],
  }
  return fold(r, r.f)
end

-- SET a[i] = x (the standard's S097, 9075-2 14.15): the array a with x as its i-th element.
local function assign_element(e, cx)
  local arr = compile(e.of, cx)
  local t = overload.collection(cx.session, overload.type_of(e.of, cx))
  if select(2, overload.element_type(t)) ~= "ARRAY" then
    E.raise("ERROR", "cannot subscript type %s: it is no array", overload.name(t) or "unknown")
  end
  local name = arr.distinct and arr.distinct.base or arr.type or t
  local ix, x = compile(e.index, cx), compile(e.expr, cx)
  local ti = overload.type_of(e.index, cx)
  if ti and not (ti == "INTEGER" or ti == "BIGINT" or ti == "SMALLINT") then
    E.raise("ERROR", "an array's subscript must be an integer, not type %s", overload.name(ti))
  end
  local f, g, h = arr.f, ix.f, x.f
  local put = require("flatql.array").assign
  local conv = distinct.any(cx.session) and distinct.element(e, cx)
  if conv then
    h = function(row)
      return conv(x.f(row))
    end
  end
  return {
    f = function(row)
      local v = f(row)
      if v == NULL then
        E.raise("ERROR", 'null value in array target "%s"', e.of.name)
      end
      local i, n = g(row), nil
      if i ~= NULL then
        n = T.coerce(i, "INTEGER")
        if not n then
          E.raise("ERROR", "an array's subscript must be an integer, not type %s", T.type_name(i))
        end
      end
      return put(v --[[@as table]], n or NULL, h(row), name --[[@as string]])
    end,
    aff = "array",
  }
end

-- What makes the elements of an array values of its type: a function of a value, or nil when
-- they are so already.
local KIND = {
  INTEGER = "integer",
  REAL = "real",
  DECIMAL = "decimal",
  DECFLOAT = "decfloat",
  TEXT = "text",
  BLOB = "blob",
  BOOLEAN = "boolean",
  JSON = "json",
}
local function element_cast(of)
  local aff = T.affinity(of)
  local kind = KIND[aff] or T.DATETIME_KINDS[aff]
  return function(v)
    if v == NULL or kind and T.typeof(v) == kind then
      return v
    end
    return T.cast(v, of, true)
  end
end

-- Values that are ordered or grouped by what: no multisets, nor arrays of them (9075-2 9.12 SR 3,
-- 9.14 SR 3). x: the expression e compiled.
local function groupable(e, x, cx, what)
  if x.aff == "xml" or T.xml and T.has_xml(overload.plain(cx.session, overload.type_of(e, cx))) then
    T.no_xml(what)
  end
  if T.multisets then
    local t = overload.plain(cx.session, overload.type_of(e, cx))
    if x.aff == "multiset" or t and (t .. " "):find(" MULTISET ", 1, true) then
      T.no_multiset(what)
    end
  end
  if require("flatql.rowvalue").orderings or T.refs then
    require("flatql.ordering").group(overload.type_of(e, cx), what)
  end
end

-- The same for the columns of a query (its plan's cols).
local function groupable_columns(session, cols, n, what)
  for i = 1, T.xml and n or 0 do
    if cols[i] and T.has_xml(overload.plain(session, overload.of_column(session, cols[i]))) then
      T.no_xml(what)
    end
  end
  for i = 1, (require("flatql.rowvalue").orderings or T.refs) and n or 0 do
    require("flatql.ordering").group(cols[i] and overload.of_column(session, cols[i]), what)
  end
  for i = 1, T.multisets and n or 0 do
    local t = cols[i] and overload.plain(session, overload.of_column(session, cols[i]))
    if cols[i] and cols[i].aff == "multiset" or t and (t .. " "):find(" MULTISET ", 1, true) then
      T.no_multiset(what)
    end
  end
end

-- Ordering an array (PostgreSQL's; the standard has no order of them: 9075-2 9.14 SR 3).
local function array_order(cx, x)
  if x.aff == "array" and cx.session and cx.session.flagging then
    require("flatql.flagging").warn(cx.session, "the order of arrays")
  end
end

-- ARRAY[x, ...] (9075-2 6.38), MULTISET[x, ...] (6.41): its elements of the type they have in
-- common. ARRAY[] has the type of what it is assigned to or cast to, and none elsewhere.
local function array(e, cx)
  local arrays = require("flatql.array")
  local n = #e.list
  T.multisets = T.multisets or e.multiset == true
  local aff, mt = e.multiset and "multiset" or "array", e.multiset and T.MULTISET_MT or nil
  if n == 0 then
    if not e.assigned then
      E.raise("ERROR", "cannot determine type of empty %s", aff)
    end
    local x = const(arrays.new({}, 0, nil, mt))
    x.aff = aff
    return x
  end
  local fs, allconst = {}, true
  for i, a in ipairs(e.list) do
    local x = compile(a, cx)
    fs[i], allconst = x.f, allconst and x.const
  end
  local of = overload.plain(cx.session, overload.array_elements(e.list, cx, e.multiset))
  local convert = of and element_cast(of)
  local r = {
    f = function(row)
      local items = {}
      for i = 1, n do
        items[i] = fs[i](row)
      end
      local t, to = of, convert
      if not to then -- (parameters, NULLs: what the first value is)
        for i = 1, n do
          if items[i] ~= NULL then
            t = overload.value_type(items[i])
            to = t and element_cast(t)
            break
          end
        end
      end
      if to then
        for i = 1, n do
          items[i] = to(items[i])
        end
      end
      return arrays.new(items, n, t, mt)
    end,
    const = allconst,
    aff = aff,
  }
  return fold(r, r.f)
end

local COLLECTION = { array = true, multiset = true }

-- What ARRAY_AGG (d.collects) of values of the type of makes its arrays with.
local function array_collected(ctx, of)
  ctx.of, ctx.convert = of, of and element_cast(of)
end

-- How rank(a, ...) WITHIN GROUP (ORDER BY x, ...) orders each x against its a (hypothetical.lua):
-- as a comparison of the two, NULLs where the ORDER BY term has them.
local function hypothetical(e, ctx, cx, d, args)
  local terms, k = {}, #args / 2
  ctx.name, ctx.dense, ctx.keyfns = e.name:match("^%S+"), d.dense, {}
  for i, o in ipairs(e.opts.terms) do
    local a, x = args[i], args[k + i]
    groupable(e.args[k + i], x, cx, "ORDER BY")
    local coll = collation(a, x)
    ctx.keyfns[i] = coll and coll.key or false
    local first = not o.desc
    if o.nulls then
      first = o.nulls == "first"
    end
    terms[i] =
      { aff = compare_affinity(a.aff, x.aff), cmp = cmpfn(coll), desc = o.desc, first = first }
  end
  function ctx.compare(i, x, a)
    local t = terms[i]
    if x == NULL or a == NULL then
      return x == a and 0 or (x == NULL) == t.first and -1 or 1
    end
    x, a = apply(t.aff, x, a)
    local c = compare(x, a, t.cmp)
    return t.desc and -c or c
  end
  function ctx.same(i, a, b)
    return a == b or a ~= NULL and b ~= NULL and compare(a, b, terms[i].cmp) == 0
  end
end

-- What an aggregate d of collections (ARRAY_AGG, COLLECT) or of multisets (FUSION, INTERSECTION)
-- needs to know of its argument, or rank(a) WITHIN GROUP (ORDER BY x) of its (args, compiled);
-- whether the aggregate takes DISTINCT.
local function collecting(d, e, ctx, cx, args)
  if d.no_distinct and e.distinct then -- (9075-2 10.9 SR 2)
    E.raise("ERROR", "DISTINCT is not allowed in %s()", e.name:upper())
  elseif d.hypothetical then
    return hypothetical(e, ctx, cx, d, args)
  elseif d.takes_xml then
    local t = overload.plain(cx.session, overload.type_of(e.args[1], cx))
    if t and T.affinity(t) ~= "XML" then
      E.raise("ERROR", "function %s(%s) does not exist", lower(e.name), overload.name(t))
    end
    return
  elseif not (d.collects or d.of_multisets) then
    return
  end
  local t = overload.plain(cx.session, overload.type_of(e.args[1], cx))
  T.multisets = T.multisets or d.affinity == "multiset"
  if d.collects then
    return array_collected(ctx, t)
  end
  local function check(kind, name)
    if kind ~= "MULTISET" then
      E.raise("ERROR", "%s() takes a multiset, not type %s", e.name:upper(), name)
    end
  end
  local of, kind = overload.element_type(t)
  if t then
    check(kind, overload.name(t))
  end
  if e.distinct then
    E.raise("ERROR", "DISTINCT is not allowed in %s()", e.name:upper())
  elseif lower(e.name) == "intersection" and of and overload.element_type(of) then
    require("flatql.multiset").not_grouped(of)
  end
  ctx.of = of
  function ctx.check(v)
    check(T.is_multiset(v) and "MULTISET", T.type_name(v))
  end
end

-- a || b of arrays (9075-2 6.36).
local function array_concat(l, r, t)
  local lf, rf = l.f, r.f
  local arrays = require("flatql.array")
  local of = overload.element_type(t)
  local convert = of and element_cast(of .. " ARRAY")
  local x = {
    f = function(row)
      local a, b = lf(row), rf(row)
      if a == NULL or b == NULL then
        return NULL
      elseif not (T.is_array(a) and T.is_array(b)) then
        local other = T.is_array(a) and b or a
        E.raise("ERROR", "|| joins an array to an array, not to type %s", T.type_name(other))
      end
      if convert then
        a, b = convert(a), convert(b)
      end
      return arrays.concat(a --[[@as table]], b --[[@as table]], of)
    end,
    const = l.const and r.const,
    aff = "array",
  }
  return fold(x, x.f)
end

-- Row values ---------------------------------------------------------------------------

-- What a kept plan holds of a run (a subquery's rows, a hash of them) is let go when the statement
-- ends: executor M.run calls item.release() then. item: one a plan, however often it is noted.
---@param session table
---@param item { release: fun() }
function M.until_end(session, item)
  local items = session.hashed or {}
  session.hashed = items
  items[item] = true
end

-- A subquery's rows for the statement being run: computed once when they do not depend on
-- an outer row (vdbe.c OP_Once), else each time. max: the rows needed (nil: all).
local function rows_of(cx, plan, max)
  if plan.correlated then
    return function()
      return plan.run(max)
    end
  end
  local session = cx.session
  local at, rows
  local item = {
    release = function()
      at, rows = nil, nil
    end,
  }
  return function()
    local r = session.runs
    if rows == nil or at ~= r then
      rows, at = plan.run(max), r
      M.until_end(session, item)
    end
    return rows
  end
end

-- get() computed for a row of the query the subquery is in: the subquery's columns of
-- outer queries read it as env.row.
local function for_row(cx, get)
  cx.env = cx.env or {}
  local env = cx.env
  return function(row)
    local saved = env.row
    env.row = row
    local rows = get()
    env.row = saved
    return rows
  end
end

-- A subquery planned under its line of EXPLAIN QUERY PLAN: "[CORRELATED ]<word> n"
-- (SQLite's SCALAR SUBQUERY, LIST SUBQUERY), noted once for its node.
local function planned_sub(cx, node, sel, word)
  local session = cx.session
  local line = session.eqp and eqp.add(session, word, node, "subquery")
  if line and not line.n then
    line.n = eqp.next_subquery(session)
  end
  eqp.push(session, line)
  -- (MATCH_RECOGNIZE's columns are not a subquery's to read: rowpattern.lua)
  local ok, plan = pcall(M.select, session, sel, cx.param, cx.match and cx.match.outer or cx)
  eqp.pop(session, line)
  if not ok then
    error(plan, 0)
  end
  if line then
    line.detail = (plan.correlated and "CORRELATED " or "") .. word .. " " .. line.n
  end
  return plan
end

-- A subquery's plan. is_row plans it to count its columns and leaves the plan for the
-- compile that follows, which takes it (take: true): a later compile of the node, in
-- another place (join.lua compile_bare), plans it again.
function sub_plan(e, cx, take)
  local plans = cx.sub_plans
  local plan = plans and plans[e]
  if plan then
    if take then
      plans[e] = nil
    end
    return plan
  end
  plan = planned_sub(cx, e, e.select, "SCALAR SUBQUERY")
  if not take then
    cx.sub_plans = plans or {}
    cx.sub_plans[e] = plan
  end
  return plan
end

-- A row value: (a, b, ...), or a subquery of more than one column (expr.c
-- sqlite3ExprIsVector).
local function is_row(e, cx)
  return e.kind == "vector" or e.kind == "subquery" and not e.array and #sub_plan(e, cx).names > 1
end
M.is_row = is_row

-- The row of a subquery without rows: NULLs.
local NO_ROW = setmetatable({}, {
  __index = function()
    return NULL
  end,
})

-- The items of a subquery as a row value: its first row's columns, NULLs without one. The
-- first item runs it (a comparison reads its items from the first), the others read
-- that row.
local function subquery_items(e, cx)
  local plan = sub_plan(e, cx, true)
  plan.last.names = plan.names -- (overload.lua type_of)
  overload.note_columns(e, plan.last)
  local get = for_row(cx, rows_of(cx, plan, 1))
  local cur
  local xs = {}
  for k = 1, #plan.names do
    local m = plan.last[k]
    xs[k] = {
      f = k == 1 and function(row)
        cur = get(row)[1] or NO_ROW
        return cur[1]
      end or function()
        return cur[k]
      end,
      aff = m.aff,
    }
  end
  return xs
end

local function vector_items(e, cx)
  if e.kind == "subquery" then
    return is_row(e, cx) and subquery_items(e, cx) or nil
  elseif e.kind ~= "vector" then
    return nil
  end
  local xs = {}
  for i, a in ipairs(e.list) do
    if a.kind == "array" then
      a.assigned = a.assigned or e.assigned
    elseif a.kind == "vector" then
      a.assigned = e.assigned
    end
    xs[i] = compile(a, cx)
  end
  return xs
end

-- The two sides of a comparison of rows, each as its fields' expressions: a row value's items, or
-- the fields of an expression that gives rows; beside the latter a text, a parameter and NULL are
-- read as rows of its type. Nil when neither side is a row; then the sides compiled.
local function row_sides(le, re, cx)
  local ls, rs = vector_items(le, cx), vector_items(re, cx)
  if ls and rs then
    return ls, rs
  end
  local l, r = not ls and compile(le, cx) or nil, not rs and compile(re, cx) or nil
  local lrow, rrow = l and l.aff == "row", r and r.aff == "row"
  if not (ls or rs or lrow or rrow) then
    return nil, nil, l, r
  end
  local function side(xs, x, row, other)
    if xs then
      return xs
    elseif row then
      return sqlrow().split(x, cx)
    elseif x.param or x.const and (x.value == NULL or type(x.value) == "string") then
      local ty = other and sqlrow().type(other, cx.session)
      if ty then
        return sqlrow().split(x, cx, ty)
      end
    end
    E.raise("ERROR", "row value misused")
  end
  return side(ls, l, lrow, rrow and r), side(rs, r, rrow, lrow and l)
end

-- A row value's IS NULL (the standard's <null predicate>, F481): true when every element
-- is NULL; IS NOT NULL (negated) when none is, so that NOT (r IS NULL) differs from it.
local function vector_isnull(xs, negated)
  local fs, allconst = {}, true
  for i, x in ipairs(xs) do
    fs[i] = x.f
    allconst = allconst and x.const
  end
  local want = not negated
  local r = {
    f = function(row)
      for i = 1, #fs do
        if (fs[i](row) == NULL) ~= want then
          return 0
        end
      end
      return 1
    end,
    const = allconst,
  }
  return r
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
  local equality = op == "=" or op == "!="
  local ordering = not equality and op ~= "is" and op ~= "is not"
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
    if type(a) == "table" then
      if equality and T.unknown(a, b) then
        return nil, false
      elseif ordering and T.is_row(a) and T.is_row(b) then
        ---@cast b table
        if require("flatql.rowvalue").unknown(a, b, true) then
          return nil, false
        end
      elseif ordering and T.is_multiset(a) then
        T.no_multiset(op)
      end
    end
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
M.now = now

-- changes(), total_changes(), last_insert_rowid(): the session's counts (executor.lua
-- counted, insert_values), for a function whose descriptor asks (connection). row: the
-- memory of the row a NEXT VALUE FOR is in (next_row).
local function connection(session, row)
  return {
    changes = function()
      return session.n_changes or 0
    end,
    total_changes = function()
      return session.n_total or 0
    end,
    last_insert_rowid = function()
      return session.last_rowid or 0
    end,
    -- obj_description, col_description (comment.lua): an object's comment.
    comment = function(what, ...)
      local c = require("flatql.comment")
      return c[what](session, ...)
    end,
    -- nextval, currval, setval, lastval (sequence.lua)
    sequence = function(what, ...)
      if row and row.memo then
        return require("flatql.sequence").next_in_row(session, row.memo, ...)
      end
      return require("flatql.sequence")[what](session, ...)
    end,
  }
end

-- The memory of a context's NEXT VALUE FORs (the standard's 4.22.2: those of one sequence
-- give one value for a row), or nil where a row has none (a WHERE). Its memo, { [sequence] =
-- value }, is made anew for each row by what computes the row: select_once and values_core
-- (first_of_row), executor.lua (an INSERT's VALUES, a SET list, MERGE). Without one each is
-- a nextval().
local ROWLESS = { where = true, group = true, having = true, order = true, returning = true }
local function next_row(cx)
  if ROWLESS[cx.clause] then
    return nil
  end
  cx.next_row = cx.next_row or {}
  return cx.next_row
end

-- The function of a row's first column, which begins the row's memory of cx.
local function first_of_row(f, cx)
  local mem = cx.next_row
  return mem and function(row)
    mem.memo = {}
    return f(row)
  end or f
end

-- A call's result keeps the collation COLLATE gave one of its arguments (sqlite3ExprCollSeq:
-- EP_Collate, which goes up the tree).
local function explicit_coll(x, args)
  local coll, explicit = collations.merge(args)
  if explicit then
    x.coll, x.explicit = coll, true
  end
  return x
end

-- Whether a frame offset is a constant as sqlite3ExprIsConstant(0, e) takes it: no column,
-- function or subquery in it (else it is NULL, window.c sqlite3WindowOffsetExpr).
local NOT_CONSTANT = {
  call = true,
  column = true,
  colref = true,
  subquery = true,
  exists = true,
  select = true,
  current = true,
  raise = true,
}
local function is_constant(e)
  if type(e) ~= "table" then
    return true
  elseif
    e.kind == "column"
    and not e.table
    and not e.quoted
    and (lower(e.name) == "true" or lower(e.name) == "false" or lower(e.name) == "unknown")
  then
    return true
  elseif NOT_CONSTANT[e.kind] or e.query or e.select then
    return false
  end
  for _, v in pairs(e) do
    if type(v) == "table" and not is_constant(v) then
      return false
    end
  end
  return true
end

-- The window of an OVER clause (window.c sqlite3WindowUpdate, sqlite3WindowChain): OVER
-- name is that window; OVER (base ...) takes the base's PARTITION BY, its ORDER BY (when
-- it gives none) and its frame (when it gives none).
local function find_window(defs, name)
  local w = defs[lower(name)]
  if not w then
    E.raise("ERROR", "no such window: %s", name)
  end
  return w
end

local function chain_window(spec, defs)
  if spec.name then
    return find_window(defs, spec.name)
  elseif not spec.base then
    return spec
  end
  local base = find_window(defs, spec.base)
  local what
  if spec.partition then
    what = "PARTITION clause"
  elseif base.order_by and spec.order_by then
    what = "ORDER BY clause"
  elseif base.frame then
    what = "frame specification"
  end
  if what then
    E.raise("ERROR", "cannot override %s of window: %s", what, spec.base)
  end
  return {
    partition = base.partition,
    order_by = spec.order_by or base.order_by,
    frame = spec.frame,
    match = spec.match,
  }
end

local DEFAULT_FRAME =
  { type = "range", start = { kind = "unbounded" }, finish = { kind = "current" } }

-- A text for an AST that is the same for the same expressions (sqlite3ExprCompare): its
-- nodes' fields but where they are in the SQL.
local POSITION =
  { line = true, col = true, pos = true, stop = true, text = true, tok = true, ttok = true }
POSITION.stok, POSITION.ntok = true, true
local function ast_key(e)
  if type(e) ~= "table" then
    return type(e) == "string" and ("%q"):format(e) or tostring(e)
  elseif e == NULL then
    return "NULL"
  end
  local keys = {}
  for k in pairs(e) do
    if not POSITION[k] then
      keys[#keys + 1] = tostring(k)
    end
  end
  table.sort(keys)
  local parts = {}
  for i, k in ipairs(keys) do
    local v = e[k]
    if v == nil then
      v = e[tonumber(k)]
    end
    parts[i] = k .. "=" .. ast_key(v)
  end
  return "{" .. table.concat(parts, ",") .. "}"
end

-- A window compiled (window.lua's form), once per window of the query: windows the same
-- in PARTITION BY, ORDER BY and frame are one (window.c sqlite3WindowCompare).
local function compile_window(spec, cx)
  local W = cx.win
  local key = ast_key({ spec.partition or false, spec.order_by or false, spec.frame or false })
  if spec.match then -- (each its own: its variables are in tokens too)
    key = key .. tostring(spec.match)
  end
  local w = W.compiled[key]
  if w then
    return w
  end
  local frame = spec.frame or DEFAULT_FRAME
  local order = spec.order_by or {}
  local range = frame.type == "range"
  if range and (frame.start.expr or frame.finish.expr) and #order ~= 1 then
    E.raise("ERROR", "RANGE with offset PRECEDING/FOLLOWING requires one ORDER BY expression")
  end
  cx.in_window = true
  local pfs, pterms = {}, {}
  for i, p in ipairs(spec.partition or {}) do
    local x = compile(p, cx)
    groupable(p, x, cx, "PARTITION BY")
    pfs[i], pterms[i] = x.f, { cmp = cmpfn(x.coll), nulls_first = true }
  end
  local ofs, oterms = {}, {}
  for i, o in ipairs(order) do
    local x = compile(o.expr, cx)
    groupable(o.expr, x, cx, "ORDER BY")
    local desc = o.desc == true
    local nulls_first = not desc
    if o.nulls then
      nulls_first = o.nulls == "first"
    end
    if range and (frame.start.expr or frame.finish.expr) then
      distinct.refuse(o.expr, cx, "a RANGE offset's ORDER BY", "a number or a time")
    end
    ofs[i], oterms[i] = x.f, { cmp = cmpfn(x.coll), desc = desc, nulls_first = nulls_first }
  end
  cx.in_window = false
  local bounds = {}
  for _, which in ipairs({ "start", "finish" }) do
    local b = frame[which]
    if b.expr then
      local ox = is_constant(b.expr) and compile(b.expr, M.context(cx.session, nil, cx.param))
      bounds[which] = ox and ox.f or function()
        return NULL
      end
    end
  end
  w = {
    partition = { fs = pfs, terms = pterms },
    order = { fs = ofs, terms = oterms },
    frame = frame,
    offsets = function()
      local off = {}
      for which, f in pairs(bounds) do
        off[which] = window.offset(f({}), range, which)
      end
      return off
    end,
  }
  if spec.match then
    w.match = require("flatql.rowpattern").window(cx, spec.match, frame, function(e)
      local gs = cx.gsets
      local gi = gs and gs.on and gs.active and not gs.noting and grouping_term(e, cx)
      return gi and grouping_ref(gs, gi) or lookup_name(e, cx)
    end, M.match_planner())
  end
  W.compiled[key] = w
  return w
end

-- The window functions that take RESPECT | IGNORE NULLS (the standard's T616, T618).
local NULL_TREATMENT =
  { lead = true, lag = true, first_value = true, last_value = true, nth_value = true }

-- m OVER window (R020): the measure m of the window's row pattern, compiled with it.
function M.measure_of(e, cx)
  local w = compile_window(chain_window(e.over, cx.win.defs), cx)
  local m = w.match and w.match.measures[lower(e.name)]
  if not m then
    E.raise("ERROR", "no such measure in its window: %s", e.name)
  end
  return m, w
end

function M.measure(e, cx)
  local W = cx.win
  if not W or cx.in_agg or cx.in_window or cx.clause ~= "result" and cx.clause ~= "order" then
    E.raise("ERROR", "misuse of the measure %s", e.name)
  end
  local m, w = M.measure_of(e, cx)
  local fns = W.fns
  local k = #fns + 1
  fns[k] = { window = w, measure = m.index, args = {} }
  return require("flatql.rowpattern").with(m.x, function(row)
    return W.vals[row][k]
  end)
end

-- f(...) [FILTER (WHERE e)] OVER window: its value for the row, which window.compute
-- gives the query's rows before their result columns.
-- (The window whose aggregate's arguments are being compiled notes in cx.nested where
-- window.compute leaves the rows its nested window functions name.)
local function window_call(e, cx, lname, n)
  if e.std == "measure" then
    return M.measure(e, cx)
  end
  local builtin = window.BUILTIN[lname]
  local d
  if not builtin then
    local kind
    kind, d = cx.realm:find_function(e.name, n)
    if kind ~= "aggregate" then
      E.raise("ERROR", "%s() may not be used as a window function", e.name)
    elseif d.hypothetical then -- (9075-2 4.16.3)
      E.raise("ERROR", "OVER is not supported for %s", e.name:upper())
    end
  end
  local W = cx.win
  if not W or cx.in_agg or cx.in_window or cx.clause ~= "result" and cx.clause ~= "order" then
    E.raise("ERROR", "misuse of window function %s()", e.name)
  end
  M.positional(e)
  if builtin and not builtin.nargs[n] then
    E.raise("ERROR", "wrong number of arguments to function %s()", e.name)
  end
  local spec = chain_window(e.over, W.defs)
  local w = compile_window(spec, cx)
  if builtin and e.filter then
    E.raise("ERROR", "FILTER clause may only be used with aggregate window functions")
  elseif builtin and e.distinct then
    E.raise("ERROR", "DISTINCT is not supported for window functions")
  elseif e.distinct and n ~= 1 then
    E.raise("ERROR", "DISTINCT aggregates must have exactly one argument")
  end
  cx.in_window = true
  local args, xs, consts = {}, {}, {}
  local nested = not builtin and {} or nil
  cx.nested = nested
  for i = 1, n do
    xs[i] = compile(e.args[i], cx)
    args[i], consts[i] = xs[i].f, xs[i].const or false
  end
  cx.nested = nil
  if xs[1] and (e.distinct or lname == "min" or lname == "max") then
    groupable(e.args[1], xs[1], cx, e.distinct and "DISTINCT" or e.name .. "()")
  end
  local coll = xs[1] and xs[1].coll
  local filter = e.filter and compile(e.filter, cx).f
  cx.in_window = false
  if e.null_treatment and not NULL_TREATMENT[lname] then
    -- (PostgreSQL's parse_func.c)
    E.raise("ERROR", "%s() does not accept RESPECT / IGNORE NULLS", e.name)
  elseif (e.from_first or e.from_last) and lname ~= "nth_value" then
    E.raise("ERROR", "%s() does not accept FROM FIRST / LAST", e.name)
  end
  local fns = W.fns
  local k = #fns + 1
  local ctx = d and { types = T, name = e.name, collate = cmpfn(coll), opts = e.opts }
  if ctx then
    collecting(d, e, ctx, cx, xs)
  end
  fns[k] = {
    window = w,
    name = builtin and lname,
    d = d,
    ctx = ctx,
    args = args,
    filter = filter,
    const = consts,
    ignore_nulls = e.ignore_nulls,
    from_last = e.from_last,
    distinct = e.distinct,
    keyfns = coll and { coll.key } or nil,
    nested = nested and nested.used and nested or nil,
  }
  return explicit_coll({
    f = function(row)
      return W.vals[row][k]
    end,
    aff = d and d.affinity,
  }, xs)
end

-- grouping(e1, ..., en) in a query with GROUP BY (PostgreSQL's GROUPING, parse_agg.c
-- transformGroupingFunc, nodeAgg.c): a bit for each argument, the last the lowest, 1 when
-- the row's grouping set does not have that term; 0 without grouping sets. Each argument
-- is a GROUP BY term.
function grouping_call(e, cx)
  local CLAUSE = { where = "WHERE", group = "GROUP BY", on = "JOIN conditions" }
  if not cx.gsets.on or cx.in_agg then
    E.raise(
      "ERROR",
      cx.in_agg and "aggregate function calls cannot contain grouping operations"
        or "grouping operations are not allowed in %s",
      CLAUSE[cx.clause] or cx.clause
    )
  end
  if e.distinct or e.filter or e.order_by or e.over then
    E.raise("ERROR", "misuse of grouping()")
  end
  local n = #e.args
  if n == 0 or n > 31 then
    E.raise("ERROR", "GROUPING must have fewer than 32 arguments")
  end
  local terms = {}
  for i, a in ipairs(e.args) do
    terms[i] = grouping_term(a, cx)
    if not terms[i] then
      E.raise(
        "ERROR",
        "arguments to GROUPING must be grouping expressions of the associated query level"
      )
    end
  end
  return {
    f = function(row)
      local member = row.gin
      if not member then
        return 0
      end
      local v = 0
      for i = 1, n do
        v = v * 2 + (member[terms[i]] and 0 or 1)
      end
      return v
    end,
  }
end

-- The column names an aggregate's arguments, FILTER and ORDER BY read (not those of a
-- subquery in them).
local function arg_columns(node, out, seen)
  if type(node) ~= "table" or seen[node] then
    return out
  end
  seen[node] = true
  local k = node.kind
  if k == "column" or k == "colref" then
    out[#out + 1] = node
    return out
  elseif k == "subquery" or k == "exists" then
    return out
  end
  for key, v in pairs(node) do
    if key ~= "select" and type(v) == "table" then
      arg_columns(v, out, seen)
    end
  end
  return out
end

-- lookup_name, an error as nothing found; of a.b.c also the JSON column b of the table a
-- (resolve_column).
local function lookup_quietly(c, cx, env)
  local ok, x = pcall(lookup_name, c, cx, env)
  if ok and not x and c.schema then
    ok, x = pcall(lookup_name, { kind = "column", table = c.schema, name = c.table }, cx, env)
    x = ok and x and x.aff == "json" and x or nil
  end
  return ok, x
end

-- The query an aggregate belongs to when it is not this one (resolve.c: the innermost
-- query whose tables its arguments read, sqlite3ReferencesSrcList): an outer query's, when
-- every column it reads is of queries outside this one. nil: this query's (it reads one of
-- its columns, or none). A RETURNING around it is no query: the aggregate stays here.
local function agg_home(e, cx)
  if not cx.outer then
    return nil
  end
  local seen, cols = {}, {}
  arg_columns(e.args, cols, seen)
  arg_columns(e.filter, cols, seen)
  arg_columns(e.order_by, cols, seen)
  local home, depth
  for _, c in ipairs(cols) do
    if c.kind ~= "column" then
      return nil
    end
    local ok, own = lookup_quietly(c, cx)
    if not ok or own or not c.table and cx.aliases and cx.aliases[lower(c.name)] then
      return nil
    end
    local level, d, found = cx.outer, 1, nil
    while level and not found do
      level.env = level.env or {}
      local ok2, x = lookup_quietly(c, level, level.env)
      if ok2 and x then
        found = level
      else
        level, d = level.outer, d + 1
      end
    end
    if not found then
      return nil -- NEW.x, a string, no column: an error, if one, comes in this query
    end
    if not depth or d < depth then
      home, depth = found, d
    end
  end
  if home and home.clause == "returning" then
    return nil
  end
  return home
end

-- An aggregate of an outer query's columns (resolve.c, pExpr->op2): computed there, the
-- subquery reading its value for the outer row. The outer query is planned again when it
-- first meets the aggregate (select_core, signalled by { outer_agg, level }): it is then an
-- aggregate query, the aggregate one of its own. Misused in that query's WHERE, ON and
-- another aggregate's arguments; in this query's WHERE unless this is an aggregate query.
local function outer_aggregate(e, cx, home)
  if (cx.clause == "where" or cx.in_on) and not cx.agg_select then
    E.raise("ERROR", "misuse of aggregate function %s()", e.name)
  end
  if not home.outer_aggs or home.clause == "where" or home.in_on or home.in_agg then
    E.raise("ERROR", "misuse of aggregate: %s()", e.name)
  elseif home.clause == "group" then
    E.raise("ERROR", "aggregate functions are not allowed in the GROUP BY clause")
  end
  local x = home.outer_aggs[e]
  if not x then
    error({ outer_agg = e, level = home }, 0)
  end
  local c = cx
  while c ~= home do
    c.correlated = true
    c = c.outer
  end
  local env, xf = home.env, x.f
  return {
    f = function()
      return xf(env.row)
    end,
    aff = x.aff,
    coll = x.coll,
    explicit = x.explicit,
    xtype = x.xtype,
    outer = true,
  }
end

-- A nested window function (T619; 9075-2 6.11): ROW_NUMBER(marker), the place in the
-- partition of the row the marker names, and VALUE_OF(x AT marker [+ | - n] [, default]), x on
-- the row n from it, the default (else NULL) outside the partition. In an argument of an
-- aggregate with OVER only, a subquery's there too; window.compute notes the rows in at.
local function nested_window(e, cx)
  local home, name = cx, lower(e.name)
  while home.outer and not home.nested and not home.in_agg do
    home = home.outer
  end
  if home.in_agg or not home.nested then
    E.raise("ERROR", "misuse of nested window function %s()", e.name)
  end
  local at = home.nested
  at.used = true
  local c = cx
  while c ~= home do
    c.correlated = true
    c = c.outer
  end
  local marker = e.opts.marker
  if name == "row_number" then
    return {
      f = function()
        return at[marker]
      end,
      aff = "integer",
    }
  end
  local x = compile(e.args[1], home)
  local default = e.args[2] and compile(e.args[2], cx)
  local offset
  if e.offset then
    local alone, root = M.context(cx.session, nil, cx.param), cx
    while root.outer do
      root = root.outer
    end
    alone.routine = root.routine
    offset = compile(e.offset, alone).f
    c = alone.correlated and cx or nil -- (a routine's parameter)
    while c do
      c.correlated = true
      c = c.outer
    end
  end
  local sign = e.opts.minus and -1 or 1
  home.env = home.env or {}
  local env, xf = home.env, x.f
  local same = not default or default.aff == x.aff
  return explicit_coll({
    f = function(row)
      local place = at[marker]
      if offset then
        local v = offset({})
        local n = v ~= NULL and window.integer(v)
        if v ~= NULL and not n then
          E.raise("ERROR", "the offset of value_of() must be an integer")
        end
        place = n and place + sign * n
      end
      local to = place and at.rows[place]
      if not to then
        return default and default.f(row) or NULL
      end
      local saved = env.row
      env.row = to
      local v = xf(to)
      env.row = saved
      return v
    end,
    aff = same and x.aff or nil,
    coll = x.coll,
    xtype = same and x.xtype or nil,
  }, { x })
end

-- Whether element(x) is the standard's ELEMENT (S271, 9075-2 6.25), not a function of that name
-- somebody made: with a multiset it always is.
local function is_element(e, cx)
  local session, a = cx.session, e.args[1]
  if e.schema or e.distinct then
    return false
  end
  compile(a, cx)
  local t = overload.collection(session, overload.type_of(a, cx))
  if select(2, overload.element_type(t)) == "MULTISET" then
    return true
  end
  local made = cx.realm:has_function("element")
    or session
      and session.dbs
      and require("flatql.routine").find(session, "element", e.home or cx.home)
  return not made
end

local function call(e, cx)
  local n = e.star and 0 or #e.args
  local lname = lower(e.name)
  if e.method then
    return require("flatql.structured").method(e, cx, compile)
  elseif e.new or e.static then
    return require("flatql.structured")[e.new and "new_value" or "static"](e, cx, compile)
  elseif e.subtype then
    return require("flatql.structured")[e.subtype](e, cx, compile)
  end
  local special = cx.match and cx.match.call(e, cx, lname) -- (rowpattern.lua)
  if special then
    return special
  elseif e.opts and e.opts.marker then
    return nested_window(e, cx)
  elseif e.over then
    return window_call(e, cx, lname, n)
  elseif window.BUILTIN[lname] and not cx.realm:has_function(lname) then
    E.raise("ERROR", "misuse of window function %s()", e.name)
  end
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
  if lname == "array_max_cardinality" and n == 1 and not e.star then
    -- (the standard's S403, 9075-2 6.28: of the declared type, the array not computed)
    local x = compile(e.args[1], cx)
    local t = overload.collection(cx.session, overload.type_of(e.args[1], cx))
    if select(2, overload.element_type(t)) ~= "ARRAY" and x.aff ~= "array" then
      E.raise("ERROR", "function %s(%s) does not exist", e.name, overload.name(t))
    end
    local max = overload.max_cardinality(e.args[1], cx) or require("flatql.array").MAX
    return const(max)
  end
  if lname == "deref" and n == 1 and not e.star and not e.schema and T.refs then
    local x = require("flatql.reference").deref(e, cx, compile)
    if x then
      return x
    end
  end
  if lname == "element" and n == 1 and not e.star and is_element(e, cx) then
    e.multiset = { kind = "multiset", op = "element", args = e.args }
    return compile(e.multiset, cx)
  end
  if lname == "grouping" and cx.gsets and not e.star then
    return grouping_call(e, cx)
  end
  if lname == "merge_action" and n == 0 and not e.star then
    -- MERGE ... RETURNING merge_action(): 'INSERT', 'UPDATE' or 'DELETE', the action of
    -- the row (executor.lua merge's cx.merge_state; parse_func.c ParseFuncOrColumn).
    local c, state = cx, nil ---@type table?, { action: string }?
    while c and not state do
      state, c = c.merge_state, c.outer
    end
    if not state then
      E.raise("ERROR", "MERGE_ACTION() can only be used in the RETURNING list of a MERGE command")
    end
    ---@cast state { action: string }
    local st = state
    return {
      f = function()
        return st.action
      end,
      aff = "text",
    }
  end
  local kind, d
  local session = cx.session
  if e.std == "collation_for" then
    local x, t = compile(e.args[1], cx), overload.type_of(e.args[1], cx)
    if x.xtype or t and T.affinity(t) ~= "TEXT" then
      E.raise("ERROR", "collations are not supported by type %s", x.xtype or overload.name(t))
    end
    return const(collations.name(session, x))
  elseif e.std == "translate" then
    return require("flatql.translation").compile(e, cx, compile)
  end
  if not e.std and session and session.dbs then
    local converted = distinct.any(session)
      and (require("flatql.structured").call(e, cx, compile) or distinct.convert(e, cx, compile))
    if converted then
      return converted
    end
    -- A routine of CREATE FUNCTION (routine.lua)
    local routine = require("flatql.routine")
    local r, node = routine.choose(cx, e, e.home or cx.home, "function", compile)
    if r then
      return routine.call(node, cx, r, compile)
    end
  end
  if e.schema then
    E.raise("ERROR", "no such function: %s.%s", e.schema, e.name)
  elseif e.std then
    kind, d = "scalar", require("flatql.stdfunctions")[e.std] -- SUBSTRING(s FROM a FOR b)
  else
    kind, d = cx.realm:find_function(e.name, n)
    M.positional(e)
  end
  if e.star and lower(e.name) ~= "count" then
    E.raise("ERROR", "wrong number of arguments to function %s()", e.name)
  end
  if kind == "aggregate" and cx.match then
    return cx.match.aggregate(e, cx, d, n)
  end
  local home = kind == "aggregate" and not cx.in_agg and agg_home(e, cx)
  if home then
    return outer_aggregate(e, cx, home)
  elseif kind == "aggregate" then
    if cx.in_agg then
      E.raise("ERROR", "misuse of aggregate function %s()", e.name)
    elseif cx.clause == "group" then
      E.raise("ERROR", "aggregate functions are not allowed in the GROUP BY clause")
    elseif not cx.agg then
      E.raise(
        "ERROR",
        (
          cx.check
          or cx.index_in
          or cx.clause == "returning"
          or cx.clause == "set"
          or (cx.clause == "where" and not cx.agg_select)
        )
            and "misuse of aggregate function %s()"
          or "misuse of aggregate: %s()",
        e.name
      )
    end
    -- (LISTAGG(DISTINCT x, sep): its values are x's, the separator a constant, T625)
    if e.distinct and n ~= 1 and not (n == 2 and lower(e.name) == "listagg") then
      E.raise("ERROR", "DISTINCT aggregates must have exactly one argument")
    end
    cx.in_agg = true
    local args = {}
    for i = 1, n do
      args[i] = compile(e.args[i], cx)
    end
    local filter = e.filter and compile(e.filter, cx)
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
        groupable(o.expr, ox, cx, "ORDER BY")
        local desc = o.desc == true
        local nulls_first = not desc
        if o.nulls then
          nulls_first = o.nulls == "first"
        end
        order[i] = { x = ox, cmp = cmpfn(ox.coll), desc = desc, nulls_first = nulls_first }
      end
      cx.in_agg = false
    end
    local least = lower(e.name) == "min" or lower(e.name) == "max"
    if least then
      array_order(cx, args[1] or {})
    end
    if args[1] and (least or e.distinct) then
      groupable(e.args[1], args[1], cx, e.distinct and "DISTINCT" or e.name .. "()")
    elseif lower(e.name) == "percentile_disc" then
      groupable(e.args[1], args[1], cx, "ORDER BY")
    end
    local ctx = { types = T, name = e.name, collate = cmpfn(coll), opts = e.opts }
    collecting(d, e, ctx, cx, args)
    slots[k] = {
      d = d,
      ast = e.args[1],
      args = args,
      n = n,
      order = order,
      distinct = e.distinct,
      filter = filter,
      keyfns = coll and { coll.key } or nil,
      coll = coll,
      ctx = ctx,
      buf = {},
    }
    local at = cx.agg.base + k
    local x = explicit_coll({
      f = function(row)
        return row[at]
      end,
      aff = d.affinity,
    }, args)
    local fname = lower(e.name)
    local xt = (n == 1 and (fname == "min" or fname == "max") or fname == "percentile_disc")
      and args[1].xtype
    if xt then
      -- One of its argument's values: of its data type (design 16.10).
      x.xtype, x.aff = xt, args[1].aff
      if not x.explicit then
        x.coll = xt.coll
      end
    end
    return x
  end
  if e.filter then
    E.raise("ERROR", "FILTER may not be used with non-aggregate %s()", e.name)
  elseif e.order_by then
    E.raise("ERROR", "ORDER BY may not be used with non-aggregate %s()", e.name)
  end
  if cx.index_in and not d.deterministic and not d.clock then
    -- resolve.c:1245: random(), CURRENT_TIME... (date('now') fails when run: not_pure).
    E.raise("ERROR", "non-deterministic functions prohibited in %s", cx.index_in)
  end
  local args, fs, allconst = {}, {}, true
  for i = 1, n do
    local a = compile(e.args[i], cx)
    args[i], fs[i] = a, a.f
    allconst = allconst and a.const
  end
  local coll = collations.merge(args) -- max(), nullif() ... compare with it
  local ctx =
    { types = T, name = e.name, collate = cmpfn(coll), now = cx.session and now(cx.session) }
  -- SQL/JSON's clauses (sqljson.lua), SQL/XML's (sqlxml.lua)
  ctx.opts = d.plan and d.plan(e, args, cx) or e.opts
  if T.charsets and args[1] then
    -- USING OCTETS, octet_length: the octets of the text's character set
    ctx.units = require("flatql.charset").of_call(e, cx)
  end
  if d.connection and cx.session then
    ctx.connection = connection(cx.session, e.syntax == "NEXT VALUE FOR" and next_row(cx) or nil)
  end
  -- sqlite3_get_auxdata / set_auxdata: what a function builds from an argument that is the
  -- same on every call of this statement (a pattern compiled once), kept here.
  local aux = {}
  local buf = {}
  ctx.auxdata = function(i, build)
    local a = args[i]
    if a and a.const then
      local v = aux[i]
      if v == nil then
        v = build(buf[i])
        aux[i] = v
      end
      return v
    end
    return build(buf[i])
  end
  if cx.check or cx.index_in then
    -- sqlite3NotPureFunc: the current time where a result must not change.
    local where = cx.check or cx.gen_where or "an index"
    ctx.not_pure = function()
      E.raise("ERROR", "non-deterministic use of %s() in %s", lower(e.name), where)
    end
  end
  local conv = d.build and returning(e.opts.returning, cx, e.home)
  local lazy = d.lazy
  local x = {
    f = conv and d.build(fs, e.opts, conv) or lazy and function(row)
      return lazy(fs, n, row)
    end or function(row)
      for i = 1, n do
        buf[i] = fs[i](row)
      end
      return realm.call(d, ctx, buf, n)
    end,
    const = allconst and d.deterministic,
    aff = d.affinity, -- "json" for a function that returns JSON (design 13.11)
  }
  explicit_coll(x, args)
  if conv then
    x.aff, x.coll, x.xtype = conv.aff, conv.coll, conv.xtype
  end
  local rt = d.returns and xtype.resolve(cx.realm, d.returns)
  if rt then
    -- A function that returns a data type's values (design 16.12 returns): of the type,
    -- each value through its input.
    local fn, input = x.f, rt.input
    x.f = function(row)
      return input(fn(row))
    end
    x.aff, x.xtype = AFFINITY[rt.affinity], rt
    if not x.explicit then
      x.coll = rt.coll or x.coll
    end
  end
  if e.defer and args[1] then
    -- A coalesce() made for a FULL JOIN's USING column: its first column's affinity and
    -- collation (expr.c SQLITE_AFF_DEFER).
    x.aff, x.coll = args[1].aff, args[1].coll
  end
  return fold(x, x.f)
end

-- CAST(x AS type FORMAT 'template'): a character string read as a date or time, a date or
-- time written as a character string (T839, template.lua).
local function cast_format(e, x, cx)
  local template = require("flatql.template")
  local name, f, tpl = e.type, x.f, template.parse(e.format)
  local decl = T.affinity(name)
  local kind = decl ~= "INTERVAL" and T.DATETIME_KINDS[decl]
  if not kind and (decl ~= "TEXT" or xtype.resolve(cx.realm, name)) then
    E.raise("ERROR", "CAST ... FORMAT is to a date, a time or a character string, not %s", name)
  end
  local r = { aff = AFFINITY[decl], const = x.const }
  local clock
  if kind then
    template.check(tpl, kind)
    if
      template.needs_today(tpl)
      or (not kind:find("^time") or kind:find("^timestamp")) and not tpl.dated
    then
      -- The year or the month is the current one: not the same tomorrow.
      if cx.check or cx.index_in then
        local where = cx.check or cx.gen_where or "an index"
        E.raise("ERROR", "the template '%s' takes the current date: not in %s", e.format, where)
      end
      clock, r.const = cx.session and now(cx.session), false
    end
  end
  r.f = function(row)
    local v = f(row)
    if v == NULL then
      return NULL
    elseif kind and type(v) == "string" then
      local today = clock and math.floor((clock() + T.east * 1000) / 86400000) or nil
      return T.cast(template.value(tpl, kind, v, today), name)
    elseif not kind and T.is_datetime(v) and v.k ~= "interval" then
      return T.cast(template.text(tpl, v), name, true) -- (too long: an error, not cut)
    end
    E.raise("ERROR", "cannot cast type %s to %s with a FORMAT", T.type_name(v), name)
    return NULL
  end
  return fold(r, r.f)
end

-- The type a SQL/JSON query function returns (sqljson.lua; nil: JSON_EXISTS's 1 or 0): its
-- name, its affinity (decl, which a value is converted to without loss first) and what makes
-- such a value one of the type (finish: a domain's constraints, a data type's input, a
-- precision or length).
function returning(name, cx, home)
  if not name then
    return {}
  end
  home = home or cx.home
  local dom = cx.session
    and cx.session.dbs
    and require("flatql.domain").of_cast(cx.session, name, home)
  if dom then
    local base = returning(dom.base, cx, home)
    local finish = require("flatql.domain").caster(cx.session, dom)
    return {
      name = name,
      base = base.base or base.name, -- the type a column of it has
      decl = base.decl,
      finish = function(v)
        return finish(base.finish(v))
      end,
      aff = base.aff,
      coll = collations.of_column(cx.realm, dom) or base.coll,
      xtype = base.xtype,
      distinct = dom.key and dom or nil,
    }
  end
  local xt = xtype.resolve(cx.realm, name)
  if xt then
    return {
      name = name,
      decl = xt.affinity,
      finish = function(v)
        return v == NULL and NULL or xt.input(v)
      end,
      aff = AFFINITY[xt.affinity],
      coll = xt.coll,
      xtype = xt,
    }
  end
  local decl = T.affinity(name)
  return {
    name = name,
    decl = decl,
    finish = function(v)
      return (v == NULL or decl == "ANY") and v or T.cast(v, name, true)
    end,
    aff = AFFINITY[decl],
  }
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
  if op == "SIMILAR" then
    -- PostgreSQL's: the escape \ unless given, none when '' (regexp.c similar_escape).
    local r = {
      f = function(row)
        local s, pat = xf(row), pf(row)
        local c = nil
        if ef then
          local ev = ef(row)
          if ev == NULL then
            return NULL
          end
          local es = text(ev)
          local n = U8.length(es)
          if n > 1 then
            E.raise("ERROR", "invalid escape string")
          end
          c = n == 1 and U8.read(es, 1) or false
        end
        if s == NULL or pat == NULL then
          return NULL
        end
        local m = pattern.similar(text(pat), text(s), c)
        if neg then
          m = not m
        end
        return m and 1 or 0
      end,
      const = x.const and p.const and (not esc or esc.const),
    }
    return fold(r, r.f)
  end
  if op == "LIKE_REGEX" then
    -- (the FLAG is in escape)
    local regex = require("flatql.regex")
    local last, last_flags, re -- the row's before: mostly the same
    local r = {
      f = function(row)
        local s, pat = xf(row), pf(row)
        local flags = ef and ef(row) or ""
        if s == NULL or pat == NULL or flags == NULL then
          return NULL
        end
        if pat ~= last or flags ~= last_flags then
          re = regex.compile(text(pat), text(flags))
          last, last_flags = pat, flags
        end
        local m = regex.test(re, text(s))
        if neg then
          m = not m
        end
        return m and 1 or 0
      end,
      const = x.const and p.const and (not esc or esc.const),
    }
    return fold(r, r.f)
  end
  local match = op == "GLOB" and function(p_, s_)
    return pattern.glob(p_, s_)
  end or pattern.like
  local is_blob = T.is_blob
  local r = {
    f = function(row)
      local s, pat = xf(row), pf(row)
      local octets = op == "LIKE" and is_blob(s) and is_blob(pat)
      local c
      if ef then
        local ev = ef(row)
        if ev == NULL then
          return NULL
        end
        local es = is_blob(ev) and ev.s or text(ev)
        if octets then
          if #es ~= 1 then
            E.raise("ERROR", "ESCAPE expression must be a single octet")
          end
          c = es:byte()
        else
          if U8.length(es) ~= 1 then
            E.raise("ERROR", "ESCAPE expression must be a single character")
          end
          c = U8.read(es, 1)
        end
      end
      if s == NULL or pat == NULL then
        return NULL
      end
      local m
      if octets then
        m = pattern.like_octets(pat.s, s.s, c)
      else
        m = match(text(pat), text(s), c)
      end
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
  if
    e.base
    and (
      e.base.kind == "vector"
      or is_row(e.base, cx)
      or T.rows and compile(e.base, cx).aff == "row"
    )
  then
    -- CASE (a, b) WHEN (x, y): each WHEN a row value comparison, the row value computed for
    -- each (expr.c sqlite3ExprCodeTarget TK_CASE compares with each WHEN).
    local whens = {}
    for i, w in ipairs(e.whens) do
      whens[i] = { when = { kind = "binary", op = "=", left = e.base, right = w.when } }
      whens[i]["then"] = w["then"]
    end
    return case({ kind = "case", whens = whens, ["else"] = e["else"] }, cx)
  end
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
  if e.select or e.table then
    return in_select(e, cx)
  end
  if is_row(e.expr, cx) or T.rows and compile(e.expr, cx).aff == "row" then
    -- (a, b) IN ((1, 2), (3, 4)): the equalities joined by OR.
    local r = const(0)
    for _, item in ipairs(e.list) do
      local ls, rs = row_sides(e.expr, item, cx)
      r = logical("OR", r, vector_compare("=", ls, rs))
    end
    if e.negated then
      return compile({ kind = "unary", op = "NOT", expr = { kind = "compiled", x = r } }, cx)
    end
    return r
  end
  local x = compile(e.expr, cx)
  local list, ys = {}, {}
  local allconst = x.const
  for i, a in ipairs(e.list) do
    local y = typed_const(compile(a, cx), x)
    list[i], ys[i] = y.f, y
    allconst = allconst and y.const
  end
  -- The left side's affinity (expr.c exprINAffinity).
  local aff, coll = x.aff, cmpfn(list_collation(x, ys))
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
          if type(a) == "table" and T.unknown(a, b) then
            null = true
          elseif compare(a, b, coll) == 0 then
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

-- Subqueries -------------------------------------------------------------------------

-- ARRAY(SELECT x ...) (the standard's S095, 9075-2 6.38): the rows of a query of one column, in
-- its order; an empty array without any. MULTISET(SELECT x ...) (S271, 6.41): a multiset.
local function array_query(e, cx, plan)
  local arrays = require("flatql.array")
  local mt = e.array == "multiset" and T.MULTISET_MT or nil
  T.multisets = T.multisets or mt ~= nil
  local of = overload.plain(cx.session, overload.element_type(overload.type_of(e, cx)))
  local convert = of and element_cast(of)
  local whole = e.whole and T.row_type(of) -- TABLE(SELECT ...): each row whole (6.41 SR 1)
  local get = for_row(cx, rows_of(cx, plan))
  return {
    f = function(row)
      local rows = get(row)
      local items, n = {}, #rows
      for i = 1, n do
        local v = rows[i][1]
        if whole then
          v = require("flatql.rowvalue").new(rows[i], whole)
        end
        items[i] = convert and convert(v) or v
      end
      return arrays.new(items, n, of or arrays.type_of(items, n), mt)
    end,
    aff = mt and "multiset" or "array",
  }
end

-- (SELECT ...): its first row's value, NULL without rows; the affinity of its column
-- (expr.c sqlite3ExprAffinity, TK_SELECT), no collation.
function subquery(e, cx)
  if is_row(e, cx) then -- a row subquery (9075-2 7.15): NULLs without rows
    local xs = subquery_items(e, cx)
    return sqlrow().value(xs, overload.type_of(e, cx), cx.session)
  end
  local plan = sub_plan(e, cx, true)
  if e.whole then
    local names, seen = {}, {}
    for i, name in ipairs(plan.names) do
      seen[lower(name)] = (seen[lower(name)] or 0) + 1
      names[i] = name
    end
    for i, name in ipairs(names) do -- (each its own: 6.41 SR 1 d)
      local own, k = name, i
      while seen[lower(name)] > 1 and (own == name or seen[lower(own)]) do
        own, k = "f" .. k, k + #names
      end
      if own ~= name then
        names[i], seen[own] = own, 1
      end
    end
    plan.last.names = names
    overload.note_columns(e, plan.last)
    return array_query(e, cx, plan)
  elseif #plan.names ~= 1 then
    E.raise("ERROR", "sub-select returns %d columns - expected 1", #plan.names)
  end
  overload.note_columns(e, plan.last)
  if e.array then
    return array_query(e, cx, plan)
  end
  local get = for_row(cx, rows_of(cx, plan, 1))
  return {
    f = function(row)
      local r = get(row)[1]
      if r then
        return r[1]
      end
      return NULL
    end,
    aff = plan.last[1].aff,
  }
end

-- Column index of a subquery assigned to several columns (SET (a, b) = (SELECT ...),
-- TK_SELECT_COLUMN, expr.c:5935): the subquery's first row, NULLs without one, computed
-- once per row however many columns read it.
local function select_column(e, cx)
  cx.row_subqueries = cx.row_subqueries or {}
  local sq = cx.row_subqueries[e.sub]
  if not sq then
    local plan = planned_sub(cx, e.sub, e.sub.select, "SCALAR SUBQUERY")
    if #plan.names ~= e.size then
      E.raise("ERROR", "%d columns assigned %d values", e.size, #plan.names)
    end
    overload.note_columns(e.sub, plan.last)
    local get = for_row(cx, rows_of(cx, plan, 1))
    local session = cx.session
    local last, at, values
    sq = {
      plan = plan,
      get = function(row)
        if row ~= last or row == nil or at ~= session.runs then
          last, at = row, session.runs
          values = get(row)[1] or NO_ROW
        end
        return values
      end,
    }
    cx.row_subqueries[e.sub] = sq
  end
  local get, k = sq.get, e.index
  return {
    f = function(row)
      return get(row)[k]
    end,
    aff = sq.plan.last[k].aff,
  }
end

-- EXISTS (SELECT ...): 1 when it has a row, else 0.
function exists(e, cx)
  if e.unique then
    -- UNIQUE (query) (the standard's F291, 8.11): 1 unless two of its rows without a NULL
    -- (any two, NULLs equal, with NULLS NOT DISTINCT) are equal by the columns' collations.
    local plan = planned_sub(cx, e, e.select, "LIST SUBQUERY")
    local get = for_row(cx, rows_of(cx, plan))
    local n = #plan.names
    groupable_columns(cx.session, plan.last, n, "UNIQUE")
    local keyfns = {}
    for i = 1, n do
      local m = plan.last[i]
      keyfns[i] = m and m.coll and m.coll.key or false
    end
    return {
      f = function(row)
        local seen = {}
        for _, r in ipairs(get(row)) do
          local null = false
          for i = 1, n do
            if r[i] == NULL and not e.nulls_not_distinct then
              null = true
              break
            end
          end
          if not null then
            local k = T.tuple_key(r, n, keyfns)
            if seen[k] then
              return 0
            end
            seen[k] = true
          end
        end
        return 1
      end,
    }
  end
  local plan = planned_sub(cx, e, e.select, "SCALAR SUBQUERY")
  local get = for_row(cx, rows_of(cx, plan, 1))
  return {
    f = function(row)
      return #get(row) > 0 and 1 or 0
    end,
  }
end

-- The left side of a comparison with the rows of a subquery of n columns: a row value's items, the
-- fields of an expression that gives rows, or the one expression.
local function left_items(e, cx, n)
  local xs = vector_items(e, cx)
  if xs then
    return xs
  end
  local x = compile(e, cx)
  return n > 1 and x.aff == "row" and sqlrow().split(x, cx) or { x }
end

-- x op ANY | SOME | ALL (SELECT ...) (SQL-92 8.8; PostgreSQL nodeSubplan.c ExecScanSubPlan):
-- ANY is 1 when a row's comparison is true, else NULL when one is NULL, else 0; ALL is 0
-- when one is false, else NULL when one is NULL, else 1; without rows, ANY is 0 and ALL 1.
-- = ANY is IN and <> ALL is NOT IN (in_select, its hash set). Each comparison is the
-- operator's with x (a row value too) and the row's columns, their affinities and
-- collations.
---@param plan table? the subquery's, planned
---@param lhs table[]? the left side, compiled
local function quantified(e, cx, plan, lhs)
  if not plan and (e.op == "=" and not e.all or e.op == "!=" and e.all) then
    return in_select({ expr = e.left, select = e.select, negated = e.all }, cx)
  elseif not plan then
    plan = planned_sub(cx, e, e.select, "LIST SUBQUERY")
    overload.note_columns(e.select, plan.last)
  end
  ---@cast plan table
  lhs = lhs or left_items(e.left, cx, #plan.names)
  local n = #lhs
  if #plan.names ~= n then
    E.raise("ERROR", "sub-select returns %d columns - expected %d", #plan.names, n)
  end
  local cur = {}
  local rhs = {}
  for i = 1, n do
    local m, j = plan.last[i], i
    rhs[i] = {
      f = function()
        return cur[j]
      end,
      aff = m.aff,
      coll = m.coll, -- (a query's column: no explicit one)
      column = m.column,
      t = m.t,
    }
  end
  local x
  if n == 1 and (lhs[1].aff == "row" or rhs[1].aff == "row") then
    local l = { kind = "compiled", x = lhs[1] }
    local ls, rs = row_sides(l, { kind = "compiled", x = rhs[1] }, cx)
    x = vector_compare(e.op, ls, rs)
  elseif n > 1 or e.left.kind == "vector" then
    x = vector_compare(e.op, lhs, rhs)
  else
    x = comparison(e.op, lhs[1], rhs[1])
  end
  local test = x.f --[[@as fun(row: table): any]]
  local get = for_row(cx, rows_of(cx, plan))
  local all = e.all
  local hit, miss = all and 0 or 1, all and 1 or 0
  return {
    f = function(row)
      local null = false
      for _, r in ipairs(get(row)) do
        for i = 1, n do
          cur[i] = r[i]
        end
        local v = test(row)
        if v == NULL then
          null = true
        elseif (v == 1) ~= all then
          return hit
        end
      end
      if null then
        return NULL
      end
      return miss
    end,
  }
end

-- A plan of one column as rows_of takes it, whose rows are that column's values.
function M.first_column(plan)
  return {
    correlated = plan.correlated,
    run = function()
      local list, n = {}, 0
      local function add(row)
        n = n + 1
        list[n] = row[1]
      end
      if plan.feed then
        plan.feed(add)
      else
        for _, row in ipairs(plan.run()) do
          add(row)
        end
      end
      return list
    end,
  }
end

-- x IN (SELECT ...) and x IN table (expr.c sqlite3ExprCodeIN): 1 when a row equals x, else
-- NULL when x is NULL or a row compared NULL, else 0; 0 without rows. Each column compares
-- with the affinity of x and the column (exprINAffinity) and their collation; a single
-- column is a hash set, built once while the rows do not change.
-- The INs among the terms of a WHERE that AND joins: { list, of = { [node] = true } }, for
-- in_select to put their semi-joins in list (semijoin.lua); nil without any.
function M.semi_terms(where)
  local of, any = {}, nil
  local function look(e)
    if e.kind == "binary" and lower(e.op) == "and" then
      look(e.left)
      look(e.right)
    elseif e.kind == "inlist" and (e.select or e.table) and not e.negated then
      of[e], any = true, true
    end
  end
  look(where)
  return any and { of = of, list = {} } or nil
end

-- The rows of FROM for which WHERE holds, when it has INs whose values may go to a file.
function M.semi_rows(cx, where, width, each)
  return require("flatql.semijoin").filter(cx.semis.list, where, width, function()
    return spill.account(cx.session)
  end, each)
end

function in_select(e, cx)
  local sel = e.select
    or {
      kind = "select",
      columns = { { star = true } },
      from = { { schema = e.table.schema, name = e.table.name, ntok = e.table.ntok } },
    }
  local plan = planned_sub(cx, e, sel, "LIST SUBQUERY")
  overload.note_columns(e.select or e, plan.last)
  local lhs = left_items(e.expr, cx, #plan.names)
  local n = #lhs
  if #plan.names ~= n then
    E.raise("ERROR", "sub-select returns %d columns - expected %d", #plan.names, n)
  end
  if n == 1 and (lhs[1].aff == "row" or plan.last[1].aff == "row") then
    -- Rows: field by field, as their comparison is.
    local all = e.negated
    return quantified({ op = all and "!=" or "=", all = all, left = e.expr }, cx, plan, lhs)
  end
  local affs, cmps, keyfns, lfs = {}, {}, {}, {}
  for i = 1, n do
    local m = plan.last[i]
    affs[i] = compare_affinity(lhs[i].aff, m.aff)
    local coll = collation(lhs[i], { coll = m.coll }) -- (a query's column: no explicit one)
    cmps[i] = cmpfn(coll)
    keyfns[i] = coll and coll.key or false
    lfs[i] = lhs[i].f
  end
  -- (one column: its values are kept, not the rows)
  local one = n == 1
  local get = for_row(cx, rows_of(cx, one and M.first_column(plan) or plan))
  local semi
  if
    cx.semis
    and cx.semis.of[e]
    and one
    and lhs[1].column
    and not plan.correlated
    and plan.feed
  then
    semi = require("flatql.semijoin").new({
      left = lfs[1],
      apply = function(v)
        return (apply(affs[1], v, NULL))
      end,
      key = keyfns[1],
      same = function(a, b)
        a, b = apply(affs[1], a, b)
        return not (type(a) == "table" and T.unknown(a, b)) and compare(a, b, cmps[1]) == 0
      end,
      each = plan.feed,
    })
    table.insert(cx.semis.list, semi)
    local all, session, list, at = get, cx.session, nil, nil
    local values = {
      release = function()
        list, at = nil, nil
        semi.release()
      end,
    }
    -- (nothing here makes a closure: LuaJIT would not compile the query's loop)
    get = function(row)
      if not semi.on or cx.correlated then
        return all(row)
      elseif at ~= session.runs or not (list or semi.late) then
        list, at = semi.values(spill.account(session)), session.runs
        M.until_end(session, values)
      end
      return list
    end
  end
  local neg = e.negated
  local yes, no = neg and 0 or 1, neg and 1 or 0
  local last_rows, set, has_null, texts, dated, zones, holes
  local item = {
    release = function()
      last_rows, set = nil, nil
    end,
  }
  local lv = {}
  return {
    f = function(row)
      for i = 1, n do
        lv[i] = lfs[i](row)
      end
      local rows = get(row)
      if not rows then -- (on disk: semijoin.lua finds the row's value later)
        return semi.answer
      elseif #rows == 0 then
        return no
      end
      if n == 1 then
        local v = (apply(affs[1], lv[1], NULL))
        if v == NULL then
          return NULL
        end
        if rows ~= last_rows then
          set, has_null, texts, dated, zones, holes = {}, false, false, false, {}, false
          for _, r in ipairs(rows) do
            local w = (apply(affs[1], r, NULL))
            if w == NULL then
              has_null = true
            else
              texts = texts or type(w) == "string"
              dated = dated or T.reads_text(w)
              holes = holes or T.equals_none(w)
              local zone = T.zone_kind(w)
              if zone then
                zones[zone] = true
              end
              set[T.tuple_key({ w }, 1, keyfns)] = true
            end
          end
          last_rows = rows
          M.until_end(cx.session, item)
        end
        -- (nor are the same keys equal then)
        if not (holes or T.equals_none(v) or dated and T.meets_other(v, zones)) then
          local textual = T.reads_text(v)
          if set[T.tuple_key({ v }, 1, keyfns)] then
            return yes
          elseif not (texts and textual or dated and type(v) == "string") then
            return has_null and NULL or no
          end
        end -- else text is beside a date/time value or an array, other zones, or arrays with
        -- NULL elements: compared one by one
      end
      local null = false
      for _, r in ipairs(rows) do
        local eq, nul = true, false
        for i = 1, n do
          local a, b = lv[i], r
          if not one then
            b = r[i]
          end
          if a == NULL or b == NULL then
            nul = true
          else
            a, b = apply(affs[i], a, b)
            if type(a) == "table" and T.unknown(a, b) then
              nul = true
            elseif compare(a, b, cmps[i]) ~= 0 then
              eq = false
              break
            end
          end
        end
        if eq and not nul then
          return yes
        end
        null = null or eq
      end
      return null and NULL or no
    end,
  }
end

-- The expressions that give the values of others, rows too, and say no affinity.
local MAY_BE_ROW = { case = true, call = true, element = true, subquery = true, multiset = true }

local function compile_node(e, cx)
  local k = e.kind
  local gs = cx.gsets
  if gs and gs.on and gs.active and not gs.noting and not cx.in_agg then
    local gi = grouping_term(e, cx)
    if gi then
      return grouping_ref(gs, gi)
    end
  end
  if k == "compiled" then
    return e.x
  elseif k == "vector" then
    local xs = vector_items(e, cx) --[[@as table]]
    local r = sqlrow().value(xs, overload.type_of(e, cx), cx.session)
    return fold(r, r.f)
  elseif k == "case" then
    return case(e, cx)
  elseif k == "cast" then
    if e.made then
      return require("flatql.typedview").compile(e, cx, compile)
    elseif e.general then
      require("flatql.method").general(e, cx, compile)
    end
    local by_function = not e.within
      and not e.format
      and usercast.any(cx.session)
      and usercast.compile(e, cx, compile)
    if by_function then
      return by_function
    end
    local dom = cx.session
      and cx.session.dbs
      and require("flatql.domain").of_cast(cx.session, e.type, e.home or cx.home)
    if dom then
      -- CAST(x AS d): to its base type, then its constraints checked (domains.c domain_in;
      -- not folded: they may change).
      local node = { kind = "cast", expr = e.expr, type = dom.base, format = e.format }
      node.assign, node.within = e.assign, true
      local inner = compile(node, cx)
      local g = inner.f
      local finish = require("flatql.domain").caster(cx.session, dom)
      if e.subrow then
        g = e.subrow(cx, g, compile) -- (reference.lua)
      end
      return {
        f = function(row)
          return finish(g(row))
        end,
        aff = inner.aff,
        coll = collations.of_column(cx.realm, dom) or inner.coll,
        xtype = inner.xtype,
        distinct = dom.key and dom or nil,
      }
    end
    if e.expr.kind == "array" or e.expr.kind == "vector" then
      e.expr.assigned = true
    end
    local x = compile(e.expr, cx)
    local f, name = x.f, e.type
    if e.format then
      return cast_format(e, x, cx)
    end
    if cx.session and cx.session.dbs then
      require("flatql.domain").known(cx.session, name)
    end
    local xt = xtype.resolve(cx.realm, name)
    if xt then
      -- CAST(x AS semver): to its storage type, then the type's input (design 16.10).
      local input, storage = xt.input, xt.affinity
      local r = {
        f = function(row)
          local v = f(row)
          if v == NULL then
            return NULL
          end
          return input(T.cast(v, storage))
        end,
        aff = AFFINITY[storage],
        coll = xt.coll or x.coll,
        xtype = xt,
        const = x.const,
      }
      return fold(r, r.f)
    end
    local of = x.xtype --[[@as table?]]
    if of and of.to_text and T.affinity(name) == "TEXT" then
      -- CAST(v AS TEXT) of a data type's value: its text (to_text).
      local to_text = of.to_text
      local r = {
        f = function(row)
          return to_text(f(row))
        end,
        aff = AFFINITY.TEXT,
        coll = x.explicit and x.coll or nil, -- the text, not the type's values: not its order
        explicit = x.explicit,
        const = x.const,
      }
      return fold(r, r.f)
    end
    local decl = T.affinity(name)
    local padded = T.padded(name) and not x.explicit
    local assign = e.assign -- a routine's argument or result: as a column stores it
    local r = {
      f = function(row)
        return T.cast(f(row), name, assign)
      end,
      aff = AFFINITY[decl == "ANY" and "NUMERIC" or decl],
      -- A CAST keeps its operand's collation (expr.c sqlite3ExprCollSeq), but one to CHAR(n)
      -- has the type's.
      coll = padded and cx.realm:collation("type:char") or x.coll,
      explicit = x.explicit,
      column = not padded and x.column or nil,
      const = x.const,
    }
    return fold(r, r.f)
  elseif k == "literal" then
    return const(e.value)
  elseif k == "param" then
    -- Read each run (a prepared statement's plan serves many), not folded.
    local param = cx.param
    return {
      f = function()
        return param(e)
      end,
      param = true,
    }
  elseif k == "column" then
    return resolve_column(e, cx)
  elseif k == "current_of" then
    return require("flatql.cursor").current_of(cx, e)
  elseif k == "routine_param" then
    -- $n of a routine's body (parser own_params)
    return routine_param(e, cx)
      or error(E.new("ERROR", ("there is no parameter $%d"):format(e.n)), 0)
  elseif k == "colref" then
    return colref(e.scope or cx.scopes[e.src or 1], e.cid, cx, e.env)
  elseif k == "subquery" then
    return subquery(e, cx)
  elseif k == "select_column" then
    return select_column(e, cx)
  elseif k == "exists" then
    return exists(e, cx)
  elseif k == "quantified" then
    return quantified(e, cx)
  elseif k == "raise" then
    return raise(e, cx)
  elseif k == "unary" then
    local x = compile(e.expr, cx)
    local f = x.f
    if e.op == "+" then
      return x
    elseif e.op == "-" or e.op == "~" then
      local g = e.op == "-" and T.negate or T.bitnot
      return fold({
        f = function(row)
          return g(f(row))
        end,
        const = x.const,
      }, function()
        return g(f())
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
    local l, r
    if op == "->" and T.refs then
      local x = require("flatql.reference").arrow(e, cx, compile)
      if x then
        return x
      end
    end
    if COMPARISON[op] then
      local ls, rs
      ls, rs, l, r = row_sides(e.left, e.right, cx)
      if ls then
        return vector_compare(op, ls, rs)
      end
    else
      -- A row value in another operator: misused, or (a subquery) of too many columns.
      for _, a in ipairs({ e.left, e.right }) do
        if a.kind == "vector" then
          E.raise("ERROR", "row value misused")
        elseif is_row(a, cx) then
          E.raise("ERROR", "sub-select returns %d columns - expected 1", #sub_plan(a, cx).names)
        end
      end
      l, r = compile(e.left, cx), compile(e.right, cx)
    end
    ---@cast l table
    ---@cast r table
    if op == "AND" or op == "OR" then
      return logical(op, l, r)
    elseif op == "||" and (COLLECTION[l.aff] or COLLECTION[r.aff]) then
      return array_concat(l, r, overload.type_of(e, cx))
    elseif op == "||" then
      -- Two binary strings give one (the standard's; SQLite's || is always TEXT).
      local lf, rf, is_blob = l.f, r.f, T.is_blob
      local x = {
        f = function(row)
          local a, b = lf(row), rf(row)
          if type(a) == "string" and type(b) == "string" then
            return a .. b
          elseif a == NULL or b == NULL then
            return NULL
          elseif is_blob(a) and is_blob(b) then
            return T.blob(a.s .. b.s)
          elseif T.is_collection(a) or T.is_collection(b) then
            local joined = array_concat(const(a), const(b), overload.type_of(e, cx))
            local f = joined.f ---@type fun(row: any): any
            return f(row)
          end
          return text(a) .. text(b)
        end,
        const = l.const and r.const,
      }
      return fold(x, x.f)
    elseif op == "->" or op == "->>" then
      -- json.c jsonExtractFunc with JSON_ABPATH: -> gives JSON, ->> an SQL value.
      if op == "->" and cx.session.flagging and require("flatql.reference").named(e) then
        require("flatql.flagging").warn(cx.session, "-> and ->>") -- (no reference's)
      end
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
    elseif op == "&" or op == "|" or op == "<<" or op == ">>" then
      local lf, rf, bitwise = l.f, r.f, T.bitwise
      local x = {
        f = function(row)
          return bitwise(op, lf(row), rf(row))
        end,
        const = l.const and r.const,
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
    if op ~= "=" and op ~= "!=" then
      array_order(cx, l.aff == "array" and l or r)
    end
    return comparison(op, l, r)
  elseif k == "is" then
    -- x IS NULL is SQLite's ISNULL (parse.y): a subquery's columns must be one.
    local re = e.right
    local isnull = re.kind == "literal" and re.value == NULL
    if isnull and not e.distinct_from and (e.left.kind == "vector" or is_row(e.left, cx)) then
      local xs = vector_items(e.left, cx)
      if xs then
        local r = vector_isnull(xs, e.negated)
        return fold(r, r.f)
      end
    end
    local l, r
    local lrow = e.left.kind == "vector" or not isnull and is_row(e.left, cx)
    local rrow = re.kind == "vector" or not isnull and is_row(re, cx)
    if not (lrow and rrow) then
      l, r = compile(e.left, cx), compile(re, cx)
      if l.aff == "row" and isnull and not e.distinct_from then
        local n = vector_isnull(sqlrow().split(l, cx), e.negated)
        return fold(n, n.f)
      elseif lrow and r.aff ~= "row" or rrow and l.aff ~= "row" then
        E.raise("ERROR", "row value misused")
      end
    else
      local ls, rs = vector_items(e.left, cx), vector_items(e.right, cx)
      local want = not e.negated
      if e.distinct_from then
        want = not want
      end
      return vector_compare(want and "is" or "is not", ls, rs)
    end
    l, r = typed_const(l, r), typed_const(r, l)
    local null_test = isnull and not e.distinct_from and l.aff == "xml"
    local aff = not null_test and compare_affinity(l.aff, r.aff) or nil
    local coll = cmpfn(collation(l, r))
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
  elseif k == "default" then
    -- DEFAULT is an INSERT's VALUES item or a SET's value, whole (executor.lua)
    E.raise("ERROR", "DEFAULT is not allowed in this context")
  elseif k == "column_default" then
    -- SET c = DEFAULT (executor.lua set_defaults): the column's default for each row
    local session, def, cid, st, mem = cx.session, e.def, e.cid, e.st, next_row(cx)
    return {
      f = function()
        return M.default_value(session, def, cid, st, mem)
      end,
    }
  elseif k == "isnull" then
    local xs = (e.expr.kind == "vector" or is_row(e.expr, cx)) and vector_items(e.expr, cx)
    if xs then
      local r = vector_isnull(xs, e.negated) -- ISNULL, NOTNULL, IS NOT NULL of a row
      return fold(r, r.f)
    end
    local x = compile(e.expr, cx)
    if x.aff == "row" then
      local r = vector_isnull(sqlrow().split(x, cx), e.negated)
      return fold(r, r.f)
    end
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
    if e.symmetric then
      -- x BETWEEN SYMMETRIC a AND b: (x BETWEEN a AND b) OR (x BETWEEN b AND a) (PostgreSQL
      -- gram.y's rewrite; x, a and b computed twice).
      local either = {
        kind = "binary",
        op = "OR",
        left = { kind = "between", expr = e.expr, low = e.low, high = e.high },
        right = { kind = "between", expr = e.expr, low = e.high, high = e.low },
      }
      if e.negated then
        return compile({ kind = "unary", op = "NOT", expr = either }, cx)
      end
      return compile(either, cx)
    end
    if
      is_row(e.expr, cx)
      or is_row(e.low, cx)
      or is_row(e.high, cx)
      or T.rows and compile(e.expr, cx).aff == "row"
    then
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
    if x.aff == "xml" then
      T.no_xml("BETWEEN")
    elseif x.aff == "multiset" then
      T.no_multiset("BETWEEN")
    end
    array_order(cx, x)
    -- x >= low AND x <= high, each comparison with its own affinity and collation.
    local v = {
      f = nil,
      aff = x.aff,
      coll = x.coll,
      explicit = x.explicit,
      column = x.column,
      xtype = x.xtype,
    }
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
      coll = collations.resolve(cx.session, e.collation, e.home or cx.home),
      explicit = true,
      const = x.const,
      value = x.value,
      cid = x.cid,
      name = x.name,
    }
  elseif k == "array" then
    return array(e, cx)
  elseif k == "element" then
    return element(e, cx)
  elseif k == "multiset" then
    return require("flatql.sqlmultiset").compile(e, cx, fold, element_cast)
  elseif k == "period" then
    return require("flatql.period").compile(e, cx, fold)
  elseif k == "assign_element" then
    return assign_element(e, cx)
  elseif k == "field" then
    return sqlrow().compile(e, cx)
  elseif k == "assign_field" then
    return sqlrow().assign(e, cx)
  elseif k == "call" and e.accessor then
    return accessor(e, cx)
  elseif k == "call" then
    return call(e, cx)
  end
  if k == "table_arg" or k == "descriptor" then
    local what = k == "table_arg" and "table" or k
    E.raise("ERROR", "a %s is an argument of a table function in FROM only", what)
  end
  error("unknown expression " .. tostring(k))
end
function compile(e, cx)
  local x = compile_node(e, cx)
  if T.rows and not x.t and (M.ROWS[x.aff] or x.aff == nil and MAY_BE_ROW[e.kind]) then
    local t = overload.type_of(e, cx)
    local dom = overload.distinct(t)
    if dom and dom.structured then
      x.aff, x.t, x.distinct = "object", t, dom
    elseif T.row_type(t) then
      x.aff, x.t = "row", t
      x.type = x.type or e.kind == "cast" and e.type or nil
      if e.kind == "case" or e.kind == "call" then -- of branches, of coalesce()'s arguments
        x.f = sqlrow().naming(x.f, t --[[@as string]])
      end
    end
  end
  if distinct.any(cx.session) then
    distinct.check(e, cx)
  end
  if cx.session and cx.session.flagging then
    require("flatql.typeflag").check(e, cx)
  end
  if cx.session and cx.session.typing then
    paramtype.note(e, cx)
  end
  local set = e.session_coll or cx.session_coll
  if set and set.by then
    set = collations.of_set(set, e, cx)
    if not set and x.coll and x.coll.session then
      x.coll = x.own_coll -- (a CAST's operand's: of another character set)
    end
  end
  if set and not x.explicit and not x.xtype then
    x.own_coll, x.coll = x.coll, set -- SET COLLATION (collation.lua)
  end
  return x
end
M.compile = compile

-- The arguments of a table function that is not polymorphic (ptf.lua).
function M.no_tables(f)
  for _, a in ipairs(f.args or {}) do
    if a.kind == "table_arg" or a.kind == "descriptor" then
      local what = a.kind == "table_arg" and "table" or a.kind
      E.raise("ERROR", "%s() takes no %s for an argument", f.name, what)
    end
  end
end

---A built-in function's arguments have no names (name => value: a routine's, T524).
---@param e table a call
function M.positional(e)
  if e.arg_names then
    E.raise("ERROR", "%s() takes no named arguments", e.name)
  end
end

---An aggregate call in an expression (outside nested aggregates' arguments), or nil.
---@param e table
---@param rlm table the realm
---@param cx table? the query's context: an aggregate of an outer query's is not its
---@return table?
local function has_agg(e, rlm, cx)
  if type(e) ~= "table" then
    return nil
  end
  if e.kind == "call" then
    local n = e.star and 0 or #e.args
    if e.over then
      -- A window function is not an aggregate; its arguments and window may have some.
      local w = e.over
      local found = has_agg(e.filter, rlm, cx)
      for _, p in ipairs(w.partition or {}) do
        found = found or has_agg(p, rlm, cx)
      end
      for _, o in ipairs(w.order_by or {}) do
        found = found or has_agg(o.expr, rlm, cx)
      end
      if found then
        return found
      end
    else
      local ok, kind = pcall(rlm.find_function, rlm, e.name, n)
      if ok and kind == "aggregate" then
        M.positional(e)
        if not (cx and agg_home(e, cx)) then
          return e
        end
        return nil
      end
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
    local found = e[key] and has_agg(e[key], rlm, cx)
    if found then
      return found
    end
  end
  for _, key in ipairs({ "args", "list" }) do
    for _, a in ipairs(e[key] or {}) do
      local found = has_agg(a, rlm, cx)
      if found then
        return found
      end
    end
  end
  for _, w in ipairs(e.whens or {}) do
    local found = has_agg(w.when, rlm, cx) or has_agg(w["then"], rlm, cx)
    if found then
      return found
    end
  end
  return nil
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

---The database whose functions a table's own expressions call (DEFAULT, CHECK, generated
---columns, indexes), by the session's name: the table's, whichever is current; nil (the
---current one) for a temporary table's.
---@param session table
---@param def table
---@return string?
function M.home_of(session, def)
  if not session.dbs or not def.schema or def.schema == "temp" then
    return nil
  end
  return require("flatql.constraint").schema_of(session, def.schema, function(cat)
    return cat:def(def.schema, def.name) == def
  end)
end

-- The context of such an expression: over a row of its table.
local function table_context(session, def)
  local cx = M.context(session, { def = def, schema = def.schema }, function()
    return NULL
  end)
  cx.home = M.home_of(session, def)
  return cx
end

-- An index's or a generated column's expression calls no function that reads the table: it
-- is computed while the table's file is read.
local function reads_no_own(session, def, e, where)
  local calls = false
  local function look(node)
    calls = calls or node.kind == "call" and not node.std
    for _, v in pairs(node) do
      if not calls and type(v) == "table" and getmetatable(v) == nil then
        look(v)
      end
    end
  end
  look(e)
  local home = calls and M.home_of(session, def)
  if not home then
    return
  end
  local d, sc = session.dbs:unit_of(home)
  local read = require("flatql.assertion").reads(session, home, e)[d]
  if read and read[sc .. "\0" .. lower(def.name)] then
    E.raise("ERROR", "functions that read table %s prohibited in its %s", def.name, where)
  end
end

---A column's DEFAULT value (NULL without one), compiled once per definition; an
---identity column's next value when st (the table's store, a row being written) is given.
---@param session table { realm }
---@param def table
---@param cid integer
---@param st table?
---@param mem table? { memo? }: the row's memory of its NEXT VALUE FORs (next_row)
function M.default_value(session, def, cid, st, mem)
  local col = def.columns[cid]
  if col.identity then
    -- An identity column's next value (sequence.lua), for a row being written: a store
    -- given. A file's row without the key reads NULL (no value is used up reading it).
    if not st then
      return NULL
    end
    return require("flatql.sequence").identity_next(session, st, def, cid)
  end
  -- Its own, else its domain's (PostgreSQL's build_column_default).
  local sql = col.default_sql or (col.domain and col.domain.default)
  if not sql then
    return NULL
  end
  if not col.default_x or col.default_east ~= T.east then -- (constants of the session's zone)
    col.default_east = T.east
    local e = require("flatql.parser").parse("SELECT " .. sql)[1].columns[1].expr
    local cx = M.context(session, nil, function()
      return NULL
    end)
    cx.default_of, cx.home = col.name, M.home_of(session, def)
    e.assigned = true
    local x = compile(e, cx)
    local conv = distinct.any(session) and distinct.assign(session, col, overload.type_of(e, cx))
    col.default_x = conv
        and {
          f = function(row)
            return conv(x.f(row))
          end,
        }
      or x
    col.default_next = cx.next_row
  end
  if col.default_next then
    local memo = mem and mem.memo or {}
    col.default_next.memo = memo
    if mem then
      mem.memo = memo
    end
  end
  if st and st.owner and session.dbs then
    -- A sequence its nextval('s') names is looked for in the table's database first
    -- (sequence.lua: PostgreSQL's default names it by oid).
    local prev = session.default_unit
    session.default_unit = { d = st.owner, sc = def.schema }
    local ok, v = pcall(col.default_x.f, {})
    session.default_unit = prev
    if not ok then
      error(v, 0)
    end
    return v
  end
  return col.default_x.f({})
end

---CREATE TABLE's DEFAULTs are of types their columns take; one that does not compile yet is left
---to the first row it is for.
---@param session table
---@param def table
function M.check_defaults(session, def)
  if not distinct.any(session) then
    return
  end
  local cx = M.context(session, nil, function()
    return NULL
  end)
  cx.home = M.home_of(session, def)
  for _, col in ipairs(def.columns) do
    if col.default_sql and not col.identity then
      local e = require("flatql.parser").parse("SELECT " .. col.default_sql)[1].columns[1].expr
      cx.default_of, e.assigned = col.name, true
      if pcall(compile, e, cx) then
        distinct.assign(session, col, overload.type_of(e, cx))
      end
    end
  end
end

-- What an index's expression or its WHERE, a generated column or a CHECK constraint may not
-- hold (resolve.c notValidImpl): subqueries (but in a CHECK, the standard's F671), parameters;
-- an index's expression, a column's table. Whether it holds a subquery.
local function check_allowed(node, where, what)
  local k = node.kind
  local sub = k == "subquery"
    or k == "exists"
    or k == "quantified"
    or (k == "inlist" and (node.select or node.table))
    or not where and T.refs and require("flatql.reference").reads(node)
    or false
  if sub and where then
    E.raise("ERROR", "subqueries prohibited in %s", where)
  elseif k == "param" then
    E.raise("ERROR", "parameters prohibited in %s", where or what or "CHECK constraints")
  elseif k == "column" and node.table and where == "index expressions" then
    E.raise("ERROR", 'the "." operator prohibited in index expressions')
  end
  for _, v in pairs(node) do
    if type(v) == "table" and getmetatable(v) == nil then
      sub = check_allowed(v, where, what) or sub
    end
  end
  return sub and true or false
end

---An index's expression or WHERE (text, or parsed) compiled over a row of its table
---(build.c sqlite3CreateIndex, resolve.c NC_IdxExpr / NC_PartIdx): what = "expr" or
---"where"; or a generated column's ("generated", NC_GenCol). Raises what SQLite does of
---a subquery, a parameter, a non-deterministic function, an aggregate or a window
---function there.
---@param session table { realm }
---@param def table
---@param e table|string
---@param what "expr"|"where"|"generated"
---@return table compiled { f, coll, ... }
function M.index_expr(session, def, e, what)
  if type(e) == "string" then
    e = require("flatql.parser").parse("SELECT " .. e)[1].columns[1].expr
  end
  local where = what == "expr" and "index expressions"
    or what == "generated" and "generated columns"
    or "partial index WHERE clauses"
  check_allowed(e, where)
  local cx = table_context(session, def)
  cx.index_in = where
  cx.gen_where = what == "generated" and "a generated column" or nil
  reads_no_own(session, def, e, where)
  local x = T.in_utc(compile, e, cx)
  if what == "expr" then
    groupable(e, x, cx, "an index")
  end
  local f = x.f
  x.f = function(row) -- (the same whatever the session's zone)
    return (T.in_utc(f, row))
  end
  return x
end

-- Whether an expression may depend on the session's zone, which an index's does not: one with a
-- TIMESTAMPTZ or a TIMETZ, a column of any type, a function of times, of JSON's paths, or of the
-- user's.
local ZONE_FUNCTIONS = {}
for name in
  ([[timezone date_trunc date_part extract age overlaps make_timestamptz json_value json_query
    json_exists json_object json_array json_quote json_scalar to_json cast_format xmlcast
    xmlexists xmlquery]]):gmatch("%S+")
do
  ZONE_FUNCTIONS[name] = true
end
local function zone_bound(e, def, rlm)
  if type(e) ~= "table" or getmetatable(e) ~= nil then
    return false
  end
  local k = e.kind
  if k == "cast" then
    local aff = T.affinity(e.type)
    if
      aff == "TIMESTAMPTZ"
      or aff == "TIMETZ"
      or aff == "JSON"
      or e.format
      or xtype.resolve(rlm, e.type)
    then
      return true
    end
  elseif k == "column" then
    local cid = def.by_name[lower(e.name)]
    local aff = cid and def.columns[cid].affinity
    if aff == "TIMESTAMPTZ" or aff == "TIMETZ" or aff == "ANY" then
      return true
    end
  elseif k == "call" then
    local name = lower(e.name)
    if ZONE_FUNCTIONS[name] or not e.std and not rlm:has_function(name) then
      return true
    end
  end
  for _, v in pairs(e) do
    if zone_bound(v, def, rlm) then
      return true
    end
  end
  return false
end

---ALTER COLUMN ... TYPE's USING (PostgreSQL's transform expression) compiled over a row of
---its table: no subquery, no parameter.
---@param session table
---@param def table
---@param e table
---@return table compiled { f, ... }
---@return string? t its type (overload.lua)
function M.transform_expr(session, def, e)
  check_allowed(e, "transform expressions")
  local cx = M.context(session, { def = def, schema = def.schema }, function()
    return NULL
  end)
  local x = compile(e, cx)
  return x, (distinct.any(session) or session.flagging) and overload.type_of(e, cx) or nil
end

-- The columns a parsed expression names (unqualified or of any table: an expression of a
-- table's own row).
local function names_in(e, out)
  if type(e) ~= "table" then
    return out
  end
  if e.kind == "column" then
    out[lower(e.name)] = true
  end
  for _, v in pairs(e) do
    if type(v) == "table" and getmetatable(v) == nil then
      names_in(v, out)
    end
  end
  return out
end

---A table's generated columns, compiled once per definition: a function computing them in
---a row in place, each after the generated columns it reads (insert.c
---sqlite3ComputeGeneratedColumns), its value stored as its column's type (loose, a row that
---is read: of any length, types.store); nil without any. Raises on a loop (`generated column
---loop on "c"`) or an expression a generated column may not hold (resolve.c NC_GenCol:
---subqueries, parameters, non-deterministic functions).
---@param session table { realm }
---@param def table
---@return (fun(row: table, loose: boolean?))?
function M.generated(session, def)
  if def.gen_fn ~= nil then
    return def.gen_fn or nil
  elseif T.east ~= 0 then
    return (T.in_utc(M.generated, session, def))
  end
  local parser = require("flatql.parser")
  local exprs, order, state = {}, {}, {}
  for cid, col in ipairs(def.columns) do
    if col.generated then
      exprs[cid] = parser.parse("SELECT " .. col.generated.sql)[1].columns[1].expr
    end
  end
  local function visit(cid)
    if state[cid] == "done" then
      return
    end
    state[cid] = "busy"
    for name in pairs(names_in(exprs[cid], {})) do
      local other = def.by_name[name]
      if other and state[other] == "busy" then
        -- The column reading one being computed (expr.c:4857)
        E.raise("ERROR", 'generated column loop on "%s"', def.columns[cid].name)
      elseif other and exprs[other] then
        visit(other)
      end
    end
    state[cid] = "done"
    order[#order + 1] = cid
  end
  for cid = 1, #def.columns do
    if exprs[cid] then
      visit(cid)
    end
  end
  local fns = {}
  for k, cid in ipairs(order) do
    check_allowed(exprs[cid], "generated columns")
    reads_no_own(session, def, exprs[cid], "generated columns")
    local cx = table_context(session, def)
    cx.index_in, cx.gen_where = "generated columns", "a generated column"
    fns[k] = compile(exprs[cid], cx).f
    if distinct.any(session) then
      local t, f = overload.type_of(exprs[cid], cx), fns[k]
      local conv = distinct.assign(session, def.columns[cid], t)
      fns[k] = conv and function(row)
        return conv(f(row))
      end or f
    end
  end
  local fn = false ---@type (fun(row: table, loose: boolean?))|false
  if #order > 0 then
    local n = #order
    -- A value as its column stores it (executor's store_value: STRICT, a data type's
    -- input), else MISMATCH.
    local function stored(cid, v, loose)
      local col = def.columns[cid]
      local c = T.store(v, col, loose)
      local xt = col.xtype
      if c ~= nil and xt and xt.input then
        local ok, x = pcall(xt.input, c)
        c = ok and x or nil
      end
      if c == nil then
        E.raise(
          "MISMATCH",
          "cannot store %s value in %s column %s.%s",
          T.typeof(v):upper(),
          col.type or col.affinity,
          def.name,
          col.name
        )
      end
      return c
    end
    fn = function(row, loose)
      for k = 1, n do
        local cid = order[k]
        local v = T.in_utc(fns[k], row) -- (whatever the session's zone)
        row[cid] = stored(cid, v, loose or v == row[cid]) -- (an UPDATE keeps what a file has)
      end
    end
  end
  def.gen_fn = fn
  return fn or nil
end

---A CHECK's text parsed, and whether it holds a subquery; its tables then are the
---database's (schema, not temp), as a view's.
---@param sql string
---@param schema string?
---@return table e
---@return boolean sub
function M.parse_check(sql, schema)
  local e = require("flatql.parser").parse("SELECT " .. sql)[1].columns[1].expr
  local sub = check_allowed(e)
  if sub and schema and schema ~= "temp" then
    M.fix_schema(e, schema)
  end
  return e, sub
end

-- The subqueries of a CHECK and of an assertion (what) read tables of its own database
-- (schema) only: the standard's, for a TEMP one (9075-2 11.9 SR 5, 11.47 SR 6), and as a
-- view's (check_view_tables).
local function own_tables(session, node, schema, what)
  local function check(t)
    local db = t and t.schema and session.dbs:database(t.schema)
    if db and db ~= schema then
      E.raise("ERROR", "%s cannot reference objects in database %s", what, t.schema)
    end
  end
  for _, f in ipairs(node.from or {}) do
    check(not f.select and not f.args and f)
  end
  check(node.kind == "inlist" and node.table)
  for _, v in pairs(node) do
    if type(v) == "table" and getmetatable(v) == nil then
      own_tables(session, v, schema, what)
    end
  end
end

---A CHECK with a subquery compiled over a row of its table, planned now: its value.
---@param session table
---@param def table
---@param schema string the table's database, by the session's name
---@param c table { sql, expr? }
---@return fun(row: table): any
function M.subquery_check(session, def, schema, c)
  local e = c.expr
  if not e then
    e = M.parse_check(c.sql, schema)
  elseif schema ~= "temp" then
    M.fix_schema(e, schema)
  end
  if schema ~= "temp" then
    own_tables(session, e, schema, "a CHECK constraint")
  end
  local cx = table_context(session, def)
  cx.check = "a CHECK constraint"
  return compile(e, cx).f
end

---An assertion's condition compiled, planned now: its value (9075-2 11.47).
---@param session table
---@param schema string its database, by the session's name
---@param e table its parsed text
---@return fun(): any
function M.assertion(session, schema, e)
  check_allowed(e, nil, "assertions")
  M.fix_schema(e, schema)
  own_tables(session, e, schema, "an assertion")
  local cx = M.context(session, nil, function()
    return NULL
  end)
  cx.check = "an assertion"
  local f = compile(e, cx).f
  return function()
    return f(nil)
  end
end

---A table's CHECK constraints, compiled once per definition: a function raising
---`CHECK constraint failed: name` (the expression's text without a name) for a row where
---one is false; NULL passes (insert.c sqlite3GenerateConstraintChecks). Without CHECKs,
---nil. Also what CREATE TABLE checks of them (checks: the statement's). One with a
---subquery is not checked here: the row is noted for the statement's end (assertion.lua).
---@param session table
---@param def table
---@param checks table[]? { expr, sql, name } (CREATE TABLE's); else def.checks
---@param schema string? the session's name of the table's database (else def.schema)
---@return (fun(row: table, soft: boolean?): string?, table?)?
function M.checks(session, def, checks, schema)
  if not checks and def.check_fn ~= nil and def.check_east == T.east then
    return def.check_fn or nil
  end
  local list = checks or def.checks or {}
  local fns, later = {}, false
  for _, c in ipairs(list) do
    local e, sub
    if c.expr then
      e, sub = c.expr, check_allowed(c.expr)
    else
      e, sub = M.parse_check(c.sql)
    end
    local f
    if sub then
      if checks then -- (planned now for what is wrong with it)
        local named = c.tree and c or { sql = c.sql }
        M.subquery_check(session, def, schema or def.schema, named)
      end
      later = later or c.enforced ~= false
    else
      local cx = table_context(session, def)
      cx.check = "a CHECK constraint"
      cx.home = cx.home or c.schema ~= "temp" and c.schema or nil -- (a domain's)
      f = compile(e, cx).f
    end
    if f and c.enforced ~= false then -- (NOT ENFORCED: only its text is checked)
      fns[#fns + 1] = { f = f, name = c.name or c.sql, item = c }
    end
  end
  local fn = false ---@type (fun(row: table, soft: boolean?): string?, table?)|false
  if #fns > 0 or later then
    local name = lower(def.name)
    -- soft: the name of the first that fails returned, and it (of the list), not raised.
    fn = function(row, soft)
      if later then
        local all = session.checked or {}
        session.checked = all
        local mine = all[name] or { n = 0 }
        all[name] = mine
        if not mine[row] then
          mine[row], mine.n = true, mine.n + 1
        end
      end
      for _, c in ipairs(fns) do
        local v = c.f(row)
        if v ~= NULL and T.truth(v) == false then
          if soft then
            return c.name, c.item
          end
          require("flatql.constraint").fail(
            { def = def, item = c.item },
            "CHECK constraint failed: %s",
            c.name
          )
        end
      end
    end
  end
  if not checks then
    def.check_fn, def.check_east = fn, T.east
  end
  return fn or nil
end

-- What the parser records of where a node was written, not what it is.
local PLACE = { line = true, col = true, quoted = true, pos = true, stop = true, sql = true }
PLACE.tok, PLACE.ttok, PLACE.stok, PLACE.ntok = true, true, true, true
PLACE.home, PLACE.bound = true, true
PLACE.t = true -- (a type that overload.lua noted)

-- Whether two calls of one name have the same functions of CREATE FUNCTION to be of.
local function same_functions(session, a, b)
  if not session.dbs then
    return true
  end
  local fitting = require("flatql.routine").fitting
  local x, y = fitting(session, a, a.home, "function"), fitting(session, b, b.home, "function")
  for k = 1, math.max(#x, #y) do
    if not (x[k] and y[k]) or x[k].r.row ~= y[k].r.row then
      return false
    end
  end
  return true
end

-- t.a.x and a.x that are no column but in one (resolve_column): the field (a).x, or a member of
-- JSON, whose name is as written.
local function field_of(e)
  local of = { kind = "column", name = e.table }
  if e.member == "json" then
    return { kind = "member", expr = of, member_name = e.name }
  end
  return { kind = "field", expr = of, name = e.name }
end

---Whether two parsed expressions over one table are the same (expr.c sqlite3ExprCompare,
---as an UPSERT's target is matched with an index's expression or WHERE): names without
---regard to case, a column whatever table it is named with. With session, calls of the
---functions of two databases differ (an index's and a query's).
---@param a any
---@param b any
---@param session table?
---@return boolean
function M.same_expr(a, b, session)
  if a == b then
    return true
  end
  if type(a) ~= "table" or type(b) ~= "table" then
    return false
  end
  a, b = a.member and field_of(a) or a, b.member and field_of(b) or b
  local ma, mb = getmetatable(a), getmetatable(b)
  if ma or mb then -- values: a REAL, a blob
    return ma == mb and T.key(a) == T.key(b)
  end
  if a.kind == "column" and b.kind == "column" then
    return lower(a.name) == lower(b.name)
  elseif session and a.kind == "call" and b.kind == "call" then
    if lower(a.name) ~= lower(b.name) or not same_functions(session, a, b) then
      return false
    end
  end
  for k, v in pairs(a) do
    if not PLACE[k] then
      local w = b[k]
      if k == "name" or k == "collation" then
        if type(v) ~= "string" or type(w) ~= "string" or lower(v) ~= lower(w) then
          return false
        end
      elseif not M.same_expr(v, w, session) then
        return false
      end
    end
  end
  for k in pairs(b) do
    if not PLACE[k] and a[k] == nil then
      return false
    end
  end
  return true
end

---The value of a constant expression (LIMIT, OFFSET, VALUES, DEFAULT).
function M.value(e, cx)
  return compile(e, cx).f({})
end

-- Whether an expression has a subquery.
local function has_subquery(e)
  if type(e) ~= "table" then
    return false
  elseif e.select or e.query then
    return true
  end
  for _, v in pairs(e) do
    if type(v) == "table" and has_subquery(v) then
      return true
    end
  end
  return false
end

---@class flatql.Returning
---@field names string[]
---@field values fun(row: table): table
---@field per_row boolean

---A RETURNING clause (trigger.c codeReturningTrigger): its columns' names, as a SELECT's
---from the table, and values(row) giving its values for a row of the table as it is
---changed. Names are the table's (not the statement's alias); * is the table's columns,
---`t.*` an error; aggregates and window functions are misused. A subquery in it is run
---again for each row, so it sees the table as the row's change left it (SQLite makes a
---subquery reading the table correlated).
---@param session table
---@param cols table[] the parsed RETURNING list
---@param def table the table's definition
---@param schema string
---@param store table?
---@param param fun(e: table): flatql.Value
---@return flatql.Returning
function M.returning(session, cols, def, schema, store, param)
  local cx = M.context(session, { def = def, schema = schema, store = store }, param)
  return M.returning_in(cx, cols)
end

---RETURNING's columns compiled in a context whose scopes are a statement's tables (a
---MERGE's target and source): * their columns, in order; table.* one's, for a MERGE.
---@param cx table
---@param cols table[]
---@return flatql.Returning
function M.returning_in(cx, cols)
  local session = cx.session
  cx.clause = "returning"
  local names, fs, per_row = {}, {}, false
  local last = {} -- as a query's plan has (overload.of_column)
  for _, c in ipairs(spread(cols, cx)) do
    c = subscripted(c, cx)
    if c.star and c.table and not cx.merge_state then
      E.raise("ERROR", 'RETURNING may not use "TABLE.*" wildcards')
    elseif c.star then
      local any = false
      for k, sc in ipairs(cx.scopes) do
        if not c.table or scope_matches(sc, c.schema, c.table) then
          any = true
          for cid, col in ipairs(sc.def.columns) do
            if not col.hidden then
              local ref = { kind = "colref", src = k, cid = cid }
              local x = compile(ref, cx)
              names[#names + 1], fs[#fs + 1] = col.name, x.f
              last[#fs] = { ast = ref, cx = cx }
            end
          end
        end
      end
      if not any then
        E.raise("ERROR", "no such table: %s", c.table)
      end
    else
      local x = compile(c.expr, cx)
      local named = c.expr.kind == "column" or c.expr.accessor or c.expr.kind == "field"
      names[#names + 1] = c.alias or (named and x.name) or c.text
      fs[#fs + 1] = x.f
      last[#fs] = { ast = c.expr, cx = cx }
      per_row = per_row or has_subquery(c.expr)
    end
  end
  local n = #fs
  local function values(row)
    local vals = {}
    for i = 1, n do
      vals[i] = fs[i](row)
    end
    return vals
  end
  if per_row then
    local plain = values
    values = function(row)
      local saved = session.runs
      session.runs = {} -- a run of its own for rows_of (a new key), the statement's after
      local ok, vals = pcall(plain, row)
      session.runs = saved
      if not ok then
        error(vals, 0)
      end
      return vals
    end
  end
  return { names = names, values = values, per_row = per_row, last = last }
end

-- Access through indexes --------------------------------------------------------------

-- The conjuncts of an expression (its AND's terms).
local function conjuncts(e, out)
  out = out or {}
  if e.kind == "binary" and e.op == "AND" then
    conjuncts(e.left, out)
    conjuncts(e.right, out)
  else
    out[#out + 1] = e
  end
  return out
end

local RANGE_OP = { ["<"] = "lt", ["<="] = "le", [">"] = "gt", [">="] = "ge", ["="] = "eq" }
local FLIPPED = { lt = "gt", le = "ge", gt = "lt", ge = "le", eq = "eq", is = "is" }

-- An expression without its COLLATE.
local function bare(e)
  while e.kind == "collate" do
    e = e.expr
  end
  return e
end

---An index's expression or WHERE parsed, its calls of its table's database.
---@param session table
---@param def table its table's
---@param sql string
---@return table
function M.index_tree(session, def, sql)
  local e = require("flatql.parser").parse("SELECT " .. sql)[1].columns[1].expr
  local home = M.home_of(session, def)
  if home then
    M.fix_schema(e, home)
  end
  return e
end

-- The parsed expression of an index's term n (an expression term), and of its WHERE.
local function ix_expr(ix, n, cx, def)
  ix.asts = ix.asts or {}
  local a = ix.asts[n]
  if not a then
    a = bare(M.index_tree(cx.session, def, ix.exprs[n]))
    ix.asts[n] = a
  end
  return a
end
local function ix_where(ix, cx, def)
  if not ix.where_terms then
    ix.where_terms = conjuncts(M.index_tree(cx.session, def, ix.where_sql))
  end
  return ix.where_terms
end

-- What a WHERE's conjuncts can ask of an index: { x (the side of this table's row,
-- compiled), ast, op ("eq", "is", "in", "lt", "le", "gt", "ge"), vals (functions of
-- nothing: constants, parameters, outer columns), coll, aff }: the comparison's collation
-- and affinity, as compiled.
local function index_terms(where, cx)
  local terms = {}
  local function side(e)
    local saved = cx.used
    cx.used = {}
    local x = compile(e, cx)
    local free = next(cx.used) == nil
    cx.used = saved
    return x, free
  end
  local function add(x, ast, op, vals, coll, aff)
    local cname = coll and lower(coll.name) or "binary"
    terms[#terms + 1] = { x = x, ast = ast, op = op, vals = vals, cname = cname, aff = aff }
  end
  local function compared(le, re, op)
    if is_row(le, cx) or is_row(re, cx) then
      return -- a row value's comparison is not a term of one column
    end
    local l, lfree = side(le)
    local r, rfree = side(re)
    if l.aff == "row" or r.aff == "row" then
      return -- nor is one with an expression that gives rows
    end
    l, r = typed_const(l, r), typed_const(r, l)
    local coll, aff = collation(l, r), compare_affinity(l.aff, r.aff)
    if lfree and not rfree then
      l, r, lfree, rfree, le, op = r, l, rfree, lfree, re, FLIPPED[op]
    end
    if not lfree and rfree then
      add(l, le, op, { r.f }, coll, aff)
    end
  end
  for _, e in ipairs(conjuncts(where)) do
    local k = e.kind
    if k == "binary" and RANGE_OP[e.op] then
      compared(e.left, e.right, RANGE_OP[e.op])
    elseif k == "is" and (e.negated == true) == (e.distinct_from == true) then
      compared(e.left, e.right, "is")
    elseif k == "isnull" and not e.negated then
      local x, free = side(e.expr)
      if not free and x.aff ~= "row" then
        add(x, e.expr, "is", {
          function()
            return NULL
          end,
        }, x.coll, nil)
      end
    elseif k == "between" and not e.negated and not e.symmetric then
      compared(e.expr, e.low, "ge")
      compared(e.expr, e.high, "le")
    elseif k == "like" and not e.negated and not e.escape then
      -- x LIKE / GLOB a value: for an index type with the operator (design 16.13).
      local x, free = side(e.expr)
      local p, pfree = side(e.pattern)
      if not free and pfree then
        add(x, e.expr, e.op:upper(), { p.f }, nil, nil)
      end
    elseif k == "call" and e.args and #e.args == 2 and not e.star and not e.filter then
      -- f(x, a value): for an index type whose operators name f.
      local x, free = side(e.args[1])
      local v, vfree = side(e.args[2])
      if not free and vfree then
        add(x, e.args[1], e.name:upper(), { v.f }, nil, nil)
      end
    elseif
      k == "inlist"
      and not e.negated
      and e.list
      and #e.list > 0
      and not is_row(e.expr, cx)
    then
      local x, free = side(e.expr)
      if not free and x.aff ~= "row" then
        local vals, ys, all = {}, {}, true
        for i, a in ipairs(e.list) do
          local y, yfree = side(a)
          all = all and yfree
          ys[i] = typed_const(y, x)
          vals[i] = ys[i].f
        end
        if all then
          -- the left side's affinity (expr.c exprINAffinity)
          add(x, e.expr, "in", vals, list_collation(x, ys), x.aff)
        end
      end
    end
  end
  return terms
end

-- Whether a term asks of an index's term n: its column or its expression, with its
-- collation.
local function fits(t, ix, n, cx, def)
  local cid = ix.cols[n]
  if cid then
    if t.x.cid ~= cid then
      return false
    end
  elseif not M.same_expr(bare(t.ast), ix_expr(ix, n, cx, def), cx.session) then
    return false
  end
  local names = ix.lcolls
  if not names then
    names = {}
    for k = 1, #ix.cols do
      names[k] = lower(ix.colls[k] or "binary")
    end
    ix.lcolls = names
  end
  if not t.cname then -- an ORDER BY term
    t.cname = t.coll and lower(t.coll.name) or "binary"
  end
  return t.cname == names[n]
end

-- Whether a partial index may serve a WHERE: each of its WHERE's terms is one of the
-- WHERE's (where.c whereUsablePartialIndex, simplified).
local function implied(ix, where_terms, cx, def)
  if not ix.where_sql then
    return true
  end
  for _, need in ipairs(ix_where(ix, cx, def)) do
    local found = false
    for _, have in ipairs(where_terms) do
      if M.same_expr(need, have, cx.session) then
        found = true
        break
      end
    end
    if not found then
      return false
    end
  end
  return true
end

-- Whether a query's own expressions may be another value than an index's: they are computed in
-- the session's zone, an index's in UTC.
local function other_zone(ix, cx, def)
  if T.east == 0 or not (ix.get or ix.where_sql) then
    return false
  end
  local bound = ix.zone_bound
  if bound == nil then
    bound = false
    local parser = require("flatql.parser")
    local texts = { ix.where_sql }
    for n = 1, #ix.cols do
      texts[#texts + 1] = ix.exprs and ix.exprs[n] or nil
    end
    for _, sql in ipairs(texts) do
      local e = type(sql) == "string" and parser.parse("SELECT " .. sql)[1].columns[1].expr or sql
      bound = bound or zone_bound(e, def, cx.session.realm)
    end
    ix.zone_bound = bound
  end
  return bound
end

local EQ_RANK = { eq = 1, is = 2, ["in"] = 3 }
local COMPARING =
  { eq = true, is = true, ["in"] = true, lt = true, le = true, gt = true, ge = true }

-- Whether a term's side is an index's only term (its collation not asked: an operator of
-- the index's type).
local function same_target(t, ix, cx, def)
  local cid = ix.cols[1]
  if cid then
    return t.x.cid == cid
  end
  return M.same_expr(bare(t.ast), ix_expr(ix, 1, cx, def), cx.session)
end

-- How an index can serve terms: { ix, eqs = { term per leading column }, lo, hi (range
-- terms of the next one), score }, or { ix, op = a term of an operator of its type,
-- score }, or nil.
local function fit(ix, terms, cx, def)
  local eqs = {}
  for n = 1, ix.eq and #ix.cols or 0 do
    local found
    for _, t in ipairs(terms) do
      local r = EQ_RANK[t.op]
      if r and fits(t, ix, n, cx, def) and (not found or r < EQ_RANK[found.op]) then
        found = t
      end
    end
    if not found then
      break
    end
    eqs[n] = found
  end
  local lo, hi
  if ix.ordered and #eqs < #ix.cols then
    local n = #eqs + 1
    for _, t in ipairs(terms) do
      if fits(t, ix, n, cx, def) then
        if (t.op == "gt" or t.op == "ge") and not lo then
          lo = t
        elseif (t.op == "lt" or t.op == "le") and not hi then
          hi = t
        end
      end
    end
  end
  local full = #eqs == #ix.cols
  if #eqs == 0 and not lo and not hi then
    if #ix.cols == 1 then
      local ops = index.operators(ix.type)
      for _, t in ipairs(terms) do
        if not COMPARING[t.op] and ops[t.op] and same_target(t, ix, cx, def) then
          return { ix = ix, op = t, eqs = {}, score = 5 }
        end
      end
    end
    return nil
  end
  if not ix.ordered and not full then
    return nil -- a hash finds whole keys only
  end
  return {
    ix = ix,
    eqs = eqs,
    lo = lo,
    hi = hi,
    -- A whole key of a UNIQUE index, then more columns equal, then a range.
    score = (full and ix.map and not ix.where and 1000 or 0) + #eqs * 10 + ((lo or hi) and 1 or 0),
  }
end

-- The value a term compares with, now: its affinity applied (NULL: nothing matches, but
-- for IS).
local EQUALS = { eq = true, ["in"] = true }
local function term_values(t)
  local out = {}
  for _, f in ipairs(t.vals) do
    local _, v = apply(t.aff, NULL, f({}))
    if t.op == "is" or not (v == NULL or EQUALS[t.op] and T.equals_none(v)) then
      out[#out + 1] = v
    end
  end
  return out
end

-- The keys a fit looks up now (each the values of its equal terms, an IN giving several)
-- and the range of the next column; nil when nothing can match (a value is NULL).
local function fit_keys(f)
  local eqs = f.eqs
  local keys = { {} }
  for n, t in ipairs(eqs) do
    local vs = term_values(t)
    if #vs == 0 then
      return nil
    end
    local next_keys = {}
    for _, k in ipairs(keys) do
      for _, v in ipairs(vs) do
        local nk = {}
        for i = 1, n - 1 do
          nk[i] = k[i]
        end
        nk[n] = v
        next_keys[#next_keys + 1] = nk
      end
    end
    keys = next_keys
  end
  local range
  if f.lo or f.hi then
    range = {}
    for _, t in pairs({ lo = f.lo, hi = f.hi }) do
      local v = term_values(t)[1]
      if v == nil then
        return nil -- compared with NULL: never true
      end
      if t.op == "gt" or t.op == "ge" then
        range.lo, range.lo_incl = v, t.op == "ge"
      else
        range.hi, range.hi_incl = v, t.op == "le"
      end
    end
  end
  return keys, range
end

-- Whether an index can miss rows of these keys (index.misses).
local function fit_misses(ix, n, keys, range)
  for _, k in ipairs(keys) do
    for i = 1, n do
      if index.misses(ix, i, k[i]) then
        return true
      end
    end
  end
  return range ~= nil and (index.misses(ix, n + 1, range.lo) or index.misses(ix, n + 1, range.hi))
end

-- How many rows a fit gives now, about (index.count): 0 when nothing can match; nil when
-- not known (an operator's, a type without count, a key with NULL on a hash index).
local function fit_count(f, st)
  if f.op then
    return nil
  end
  local keys, range = fit_keys(f)
  if not keys then
    return 0
  end
  local ix, n = f.ix, 0
  for _, k in ipairs(keys) do
    if not ix.ordered then
      for _, v in ipairs(k) do
        if v == NULL then
          return nil
        end
      end
    end
    local c = index.count(st, ix, k, range)
    if not c then
      return nil
    end
    n = n + c
  end
  return n
end

-- The rows a fit gives now: in the table's order, or (ordered: a list index whose
-- equality terms have one value each) an iterator in the index's order, backward when
-- asked. nil when the index cannot serve these values (IS NULL on a hash index, a date/time
-- value beside texts: index.misses): scan.
---@return (table[]|fun(): table?)?
local function fit_rows(f, st, ordered, backward)
  local ix = f.ix
  local eqs = f.eqs
  if f.op then
    -- An operator of the index's type: its rows, candidates when it is lossy (the WHERE
    -- is asked of each still).
    local v = f.op.vals[1]({})
    if v == NULL then
      return {}
    end
    local cost = ix.type.cost
    ix.ctx.st = st
    if cost and cost(ix.ctx, ix.data, f.op.op, v, #st.rows) >= #st.rows then
      return nil
    end
    return index.lookup(st, ix, f.op.op, v)
  end
  if ix.map and #eqs == 1 and #ix.cols == 1 and eqs[1].op == "eq" and #eqs[1].vals == 1 then
    -- The commonest: a UNIQUE column = a value.
    local t = eqs[1]
    local _, v = apply(t.aff, NULL, t.vals[1]({}))
    if v == NULL then
      return {}
    elseif index.misses(ix, 1, v) then
      return nil
    end
    return { ix.map[T.tuple_key({ v }, 1, ix.keyfns)] }
  end
  local keys, range = fit_keys(f)
  if not keys then
    return {}
  elseif fit_misses(ix, #eqs, keys, range) then
    return ordered and index.resorted(st, ix, #eqs, backward) or nil
  end
  if not ix.ordered then
    if #keys == 1 then -- a key: its rows, in the table's order
      for _, v in ipairs(keys[1]) do
        if v == NULL then
          return nil
        end
      end
      return index.find(st, ix, keys[1])
    end
    local out, seen = {}, {}
    for _, k in ipairs(keys) do
      for _, v in ipairs(k) do
        if v == NULL then
          return nil
        end
      end
      for _, row in ipairs(index.find(st, ix, k)) do
        if not seen[row] then
          seen[row] = true
          out[#out + 1] = row
        end
      end
    end
    if #keys > 1 then
      index.table_order(st, out)
    end
    return out
  end
  if ordered then
    local list, first, last = index.scan(st, ix, keys[1], range)
    return index.walk(ix, list, first, last, backward)
  end
  local out, seen = {}, {}
  for _, k in ipairs(keys) do
    local list, first, last = index.scan(st, ix, k, range)
    for i = first, last do
      local row = list[i]
      if not seen[row] then
        seen[row] = true
        out[#out + 1] = row
      end
    end
  end
  index.table_order(st, out)
  return out
end
-- EXPLAIN QUERY PLAN's text of an index a fit reads (where.c explainIndexRange): its
-- terms compared, `=` then `>` or `<` (whatever the operator); an INTEGER PRIMARY KEY's as
-- rowid.
local function fit_text(f, def)
  local ix = f.ix
  local ipk = def.rowid and ix.origin == "pk" and #ix.cols == 1 and ix.cols[1] == def.rowid
  local function term(n)
    local cid = ix.cols[n]
    if ipk then
      return "rowid"
    end
    local c = type(cid) == "number" and def.columns[cid]
    return c and c.name or "<expr>"
  end
  local parts = {}
  if f.op then
    parts[1] = term(1) .. " " .. f.op.op .. " ?"
  end
  for n = 1, #f.eqs do
    parts[#parts + 1] = term(n) .. "=?"
  end
  if f.lo then
    parts[#parts + 1] = term(#f.eqs + 1) .. ">?"
  end
  if f.hi then
    parts[#parts + 1] = term(#f.eqs + 1) .. "<?"
  end
  local what = ipk and "INTEGER PRIMARY KEY" or ("INDEX " .. ix.name)
  if #parts == 0 then
    return what
  end
  return what .. " (" .. table.concat(parts, " AND ") .. ")"
end

---EXPLAIN QUERY PLAN's line of a table read (where.c sqlite3WhereExplainOneScan): SCAN,
---SCAN ... USING INDEX (its order, all rows), SEARCH ... USING INDEX (its keys); fits
---counted when the query runs (access_plan) joined by OR.
---@param name string the table's name in the query (its alias)
---@param def table
---@param desc table? access_plan's third result
---@return string
function M.access_detail(name, def, desc)
  if not desc then
    return "SCAN " .. name
  end
  local f = desc.fits[1]
  if #desc.fits == 1 and not f.op and #f.eqs == 0 and not f.lo and not f.hi then
    return "SCAN " .. name .. " USING " .. fit_text(f, def)
  end
  local t = {}
  for i, g in ipairs(desc.fits) do
    t[i] = fit_text(g, def)
  end
  return "SEARCH " .. name .. " USING " .. table.concat(t, " OR ")
end

---How a statement reads a table's rows (design 14.4): through an index when WHERE's
---conjuncts compare its leading terms with values that read no column of this query
---(constants, parameters, an outer query's columns): `=`, `IS`, `IN (...)` on leading
---terms, then a range (`<`, `<=`, `>`, `>=`, BETWEEN) on the next one of an ordered
---index, with the comparison's collation the index's. The index fitting the most is
---chosen: a whole key of a UNIQUE one first, then the most equal terms, then a range;
---the first such in the table's order of indexes. A partial index serves a WHERE that
---has each of its WHERE's terms. opts.order: ORDER BY's terms { x, ast, desc, nulls,
---coll }; when an ordered index gives that order (after its equal terms), its rows come
---so and `ordered` is true. opts.indexed_by: the only index allowed (INDEXED BY);
---opts.not_indexed: none. Planned once; the function gives the rows when it runs: a
---list in the table's order, or (ordered) an iterator. nil: a scan. desc: what it reads,
---{ fits } (M.access_detail).
---@return (fun(): (table[]|fun(): table?))? get
---@return boolean? ordered
---@return table? desc
function M.access_plan(where, cx, store, opts)
  opts = opts or {}
  local forced = opts.indexed_by
  if opts.not_indexed or not store or #store.idx == 0 then
    return nil
  end
  local wterms = where and conjuncts(where) or {}
  if
    forced and (not implied(forced, wterms, cx, store.def) or other_zone(forced, cx, store.def))
  then
    E.raise("ERROR", "no query solution") -- where.c: a partial index the WHERE may miss
  end
  local terms = where and index_terms(where, cx) or {}
  local best, tied
  for _, ix in ipairs(store.idx) do
    if
      (not forced or ix == forced)
      and implied(ix, wterms, cx, store.def)
      and not other_zone(ix, cx, store.def)
    then
      local f = fit(ix, terms, cx, store.def)
      if f and (not best or f.score > best.score) then
        best, tied = f, { f }
      elseif f and f.score == best.score then
        tied[#tied + 1] = f
      end
    end
  end
  local order, by, backward = opts.order, nil, false
  if order and #order > 0 then
    local function order_fit(ix, k)
      if not ix.ordered or #order ~= #ix.cols - k then
        return nil
      end
      local dir
      for i, o in ipairs(order) do
        local n = k + i
        if not fits(o, ix, n, cx, store.def) then
          return nil
        end
        local same = (o.desc == true) == (ix.desc[n] == true)
        if dir == nil then
          dir = same
        elseif dir ~= same then
          return nil
        end
        if o.nulls and (o.nulls == "first") == (o.desc == true) then
          return nil -- NULLs not where the index has them
        end
      end
      return dir and "forward" or "backward"
    end
    if best and best.op then
      by = nil -- an operator's rows come in the table's order
    elseif best then
      local single = true
      for _, t in ipairs(best.eqs) do
        single = single and not (t.op == "in" and #t.vals > 1)
      end
      local d = single and order_fit(best.ix, #best.eqs)
      if d then
        by, backward = best, d == "backward"
      end
    else
      for _, ix in ipairs(store.idx) do
        if
          (not forced or ix == forced)
          and implied(ix, wterms, cx, store.def)
          and not other_zone(ix, cx, store.def)
        then
          local d = order_fit(ix, 0)
          if d then
            by, backward = { ix = ix, eqs = {} }, d == "backward"
            break
          end
        end
      end
    end
  end
  if by then
    return function()
      -- An ordered fit: never nil (a hash index gives no order).
      return fit_rows(by, store, true, backward) --[[@as fun(): table?]]
    end,
      true,
      { fits = { by } }
  elseif opts.only_order then
    return nil
  elseif best and #tied > 1 then
    -- Indexes that serve the WHERE alike: the one giving the fewest rows for this run's
    -- values, counted by each (a tie, or none counted: the first, in the table's order of
    -- indexes). Their rows are the same, in the table's order: only the time differs.
    return function()
      local pick, least = best, nil
      for _, f in ipairs(tied) do
        local c = fit_count(f, store)
        if c and (not least or c < least) then
          pick, least = f, c
        end
      end
      return fit_rows(pick, store) or store.rows --[[@as table[] ]]
    end,
      false,
      { fits = tied }
  elseif best then
    return function()
      return fit_rows(best, store) or store.rows --[[@as table[] ]]
    end,
      false,
      { fits = { best } }
  end
  return nil
end

---The index INDEXED BY names, of a table's store (build.c sqlite3IndexedByLookup).
---@return table
function M.indexed_by(store, name)
  for _, ix in ipairs(store and store.idx or {}) do
    if lower(ix.name) == lower(name) then
      return ix
    end
  end
  ---@diagnostic disable-next-line: missing-return (E.raise does not return)
  E.raise("ERROR", "no such index: %s", name)
end

---How an index can give the rows for a WHERE (access_plan without an order): a function
---giving them in the table's order, or nil.
---@return (fun(): table[])?
function M.lookup_plan(where, cx, store, opts)
  return (M.access_plan(where, cx, store, opts))
end

---The rows an index gives for a WHERE now (lookup_plan), or nil.
---@return table[]? rows
function M.lookup(where, cx, store, opts)
  local get = M.lookup_plan(where, cx, store, opts)
  return get and get()
end

-- SELECT -----------------------------------------------------------------------------

-- Order of values for ORDER BY: NULLs first ascending, last descending, unless NULLS
-- FIRST / LAST says otherwise.
-- at: the place of each term's value in a and b, its own number without it. keys: values are equal
-- only when their keys are (T.compare_keys), for what makes groups of the sorted rows.
local function order_compare(terms, at)
  return function(a, b)
    for i = 1, #terms do
      local t, k = terms[i], at and at[i] or i
      local x, y = a[k], b[k]
      local c
      if type(x) == "number" and type(y) == "number" then -- (most often)
        c = x < y and -1 or x > y and 1 or 0
        if t.desc then
          c = -c
        end
      elseif x == NULL or y == NULL then
        if x == y then
          c = 0
        else
          c = (x == NULL) == t.nulls_first and -1 or 1
        end
      else
        if t.nulls_first == (t.desc == true) and T.is_row(x) and T.is_row(y) then
          c = require("flatql.rowvalue").compare(x, y, true) -- NULLS LAST of its fields too
        else
          c = (t.keys and T.compare_keys or compare)(x, y, t.cmp)
        end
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

---windowparts.lua's of a query whose window functions are W's (as the planner's cx.win), with the
---values that they read; give: each row, in their order.
---@param mem table
---@param W table
---@param width integer
---@param row table
---@param give fun(row: table): boolean?
---@return table?
function M.window_parts(mem, W, width, row, give)
  local vals
  local late = require("flatql.windowparts").new({
    mem = mem,
    fns = W.fns,
    width = width,
    order_compare = order_compare,
    give = function(rec, values)
      vals = values
      return give(rec)
    end,
  }, row)
  if late then
    W.vals = setmetatable({}, {
      __index = function()
        return vals
      end,
    })
  end
  return late
end

---DISTINCT before what else a query's rows go through (put and finish, as chain gives them): the
---first of equal rows, in their order. When work_mem has no room for more values, rows with others
---are sorted by them, in a file, then the first of each by when they came.
---@param session table
---@param o table chain's, distinct = { keys = the columns' key functions, terms }
---@param next_put fun(row: table): boolean?
---@param next_finish fun()
---@return fun(row: table): boolean?
---@return fun()
function M.distinct(session, o, next_put, next_finish)
  local ncol, keyfns, seq = o.n, o.distinct.keys, o.width + 1
  local mem = not o.whole and spill.account(session) or nil
  local seen, kept, n, enough = {}, 0, 0, nil
  local late
  local function put(row)
    local key = T.tuple_key(row, ncol, keyfns)
    if seen[key] then
      return
    elseif late then
      n = n + 1
      row[seq] = n
      return late.add(row)
    end
    seen[key] = true
    if mem then
      local size = 60 + #key
      kept, mem.used = kept + size, mem.used + size
      if mem.used > mem.limit and kept * 8 >= mem.limit then
        late = spill.sorter(mem, seq, order_compare(o.distinct.terms))
        if not late.ready(row, seq - 1) then
          late, mem = nil, nil
        end
      end
    end
    enough = next_put(row)
    return enough
  end
  local function finish()
    if late and not enough then
      seen = {}
      local account = mem ---@cast account table
      account.used = account.used - kept
      local first = spill.sorter(account, seq, function(a, b)
        return a[seq] - b[seq]
      end)
      M.peers(late.rows(), ncol, order_compare(o.distinct.terms), keyfns, function(p, row)
        if not p.row then
          p.row = row
        end
      end, function(p)
        first.add(p.row)
      end)
      for row in first.rows() do
        row[seq] = nil
        if next_put(row) then
          break
        end
      end
    end
    next_finish()
  end
  return put, finish
end

---The values that the aggregates with DISTINCT (slots) have seen in each group. fresh(g, k, row):
---the arguments of slot k are of a value new to g, to be stepped now. When work_mem has no room for
---more values, new ones are sorted by group and value, in a file; settle(), after the last row of
---these groups, steps the first of each by step(g, k, args, keys), as they came, and lets the
---values go. min and max choose a group's row as they step (planner): theirs stay in memory.
---@param session table
---@param slots table[]
---@param step fun(g: table, k: integer, args: table, keys: table?)
---@return { fresh: (fun(g: table, k: integer, row: table): boolean), settle: fun() }
function M.distinct_values(session, slots, step)
  local mem = spill.account(session)
  local kept, late, groups = 0, {}, {}
  -- A row of the file: the group's number, the value, other arguments, the ORDER BY's, its place.
  local function record(g, slot, row)
    if not g.number then
      groups[#groups + 1] = g
      g.number = #groups
    end
    local rec, n = { g.number }, slot.n
    for i = 1, n do
      rec[1 + i] = slot.buf[i]
    end
    for i, o in ipairs(slot.order or {}) do
      rec[1 + n + i] = o.x.f(row)
    end
    return rec, 2 + n + #(slot.order or {})
  end
  local function terms(slot)
    return order_compare({
      { nulls_first = true },
      { cmp = cmpfn(slot.coll), nulls_first = true, keys = true },
    })
  end
  local function fresh(g, k, row)
    local slot = slots[k]
    local seen = g.seen[k]
    if not seen then
      seen = {}
      g.seen[k] = seen
    end
    local key = T.tuple_key(slot.buf, 1, slot.keyfns)
    if seen[key] then
      return false
    end
    local l = late[k]
    if l then
      local rec, seq = record(g, slot, row)
      l.n = l.n + 1
      rec[seq] = l.n
      l.sorter.add(rec)
      return false
    end
    seen[key] = true
    if mem and not slot.minmax then
      local size = 60 + #key
      kept, mem.used = kept + size, mem.used + size
      if mem.used > mem.limit and kept * 8 >= mem.limit then
        local rec, seq = record(g, slot, row)
        local sorter = spill.sorter(mem, seq, terms(slot))
        if sorter.ready(rec, seq - 1) then
          late[k] = { sorter = sorter, n = 0, seq = seq }
        else
          mem = nil
        end
      end
    end
    return true
  end
  local function settle()
    if mem then
      mem.used, kept = mem.used - kept, 0
    end
    for k, slot in ipairs(slots) do
      local l = late[k]
      if l then
        local function give(rec)
          local args, keys = {}, {}
          for i = 1, slot.n do
            args[i] = rec[1 + i]
          end
          for i = 1, #(slot.order or {}) do
            keys[i] = rec[1 + slot.n + i]
          end
          step(groups[rec[1]], k, args, keys)
        end
        -- (count's is the same in any order)
        local account, seq = mem, l.seq ---@cast account table
        local counts = slot.d.name == "count" and slot.d.trusted and not slot.order
        local first = not counts
          and spill.sorter(account, seq, function(a, b)
            local c = a[1] - b[1]
            return c ~= 0 and c or a[seq] - b[seq]
          end)
        local keyfns = { false, slot.keyfns and slot.keyfns[1] or false }
        M.peers(l.sorter.rows(), 2, terms(slot), keyfns, function(p, rec)
          p.first = p.first or rec
        end, function(p)
          if first then
            first.add(p.first)
          else
            give(p.first)
          end
        end)
        if first then
          for rec in first.rows() do
            give(rec)
          end
        end
        late[k] = nil
      end
    end
    for _, g in ipairs(groups) do
      g.number = nil
    end
    groups = {}
  end
  return { fresh = fresh, settle = settle }
end

---Sorted rows, those that are equal together: add(p, row) for each row, p a table of the rows
---equal to it (by the key of their first n values), and take(p) after the last of them; until one
---of the two says that it has enough.
---@param rows fun(): table?
---@param n integer
---@param cmp fun(a: table, b: table): number of the first n values
---@param keyfns table
---@param add fun(p: table, row: table): boolean?
---@param take fun(p: table): boolean?
function M.peers(rows, n, cmp, keyfns, add, take)
  local by, list, last = {}, {}, nil -- (several when a collation has texts of two keys equal)
  local function done()
    for _, p in ipairs(list) do
      if take(p) then
        return true
      end
    end
  end
  for row in rows do
    if last and cmp(last, row) ~= 0 then
      if done() then
        return
      end
      by, list = {}, {}
    end
    last = row
    local key = T.tuple_key(row, n, keyfns)
    local p = by[key]
    if not p then
      p = {}
      by[key], list[#list + 1] = p, p
    end
    if add(p, row) then
      return
    end
  end
  done()
end

---The rows of two SELECTs as UNION, INTERSECT or EXCEPT makes them one, by a function that gives
---them, sorted by their values. The left side's rows are kept (UNION: each side's), equal ones once
---but for ALL; what work_mem has no room for is sorted in a file, the right side's rows before the
---left's that are equal to them.
---@param session table
---@param o table { n = columns, keys = their key functions, terms }
---@param left fun(take: fun(row: table): boolean?)
---@param right fun(take: fun(row: table): boolean?)
---@param op string
---@return fun(take: fun(row: table): boolean?)
function M.set_operation(session, o, left, right, op)
  local n, keyfns, side = o.n, o.keys, o.n + 1
  local cmp = order_compare(o.terms)
  local union = op == "union"
  local all = op == "intersect all" or op == "except all"
  local want = op == "intersect" or op == "intersect all"
  return function(take)
    local mem = spill.account(session)
    local kept = 0
    local out, at = {}, {} -- the rows, and the place of each key's (ALL: true)
    local from_right = {} -- UNION: by place, whether it is a right one; else by key, how many
    local late
    local function add_late(row, k)
      local copy = {}
      for i = 1, n do
        copy[i] = row[i]
      end
      copy[side] = k
      late.add(copy)
    end
    local count = 0
    local function keep(row, key, is_right)
      count = count + 1
      out[count], at[key] = row, count
      if union then
        from_right[count] = is_right
      end
      if mem then
        local size = 60 + #key + spill.size(row, n)
        kept, mem.used = kept + size, mem.used + size
        if mem.used > mem.limit and kept * 8 >= mem.limit then
          late = spill.sorter(mem, side, function(a, b)
            local c = cmp(a, b)
            return c ~= 0 and c or a[side] - b[side]
          end)
          if not late.ready(row, n) then
            late, mem = nil, nil
            return
          end
          mem.used = mem.used - kept
          for i, r in ipairs(out) do
            add_late(r, union and from_right[i] and 0 or 1)
          end
          out, at = {}, {}
        end
      end
    end
    left(function(row)
      if late then
        return add_late(row, 1)
      end
      local key = T.tuple_key(row, n, keyfns)
      if all or not at[key] then
        keep(row, key, false)
      end
    end)
    right(function(row)
      if late then
        return add_late(row, 0)
      end
      local key = T.tuple_key(row, n, keyfns)
      local i = at[key]
      if not union then
        if i then
          from_right[key] = (from_right[key] or 0) + 1
        end
      elseif not i then
        keep(row, key, true)
      elseif not from_right[i] then
        -- (the right side's takes the left's place: SQLite's temporary index overwrites it)
        out[i], from_right[i] = row, true
      end
    end)
    if late then
      -- p.row: the first of the right side's, else of the left's; p.n: the right side's left over.
      return M.peers(late.rows(), n, cmp, keyfns, function(p, row)
        local is_left = row[side] == 1
        row[side] = nil
        if union then
          p.row = p.row or row
        elseif not is_left then
          p.n = (p.n or 0) + 1
        elseif not all then
          p.row = p.row or row
        else
          local matched = (p.n or 0) > 0
          if matched then
            p.n = p.n - 1
          end
          return matched == want and take(row)
        end
      end, function(p)
        return p.row and (union or (p.n ~= nil) == want) and take(p.row)
      end)
    end
    if not union then
      -- Of m equal rows on the left and n on the right, INTERSECT ALL keeps min(m, n) and
      -- EXCEPT ALL max(m - n, 0), the left side's first (PostgreSQL nodeSetOp.c).
      local some = {}
      for _, row in ipairs(out) do
        local key = T.tuple_key(row, n, keyfns)
        local c = from_right[key] or 0
        if all and c > 0 then
          from_right[key] = c - 1
        end
        if (c > 0) == want then
          some[#some + 1] = row
        end
      end
      out = some
    end
    if mem then
      mem.used = mem.used - kept
    end
    spill.sort(out, cmp)
    for _, row in ipairs(out) do
      if take(row) then
        return
      end
    end
  end
end

---What takes a query's result rows in the order they are made and gives them to take(row), in
---turn: DISTINCT, ORDER BY, OFFSET and LIMIT. Returns put(row), which says when it has enough, and
---finish(), which gives what waited for the last.
---@param session table
---@param o table { limits, terms, at (order_compare), n = columns, width = with the terms' values
---  after them, ties, distinct (M.distinct), whole = the rows' own tables are wanted }
---@param take fun(row: table): boolean?
---@param max integer?
---@return fun(row: table): boolean?
---@return fun()
function M.chain(session, o, take, max)
  local limit, offset = o.limits()
  local lim = limit
  if max and (not lim or max < lim) then
    lim = max
  end
  local last = lim and offset + lim or nil
  local n = 0
  local function give(row)
    n = n + 1
    if n > offset and not (last and n > last) and take(row) then
      return true
    end
    return last and n >= last
  end
  local put, finish = give, function() end
  if #o.terms > 0 then
    local ncol, width = o.n, o.width
    local cmp = order_compare(o.terms, o.at)
    local ties = o.ties and lim == limit and last and last > offset
    -- (with a LIMIT the first rows only)
    local best = not ties and last or nil --[[@as integer?]]
    local mem = not o.whole and spill.account(session) or nil
    local sorter = spill.sorter(mem, width, cmp, best)
    put = sorter.add
    finish = function()
      local final -- the last row's ORDER BY values
      for row in sorter.rows() do
        local over = ties and n >= last
        if over and cmp(row, final) ~= 0 then
          return
        elseif ties and n + 1 == last then
          final = {}
          for i = 1, width do
            final[i] = row[i]
          end
        end
        for i = ncol + 1, width do
          row[i] = nil
        end
        if over then
          -- FETCH ... WITH TIES: the rows equal to the last in ORDER BY's terms too
          -- (PostgreSQL nodeLimit.c LIMIT_WINDOWEND_TIES).
          if take(row) then
            return
          end
        elseif give(row) and not (ties and n == last) then
          return
        end
      end
    end
  end
  if o.distinct then
    return M.distinct(session, o, put, finish)
  end
  return put, finish
end

-- LIMIT and OFFSET must be integers (vdbe.c OP_MustBeInt): text that is a number counts,
-- a REAL only when it is integral.
local function limit_value(x)
  local v = numeric_aff(x.f({}))
  if type(v) == "boolean" then
    return v and 1 or 0
  elseif type(v) == "number" then
    return v
  elseif T.is_real(v) and v.n == math.floor(v.n) then
    return v.n
  elseif T.is_decimal(v) then
    if require("flatql.numeric").integral(v) then
      return v.n
    end
  elseif T.is_decfloat(v) then
    local n = T.coerce(v, "INTEGER") --[[@as number?]]
    if n then
      return n
    end
  end
  E.raise("MISMATCH", "datatype mismatch")
end

-- LIMIT and OFFSET, computed when the query runs (a parameter's value is the run's): a
-- function giving the limit (nil: none) and the offset.
local function limits_of(s, cx, whole)
  local lx = whole and s.limit and compile(s.limit, cx)
  local ox = whole and s.offset and compile(s.offset, cx)
  distinct.refuse(whole and s.limit, cx, "argument of LIMIT", "a number")
  distinct.refuse(whole and s.offset, cx, "argument of OFFSET", "a number")
  return function()
    local limit = lx and limit_value(lx) ---@type number?
    local offset = ox and limit_value(ox) or 0
    if offset < 0 then
      offset = 0
    end
    if limit and limit < 0 then
      limit = nil
    end
    return limit, offset
  end
end

-- A FROM subquery's columns as a table's (select.c sqlite3ColumnsFromExprList,
-- sqlite3SubqueryColumnTypes): its result names, a TRUE / FALSE name as columnN, a name
-- seen before made unique with ":N"; each column's affinity (none when its expression
-- has none) and collation.
local AFF_NAME = {
  integer = "INTEGER",
  real = "REAL",
  decimal = "DECIMAL",
  decfloat = "DECFLOAT",
  numeric = "NUMERIC",
  text = "TEXT",
  json = "JSON",
  blob = "BLOB",
  date = "DATE",
  time = "TIME",
  timetz = "TIMETZ",
  timestamp = "TIMESTAMP",
  timestamptz = "TIMESTAMPTZ",
  interval = "INTERVAL",
  array = "ARRAY",
  multiset = "MULTISET",
  row = "ROW",
  object = "OBJECT",
  xml = "XML",
}
-- quals: the tables of the columns of joins in parentheses (their select's quals), whose
-- names stay as they are (select.c:6716, SF_NestedFrom), each found by its table.
local function subquery_def(plan, alias, k, names, quals)
  local columns, by_name = {}, {}
  for i, name in ipairs(plan.names) do
    local nm = names and names[i] or name
    local l = lower(nm)
    if l == "true" or l == "false" then
      nm = "column" .. i
    end
    local cnt = 0
    while by_name[lower(nm)] and not quals do
      cnt = cnt + 1
      nm = (nm:gsub(":%d+$", "")) .. ":" .. cnt
    end
    local m = plan.cols[i]
    columns[i] = {
      name = nm,
      type = m.type,
      affinity = AFF_NAME[m.aff],
      collation = m.coll and not m.coll.conflict and m.coll.name or nil,
      coll_row = m.coll and m.coll.row, -- a user's own (collation.lua)
      undetermined = m.coll and m.coll.conflict and m.coll or nil, -- (collation.lua)
      qual = quals and quals[i] or nil, -- false: a USING column of them, no table
      meta = m,
    }
    by_name[lower(nm)] = by_name[lower(nm)] or i
  end
  local name = alias or ("(subquery-%d)"):format(k)
  return {
    name = name,
    columns = columns,
    by_name = by_name,
    nested = quals ~= nil or nil,
    plan = plan, -- (nullable.lua)
  }
end

M.subquery_def = subquery_def

-- AS alias (names) of a FROM term with n columns: the names, checked (PostgreSQL
-- parse_relation.c buildRelationAliases: fewer names than columns leave the rest as they
-- are).
local function column_list(names, n, alias)
  if names and #names > n then
    E.raise(
      "ERROR",
      'table "%s" has %d columns available but %d columns specified',
      alias,
      n,
      #names
    )
  end
  return names
end

-- names (AS alias (names)) over base (a CTE's or a view's own names, or nil): the first
-- given, the rest as they were.
local function over(names, base)
  if not names then
    return base
  end
  local out = {}
  for i, n in ipairs(base or {}) do
    out[i] = n
  end
  for i, n in ipairs(names) do
    out[i] = n
  end
  return out
end

-- A table's periods where its hidden column is left out (SELECT * FROM it).
local function periods_shown(def)
  local mark = def.sysperiod and def.sysperiod.mark
  if not mark then
    return def.periods
  end
  local out = {}
  for name, per in pairs(def.periods) do
    local from, to = per.from, per.to
    out[name] = setmetatable({
      from = from > mark and from - 1 or from,
      to = to > mark and to - 1 or to,
    }, { __index = per })
  end
  return out
end

-- A table definition with its first columns renamed (AS alias (names)): a copy, the
-- definition itself unchanged.
local function renamed(def, names, alias)
  column_list(names, #def.columns, alias)
  local columns, by_name = {}, {}
  for i, c in ipairs(def.columns) do
    local nc = {}
    for k, v in pairs(c) do
      nc[k] = v
    end
    nc.name = names[i] or c.name
    columns[i] = nc
    by_name[lower(nc.name)] = by_name[lower(nc.name)] or i
  end
  local copy = {}
  for k, v in pairs(def) do
    copy[k] = v
  end
  copy.columns, copy.by_name = columns, by_name
  return copy
end

-- What a plan tells of its columns: affinity, collation and whether it is a column (whose
-- collation is BINARY at least), for comparisons with it (IN, FROM subqueries).
local function column_meta(x)
  return {
    aff = x.aff,
    coll = x.coll,
    column = x.column,
    type = x.type,
    explicit = x.explicit,
    own_coll = x.own_coll,
    cid = x.cid,
    src = x.src,
    distinct = x.distinct,
    t = M.ROWS[x.aff] and x.t or nil,
  }
end

-- Every table a query names without a database, in db (attach.c sqlite3FixSelect: a view
-- reads its own database's tables), but for the names of the CTEs in force there (ctes,
-- lower-cased). Walks the whole tree: FROM, subqueries, IN table, WITH.
local function fix_schema(node, db, seen, ctes)
  local kind = node.kind
  if kind == "insert" or kind == "update" or kind == "delete" or kind == "merge" then
    node.schema = node.schema or db -- a trigger's statement's table
  elseif kind == "call" or kind == "cast" or kind == "collate" then
    node.home = node.home or db -- a routine or a domain of its database's (routine.lua find)
  end
  seen = seen or {}
  if seen[node] then
    return
  end
  seen[node] = true
  if node.ctes then
    local inner = {}
    for k in pairs(ctes or {}) do
      inner[k] = true
    end
    for _, c in ipairs(node.ctes.list) do
      inner[lower(c.name)] = true
    end
    ctes = inner
  end
  ctes = ctes or {}
  if node.from then
    for _, f in ipairs(node.from) do
      if f.args then
        f.home = f.home or db -- a function of its database's, as a call's
      elseif f.name and not f.schema and not ctes[lower(f.name)] then
        f.schema = db
      end
    end
  end
  local src = kind == "merge" and node.source
  if src and src.name and not src.schema and not ctes[lower(src.name)] then
    src.schema = db
  end
  if node.kind == "inlist" and node.table and not node.table.schema then
    if not ctes[lower(node.table.name)] then
      node.table.schema = db
    end
  end
  for _, v in pairs(node) do
    if type(v) == "table" and getmetatable(v) == nil then
      fix_schema(v, db, seen, ctes)
    end
  end
end

M.fix_schema = fix_schema

---A view's query (its select and column names), parsed once per definition and database
---name; a view not TEMP reads the tables of its database (schema: the name it is found
---by, an attached database's, where its definition says main). Its WITH CHECK OPTION
---("cascaded", "local") third.
---A view of a type (typedview.lua) also needs the session; only: its own rows, not its subviews'.
---@param def table a view's definition
---@param schema string
---@param session table?
---@param only boolean?
---@return table select, string[]? columns, string? check_option
function M.view_query(def, schema, session, only)
  if def.of_type then
    return require("flatql.typedview").query(session --[[@as table]], def, schema, only)
  end
  if not def.query or def.query_schema ~= schema then
    local s = require("flatql.parser").parse(def.sql)[1]
    if schema ~= "temp" then
      fix_schema(s.select, schema)
    end
    def.query, def.query_columns, def.query_schema = s.select, s.columns, schema
    def.query_check = s.check_option or false
    def.query_sql = s.select_sql -- its text (INFORMATION_SCHEMA.VIEWS)
  end
  return def.query, def.query_columns, def.query_check or nil
end

-- A view's plan (select.c, a view is a subquery in FROM). A view that names itself, at
-- any depth, is circularly defined.
local function view_plan(session, schema, def, param, only)
  local key = schema .. "\0" .. lower(def.name)
  if def.of_type then -- (a view of a type reads itself ONLY, and its subviews)
    only = only or not require("flatql.typedview").below(def)[1]
    key = key .. (only and "\0only" or "")
  end
  local busy = session.views_busy or {}
  session.views_busy = busy
  if busy[key] then
    E.raise("ERROR", "view %s is circularly defined", def.name)
  end
  local sel, names = M.view_query(def, schema, session, only)
  busy[key] = true
  local ctes, trigger, body = session.ctes, session.trigger, session.routine_body
  -- A view does not see the WITH clauses around the query reading it, nor a trigger's NEW,
  -- nor the parameters of a routine whose body reads it.
  session.ctes, session.trigger, session.routine_body = nil, nil, nil
  local ok, plan = pcall(M.select, session, sel, param, nil)
  session.ctes, session.trigger, session.routine_body = ctes, trigger, body
  busy[key] = nil
  if not ok then
    error(plan, 0)
  end
  if def.of_type then
    require("flatql.typedview").type_columns(session, def, schema, plan, only)
  elseif names and #names ~= #plan.names then
    E.raise("ERROR", "expected %d columns for '%s' but got %d", #names, def.name, #plan.names)
  end
  return plan, names
end

M.view_plan = view_plan

---A view's columns (names, affinities), as a query of it sees them.
---@param session table
---@param schema string
---@param def table a view's definition
---@param only boolean? as view_query's
---@return table def a definition of its columns
function M.view_def(session, schema, def, only)
  local plan, names = view_plan(session, schema, def, function()
    return NULL
  end, only)
  return subquery_def(plan, def.name, 1, names)
end

-- Common table expressions --------------------------------------------------------------

-- The WITH clauses in force while a statement is planned are session.ctes, the innermost
-- first: { list = { [lower name] = cte }, up = the clause outside, outer = the context of
-- the query around the one the clause belongs to }. A cte is { ast, name, env, plan, err }
-- and, while its recursive SELECTs are planned, { rec_term, rec_def, rec_store }.
local function with_env(session, ctes, outer)
  local env = { up = session.ctes, outer = outer, list = {} }
  for _, c in ipairs(ctes.list) do
    local r = c.result -- computed already (M.compute_ctes)
    env.list[lower(c.name)] =
      { ast = r and r.ast or c, name = c.name, env = env, plan = r and r.plan }
  end
  return env
end

---fn(...) with the WITH clause ctes in force (and the clauses before after it, even when
---it fails).
---@param session table
---@param ctes table a statement's WITH clause (parser: { recursive, list })
---@param outer table? the context of the query around the statement
---@param fn function
---@return any
function M.with_ctes(session, ctes, outer, fn, ...)
  local saved = session.ctes
  session.ctes = with_env(session, ctes, outer)
  local ok, res = pcall(fn, ...)
  session.ctes = saved
  if not ok then
    error(res, 0)
  end
  return res
end

-- The CTE a FROM name without a database names: the innermost of that name (select.c
-- searchWith).
local function find_cte(session, name)
  local l = lower(name)
  local env = session.ctes
  while env do
    local c = env.list[l]
    if c then
      return c
    end
    env = env.up
  end
  return nil
end
M.find_cte = find_cte
M.has_agg = has_agg

---A data change delta table that delta.lua has not run.
---@param f table FROM's item
function M.refuse_delta(f)
  E.raise(
    "UNSUPPORTED",
    "%s TABLE (...) stands alone in the FROM of a statement's query or of its WITH clause's, not "
      .. "in a view, a function, a trigger, a cursor or an expression's subquery",
    f.delta.delta:upper()
  )
end

-- TABLESAMPLE's WHERE over a table's rows (def): stdfunctions tablesample of the percent,
-- whether REPEATABLE gave a seed, the seed, and the row's columns. BERNOULLI and SYSTEM
-- (PostgreSQL's methods; flatql has no pages, so SYSTEM samples rows as BERNOULLI does).
function sample_where(ts, def)
  local m = lower(ts.method)
  if m ~= "bernoulli" and m ~= "system" then
    E.raise("ERROR", "tablesample method %s does not exist", ts.method)
  end
  local args = {
    ts.percent,
    { kind = "literal", value = ts.seed ~= nil },
    ts.seed or { kind = "literal", value = NULL },
  }
  for _, c in ipairs(def.columns) do
    args[#args + 1] = { kind = "column", name = c.name }
  end
  return {
    kind = "call",
    name = "tablesample",
    std = "tablesample",
    args = args,
    distinct = false,
    star = false,
  }
end

-- A recursive WITH query's SEARCH and CYCLE clauses (the standard's T131-T133; PostgreSQL's
-- rewriteSearchCycle.c): the query rewritten, each side a SELECT of the query's columns
-- and the clauses' ones (stdfunctions.lua: JSON values, as flatql has no arrays):
--   SEARCH ... SET s: s from search_depth / search_breadth of the previous row's s;
--   CYCLE ... SET m TO v DEFAULT d USING p: m is v when the row's columns are in the
--   previous row's p (cycle_has), else d; p the path with them; a row whose m is v is
--   not followed.
-- The recursive side reads the previous row's columns as its own last ones.
function search_cycle(session, c, param)
  local ast = c.ast
  local q = ast.select
  local rec = q.compound and #q.compound == 1 and q.compound[1] or nil
  if not (rec and (rec.op == "union" or rec.op == "union all")) then
    E.raise("ERROR", "with a SEARCH or CYCLE clause, the WITH query must be a UNION of two queries")
  end
  ---@cast rec table
  local function std_call(name, args)
    return { kind = "call", name = name, std = name, args = args, distinct = false, star = false }
  end
  local function col(t, name)
    return { kind = "column", table = t, name = name }
  end
  local first = {}
  for k, v in pairs(q) do
    first[k] = v
  end
  first.compound, first.order_by, first.limit, first.offset, first.ctes = nil, nil, nil, nil, nil
  local names = ast.columns
  if not names then
    local saved = session.ctes
    session.ctes = c.env
    local ok, plan = pcall(M.select, session, first, param, c.env.outer)
    session.ctes = saved
    if not ok then
      error(plan, 0)
    end
    names = plan.names
  end
  local known = {}
  for _, nm in ipairs(names) do
    known[lower(nm)] = true
  end
  local added = {}
  local function new_name(nm)
    if known[lower(nm)] then
      E.raise(
        "ERROR",
        'search sequence or cycle column name "%s" already used in WITH query column list',
        nm
      )
    end
    known[lower(nm)] = true
    added[#added + 1] = nm
  end
  local function by(list)
    for _, nm in ipairs(list) do
      if not known[lower(nm)] then
        E.raise("ERROR", 'column "%s" not in WITH query column list', nm)
      end
    end
  end
  local se, cy = ast.search, ast.cycle
  if se then
    by(se.by)
    new_name(se.set)
  end
  if cy then
    by(cy.by)
    new_name(cy.set)
    new_name(cy.using)
  end
  local mark = cy and (cy.mark or { kind = "literal", value = true })
  local default = cy and (cy.default or { kind = "literal", value = false })
  -- The recursive side's reference to the query: its previous row.
  local right = rec.select
  local ref
  for _, f in ipairs(right.from or {}) do
    if not f.select and not f.schema and f.name and lower(f.name) == lower(c.name) then
      ref = f.alias or f.name
    end
  end
  if not ref then
    E.raise("ERROR", "with a SEARCH or CYCLE clause, the recursive side must read %s", c.name)
  end
  local null = { kind = "literal", value = NULL }
  -- The clauses' columns: of each of the BY columns' expressions (at), the previous row's
  -- columns (prev: nil on the first side).
  local function extra(at, prev)
    local function args_of(head, list)
      local a = { head }
      for _, nm in ipairs(list) do
        a[#a + 1] = at(nm)
      end
      return a
    end
    local cols = {}
    if se then
      local p = prev and prev(se.set) or null
      local x = std_call(se.depth and "search_depth" or "search_breadth", args_of(p, se.by))
      cols[#cols + 1] = { expr = x, alias = se.set, text = se.set }
    end
    if cy then
      local p = prev and prev(cy.using) or null
      local m = default
      if prev then
        m = {
          kind = "case",
          whens = { { when = std_call("cycle_has", args_of(p, cy.by)), ["then"] = mark } },
          ["else"] = default,
        }
      end
      cols[#cols + 1] = { expr = m, alias = cy.set, text = cy.set }
      cols[#cols + 1] =
        { expr = std_call("cycle_path", args_of(p, cy.by)), alias = cy.using, text = cy.using }
    end
    return cols
  end
  -- The first side: SELECT sub.columns, the clauses' FROM (side) AS sub (names).
  local top
  do
    local cols = {}
    for i, nm in ipairs(names) do
      cols[i] = { expr = col("sub", nm), alias = nm, text = nm }
    end
    for _, x in
      ipairs(extra(function(nm)
        return col("sub", nm)
      end))
    do
      cols[#cols + 1] = x
    end
    top = {
      kind = "select",
      distinct = false,
      columns = cols,
      from = { { select = first, alias = "sub", columns = names } },
    }
  end
  -- The recursive side: its columns, then the clauses', of its own columns' expressions
  -- (it reads the query in its FROM, which makes it the recursive one).
  local second = {}
  for k, v in pairs(right) do
    second[k] = v
  end
  second.columns = {}
  local by_col = {}
  for i, rc in ipairs(right.columns) do
    if rc.star or rc.all then
      E.raise(
        "UNSUPPORTED",
        "* in the recursive query of a SEARCH or CYCLE clause is not supported"
      )
    end
    second.columns[i] = rc
    if names[i] then
      by_col[lower(names[i])] = rc.expr
    end
  end
  for _, x in
    ipairs(extra(function(nm)
      return by_col[lower(nm)]
    end, function(nm)
      return col(ref, nm)
    end))
  do
    second.columns[#second.columns + 1] = x
  end
  if cy then
    local stop = { kind = "binary", op = "!=", left = col(ref, cy.set), right = mark }
    second.where = second.where
        and { kind = "binary", op = "AND", left = second.where, right = stop }
      or stop
  end
  top.compound = { { op = rec.op, select = second } }
  top.order_by, top.limit, top.offset = q.order_by, q.limit, q.offset
  local out = {}
  for k, v in pairs(ast) do
    out[k] = v
  end
  out.select, out.search, out.cycle = top, nil, nil
  out.columns = {}
  for i, nm in ipairs(names) do
    out.columns[i] = nm
  end
  for _, nm in ipairs(added) do
    out.columns[#out.columns + 1] = nm
  end
  return out
end

-- A CTE's plan, made once for the statement: every reference reads the same rows. Its
-- query sees the WITH clause it is part of and those outside that, not those around the
-- reference (select.c resolveFromTermToCte sets pParse->pWith). While it is planned a
-- reference to it is circular, but for the recursive ones (compound()).
local function cte_plan(session, c, param)
  if c.err then
    E.raise("ERROR", c.err, c.name)
  end
  if not c.plan and (c.ast.search or c.ast.cycle) and not c.searched then
    c.ast, c.searched = search_cycle(session, c, param), true
  end
  if not c.plan then
    local saved = session.ctes
    session.ctes = c.env
    c.err = "circular reference: %s"
    local ok, plan = pcall(M.select, session, c.ast.select, param, c.env.outer, c)
    c.err = nil
    session.ctes = saved
    if not ok then
      error(plan, 0)
    end
    local names = c.ast.columns
    if names and #names ~= #plan.names then
      E.raise("ERROR", "table %s has %d values for %d columns", c.name, #plan.names, #names)
    end
    c.plan = plan
  end
  return c.plan
end

---Computes a WITH clause's queries in their order, each once: its element's `result`, which
---every reference then reads (delta.lua: before a change of the tables). An EXPLAIN only
---plans them.
---@param session table the clauses outside this one in force
---@param ctes table the clause, its elements the caller's own
---@param param function
function M.compute_ctes(session, ctes, param)
  local saved = session.ctes
  local env = with_env(session, ctes, nil)
  local ok, err = pcall(function()
    for _, c in ipairs(ctes.list) do
      local cte = env.list[lower(c.name)]
      if not c.result then
        session.ctes = env
        local line = session.eqp and eqp.add(session, "MATERIALIZE " .. c.name, c, "materialize")
        eqp.push(session, line)
        local plan = {}
        for k, v in pairs(cte_plan(session, cte, param)) do
          plan[k] = v
        end
        eqp.pop(session, line)
        local rows = session.eqp and {} or plan.run()
        plan.feed = nil
        plan.run = function()
          return rows
        end
        cte.plan = plan
        c.result = { ast = cte.ast, plan = plan }
      end
    end
  end)
  session.ctes = saved
  if not ok then
    error(err, 0)
  end
end

-- A FROM item's table-valued function (its descriptor), or nil: one with
-- arguments, which may not name a table, a view or a CTE ("'t' is not a function"), or a
-- name of one that names no table (FROM generate_series WHERE start = 1, its arguments
-- from WHERE, as SQLite's eponymous virtual tables).
local function table_function(session, f)
  local d = session.realm:table_function(f.name)
  if not d and #f.name > 7 and f.name:sub(1, 7):lower() == "pragma_" then
    d = require("flatql.executor").pragma_function(f.name) -- pragma_table_info('t')
  end
  if not d and not f.args then
    return nil -- a table's name (the common case: nothing more to look up)
  end
  local cte = not f.schema and session.ctes and find_cte(session, f.name)
  if f.args then
    local ok = cte or pcall(session.dbs.find, session.dbs, f.schema, f.name)
    if ok then
      E.raise("ERROR", "'%s' is not a function", f.name)
    elseif not d then
      if f.schema then
        E.raise("ERROR", "no such table: %s.%s", f.schema, f.name)
      end
      E.raise("ERROR", "no such table: %s", f.name)
    end
    return d
  end
  if d and not cte and not session.dbs:exists(f.schema or session.dbs.current, f.name) then
    local ok = pcall(session.dbs.find, session.dbs, f.schema, f.name)
    if not ok then
      return d
    end
  end
  return nil
end

-- JSON_TABLE's def, and XMLTABLE's: its columns, of the types COLUMNS gives them.
local function typed_def(f, list, cx)
  local columns, by_name, convs = {}, {}, {}
  for i, c in ipairs(list) do
    local conv = returning(c.type, cx, f.home)
    convs[i] = conv
    columns[i] = {
      name = c.name,
      type = conv.distinct and conv.distinct.name or conv.base or c.type,
      affinity = conv.decl,
      collation = conv.coll and conv.coll.name or nil,
      xtype = conv.xtype,
      domain = conv.distinct, -- (its values are of it: 7.6 SR 6)
    }
    by_name[lower(c.name)] = i
  end
  local d = { name = f.name, columns = {}, params = {}, convs = convs }
  return { name = f.name, columns = columns, by_name = by_name, tvf = d }
end

-- The def of a function of the database's that returns a table (routine.lua), or nil.
local function routine_def(f, cx)
  local session = cx.session
  if not f.args then
    return nil
  end
  local routine = require("flatql.routine")
  if not f.schema and session.realm:table_function(f.name) then
    return nil
  end
  local r = routine.choose(cx, f, f.home, "function", compile)
  if not r then
    return nil
  end
  local columns, open = routine.table_function(session, r, f)
  if f.ordinality then
    columns[#columns + 1] = { name = "ordinality", type = "INTEGER" }
  end
  local def = typed_def(f, columns, cx)
  def.tvf.open = open
  return def
end

-- A table-valued function's def: its columns, then its parameters as hidden columns.
local function tvf_def(d, f)
  local columns, by_name = {}, {}
  for i, n in ipairs(d.columns) do
    columns[i] = { name = n }
  end
  if f.ordinality then
    columns[#columns + 1] = { name = "ordinality", affinity = "INTEGER", type = "INTEGER" }
  end
  for _, n in ipairs(d.params) do
    columns[#columns + 1] = { name = n, hidden = true }
  end
  for i, c in ipairs(columns) do
    by_name[lower(c.name)] = by_name[lower(c.name)] or i
  end
  return { name = f.name, columns = columns, by_name = by_name, tvf = d, ordinality = f.ordinality }
end

-- UNNEST(a, b, ...) (the standard's S091, S301; 9075-2 7.6): a column for each array, the
-- shorter ones filled with NULLs, with WITH ORDINALITY the elements' numbers after them; NULL is
-- an array of none. The columns' names are PostgreSQL's: the alias of a single one, else
-- "unnest".
local function unnest_def(f, cx)
  if f.schema or not f.args or lower(f.name) ~= "unnest" then
    return nil
  end
  local columns, by_name = {}, {}
  local widths, of_rows = {}, {} -- of an array of rows: a column for each field (7.6 SR 7 m)
  local saved = cx.used
  cx.used = {}
  for i, a in ipairs(f.args) do
    local x = compile(a, cx)
    local t = overload.collection(cx.session, overload.type_of(a, cx))
    local of, kind = overload.element_type(t)
    if (kind == "MULTISET" or x.aff == "multiset") and (f.ordinality or #f.args > 1) then
      E.raise(
        "ERROR",
        f.ordinality and "WITH ORDINALITY cannot be used with a multiset"
          or "UNNEST of several collections takes arrays only"
      )
    end
    if not of and (x.aff ~= "array" and x.aff ~= "multiset" or overload.distinct(t)) then
      if t then
        E.raise("ERROR", "function unnest(%s) does not exist", overload.name(t))
      end
      E.raise("ERROR", "could not determine the type of argument %d of unnest: CAST it", i)
    end
    local plain = overload.plain(cx.session, of)
    local ty = T.row_type(plain)
    if ty and not ty.object then -- (a structured type's values are one column: 7.6 SR 8)
      widths[i], of_rows[i] = ty.n, true
      for k = 1, ty.n do
        local type = ty.types[k] ~= "ANY" and ty.types[k] or nil
        local own = plain ~= of and T.row_type(of).types[k] or nil
        columns[#columns + 1] = {
          name = ty.names[k],
          type = type,
          affinity = type and T.affinity(type) or "ANY",
          domain = own and overload.typed(own) or nil,
        }
      end
    else
      widths[i] = 1
      columns[#columns + 1] = {
        name = #f.args == 1 and f.alias or "unnest",
        type = plain,
        affinity = plain and T.affinity(plain) or "ANY",
        domain = of and plain ~= of and overload.typed(of) or nil,
      }
    end
  end
  cx.used = saved
  if not columns[1] then
    E.raise("ERROR", "function unnest() does not exist")
  end
  if f.ordinality then
    columns[#columns + 1] = { name = "ordinality", affinity = "INTEGER", type = "INTEGER" }
  end
  for i, c in ipairs(columns) do
    by_name[lower(c.name)] = by_name[lower(c.name)] or i
  end
  local n, ordinality = #f.args, f.ordinality
  local d = { name = f.name, columns = {}, params = {}, convs = {} }
  function d.unnest(fs)
    return function(row)
      local arrays, count = {}, 0
      for i = 1, n do
        local v = fs[i](row)
        if v ~= NULL then
          if not T.is_array(v) and (not T.is_multiset(v) or n > 1 or ordinality) then
            E.raise("ERROR", "function unnest(%s) does not exist", T.type_name(v))
          end
          arrays[i], count = v, math.max(count, v.n)
        end
      end
      local rows = {}
      for k = 1, count do
        local r, at = {}, 0
        for i = 1, n do
          local v = arrays[i]
          local x = NULL
          if v and k <= v.n then
            x = v[k]
          end
          if of_rows[i] and T.is_row(x) then
            for j = 1, widths[i] do
              r[at + j] = x[j]
            end
          else
            for j = 1, widths[i] do
              r[at + j] = x -- (of a NULL row each is NULL)
            end
          end
          at = at + widths[i]
        end
        if ordinality then
          r[at + 1] = k
        end
        rows[k] = r
      end
      return rows
    end
  end
  return { name = f.name, columns = columns, by_name = by_name, tvf = d }
end

-- The ANDed terms of an expression.
local function and_terms(e, out)
  if e.kind == "binary" and e.op == "AND" then
    and_terms(e.left, out)
    and_terms(e.right, out)
  else
    out[#out + 1] = e
  end
  return out
end

local FLIP = { ["="] = "=", ["<"] = ">", ["<="] = ">=", [">"] = "<", [">="] = "<=" }

-- Whether an expression calls nothing and has no query.
local function plain(e)
  if e.kind == "call" or e.kind == "raise" or e.select or e.over then
    return false
  end
  for _, v in pairs(e) do
    if type(v) == "table" and getmetatable(v) == nil and not plain(v) then
      return false
    end
  end
  return true
end

-- The terms of WHERE that read no table of the FROM, as one test of a row, or nil. A
-- function of the database's is not called when one fails: what ends a recursive one.
local function gate(cx, terms)
  local tests = {}
  for _, t in ipairs(terms) do
    if plain(t) then
      local saved = cx.used
      cx.used = {}
      local ok, x = pcall(compile, t, cx)
      if ok and not next(cx.used) then
        tests[#tests + 1] = x.f
      end
      cx.used = saved
    end
  end
  return tests[1]
    and function(row)
      for _, f in ipairs(tests) do
        if not truth(f(row)) then
          return false
        end
      end
      return true
    end
end

-- The table-valued functions of a SELECT's FROM: their arguments (as written, then
-- `hidden = expr` terms of WHERE, which WHERE no longer checks: whereexpr.c
-- sqlite3WhereTabFuncArgs, the virtual table's omit), compiled over the FROM's row; WHERE's
-- comparisons of their columns, given to them to narrow what they make. A function whose
-- arguments read no table of the FROM gives its rows when the query runs (subs); one that
-- reads some is joined after them, its rows made for each row of theirs (sc.lateral,
-- join.lua). Returns WHERE without the terms taken.
local function table_functions(cx, subs, where)
  local scopes = cx.scopes
  -- all(row): the rows of a function for a row of FROM; deps: the tables it reads.
  local function rows_from(sc, deps, all, produce)
    if next(deps) then
      sc.lateral = { deps = deps, rows = all }
      return
    end
    local none = {}
    subs[#subs + 1] = {
      store = sc.store,
      get = function()
        return all(none)
      end,
      plan = {
        lazy = true,
        feed = function(take)
          for row in produce(none) do
            if take(row) then
              return
            end
          end
        end,
      },
    }
  end
  local outer_join = false
  for _, sc in ipairs(scopes) do
    outer_join = outer_join or sc.left or sc.right
  end
  local terms = where and and_terms(where, {}) or {}
  -- x BETWEEN a AND b as x >= a AND x <= b, to narrow by (whereexpr.c exprAnalyze)
  local extra = {}
  for _, t in ipairs(terms) do
    if t.kind == "between" and not t.negated and not t.symmetric then
      extra[#extra + 1] =
        { kind = "binary", op = ">=", left = t.expr, right = t.low, virtual = true }
      extra[#extra + 1] =
        { kind = "binary", op = "<=", left = t.expr, right = t.high, virtual = true }
    end
  end
  local taken = {}
  for k, sc in ipairs(scopes) do
    local d = sc.def.tvf
    if d and d.convs then
      -- JSON_TABLE, XMLTABLE, a function returning a table: nothing of WHERE narrows them.
      local fs, saved = {}, cx.used
      -- Its arguments see the tables before it only, not its own columns.
      local before = {}
      for m = 1, k - 1 do
        before[m] = scopes[m]
      end
      cx.used, cx.scopes = {}, before
      if d.open then
        fs = (d.arguments or require("flatql.routine").arguments)(sc.from, cx, compile)
      else
        for i, a in ipairs(sc.from.args) do
          fs[i] = compile(a, cx).f
        end
      end
      local deps = cx.used
      cx.used, cx.scopes = saved, scopes
      local all = d.unnest and d.unnest(fs)
        or d.open and d.open(fs)
        or sc.from.json_table.xml and require("flatql.sqlxml").xmltable(sc.from, fs, d.convs, cx)
        or require("flatql.sqljson").json_table(sc.from.json_table, fs, d.convs)
      local open_gate = d.open and gate(cx, terms)
      if open_gate then
        local called = all
        all = function(row)
          return open_gate(row) and called(row) or {}
        end
      end
      rows_from(sc, deps, all, function(row)
        local rows, i = all(row), 0
        return function()
          i = i + 1
          return rows[i]
        end
      end)
    elseif d then
      local f, np, nc = sc.from, #d.params, #d.columns
      -- WITH ORDINALITY: its column after the function's, before the parameters.
      local ord = sc.def.ordinality
      local po = ord and nc + 1 or nc
      local exprs = {}
      local fargs = f.args or {}
      if #fargs > np then
        E.raise("ERROR", "too many arguments on %s() - max %d", f.name, np)
      end
      for i, a in ipairs(fargs) do
        exprs[i] = a
      end
      -- A column of this table, by an expression: its index, or nil.
      local function own(e)
        if e.kind ~= "column" or e.schema then
          return nil
        end
        local cid = sc.def.by_name[lower(e.name)]
        if not cid then
          return nil
        elseif e.table then
          return scope_matches(sc, nil, e.table) and cid or nil
        end
        for m, other in ipairs(scopes) do
          if m ~= k and other.def.by_name[lower(e.name)] then
            return nil
          end
        end
        return cid
      end
      -- A narrowing (a constraint on a column, which WHERE checks anyway) may read only
      -- what cannot read this table in turn: a table, or an earlier table function or a
      -- subquery that reads none (a LATERAL one's lateral is set already). Else two
      -- joined on their columns (a.value = b.value) would each wait for the other's row,
      -- and give none.
      local function acyclic(used)
        for m in pairs(used) do
          local o = scopes[m]
          if o.lateral or (o.def.tvf and m > k) then
            return false
          end
        end
        return true
      end
      local narrow = {}
      if not (sc.left or sc.right or outer_join) then
        local all = {}
        for _, t in ipairs(terms) do
          all[#all + 1] = t
        end
        for _, t in ipairs(extra) do
          all[#all + 1] = t
        end
        for ti, t in ipairs(all) do
          local hid = t.kind == "inlist" and t.list and not t.negated and own(t.expr)
          if hid and hid > po and not exprs[hid - po] then
            -- hidden IN (a, b): the function called for each value (where.c's IN loop)
            local ok = true
            for _, e in ipairs(t.list) do
              local saved = cx.used
              cx.used = {}
              ok = pcall(compile, e, cx) and not cx.used[k] and ok
              cx.used = saved
            end
            if ok then
              exprs[hid - po] = { list = t.list }
              taken[ti] = true
            end
          end
          if t.kind == "binary" and FLIP[t.op] and not taken[ti] then
            local cid, other, op = own(t.left), t.right, t.op
            if not cid then
              cid, other, op = own(t.right), t.left, FLIP[t.op]
            end
            if cid then
              local saved = cx.used
              cx.used = {}
              local ok, x = pcall(compile, other, cx)
              local used = cx.used
              cx.used = saved
              if ok and not used[k] then
                if cid > po and op == "=" and not exprs[cid - po] and not t.virtual then
                  exprs[cid - po] = other
                  taken[ti] = true
                elseif cid <= nc and not ord and acyclic(used) then
                  -- (Not WITH ORDINALITY: its numbers count the rows WHERE does not keep.)
                  narrow[#narrow + 1] = { column = d.columns[cid], op = op, x = x, used = used }
                end
              end
            end
          end
        end
      end
      local fs, given, deps = {}, {}, {}
      for i = 1, np do
        if exprs[i] then
          local list = exprs[i].list or { exprs[i] }
          local saved = cx.used
          cx.used = {}
          local fl = {}
          for j, e in ipairs(list) do
            fl[j] = compile(e, cx).f
          end
          local used = cx.used
          cx.used = saved
          if not used[k] then -- an argument reading its own table is unusable
            for m in pairs(used) do
              deps[m] = true
            end
            fs[i], given[i] = fl, true
          end
        end
      end
      for _, c in ipairs(narrow) do
        for m in pairs(c.used) do
          deps[m] = true
        end
      end
      deps[k] = nil
      realm.table_check(d, { types = T, name = d.name }, given)
      -- Its rows for a row of the FROM (the values its arguments read).
      -- Its rows for a row of the FROM (the values its arguments read): a call for each
      -- combination of the values of its IN arguments.
      local function produce(row)
        local cons = {}
        for i, c in ipairs(narrow) do
          cons[i] = { column = c.column, op = c.op, value = c.x.f(row) }
        end
        local calls = { {} }
        for i = 1, np do
          if fs[i] then
            local vals = {}
            for j, fn in ipairs(fs[i]) do
              vals[j] = fn(row)
            end
            local more = {}
            for _, a in ipairs(calls) do
              for _, v in ipairs(vals) do
                local b = {}
                for x = 1, i - 1 do
                  b[x] = a[x]
                end
                b[i] = v
                more[#more + 1] = b
              end
            end
            calls = more
          end
        end
        local c, it, args, n = 0, nil, nil, 0
        return function()
          while true do
            local r = it and it()
            if r and args then
              for i = 1, np do
                if r[nc + i] == nil then
                  r[nc + i] = args[i] == nil and NULL or args[i]
                end
              end
              if ord then
                -- Its number in the call's rows, from 1 (nodeFunctionscan.c ordinal).
                n = n + 1
                for i = np, 1, -1 do
                  r[po + i] = r[nc + i]
                end
                r[po] = n
              end
              return r
            end
            c = c + 1
            args = calls[c]
            if not args then
              return nil
            end
            n = 0
            local ctx = { types = T, name = d.name, constraints = cons, _session = cx.session }
            it = realm.table_rows(d, ctx, args)
          end
        end
      end
      local function all(row)
        local out = {}
        for r in produce(row) do
          out[#out + 1] = r
        end
        return out
      end
      rows_from(sc, deps, all, produce)
    end
  end
  if not next(taken) then
    return where
  end
  local kept
  for ti, t in ipairs(terms) do
    if not taken[ti] then
      kept = kept and { kind = "binary", op = "AND", left = kept, right = t } or t
    end
  end
  return kept
end

-- The foreign tables of a SELECT's FROM (SQL/MED): each scanned by its wrapper when the
-- query runs, given WHERE's comparisons of its columns with a value that reads no table
-- of this query (postgres_fdw's remote_conds, postgres_fdw.c:809); WHERE still checks
-- every row. Not in an outer join, whose WHERE does not narrow its rows.
local function foreign_scans(session, cx, subs, where)
  local scopes = cx.scopes
  local outer_join = false
  for _, sc in ipairs(scopes) do
    outer_join = outer_join or sc.left or sc.right
  end
  for k, sc in ipairs(scopes) do
    if sc.def.foreign and not sc.target and not sc.base then
      local med = require("flatql.med")
      med.handler(session, sc.schema, sc.def) -- PG's error when its wrapper has none
      local quals = {}
      local function own(e)
        if e.kind ~= "column" or e.schema then
          return nil
        end
        local cid = sc.def.by_name[lower(e.name)]
        if not cid then
          return nil
        elseif e.table then
          return scope_matches(sc, nil, e.table) and cid or nil
        end
        for m, other in ipairs(scopes) do
          if m ~= k and other.def.by_name[lower(e.name)] then
            return nil
          end
        end
        return cid
      end
      -- A comparison whose other side reads no table, of BINARY collation (a wrapper compares
      -- values as they are: postgres_fdw's foreign_expr_walker sends no other collation),
      -- the value with the comparison's affinity (as the column compares it: '15' is 15 for
      -- an INTEGER column).
      local function qual(col, other, op, cid)
        local saved = cx.used
        cx.used = {}
        local ok, x = pcall(compile, other, cx)
        local used = cx.used
        cx.used = {} -- the column's own (its scope)
        local ok2, c = pcall(compile, col, cx)
        cx.used = saved
        if not (ok and ok2) or next(used) then
          return nil
        end
        x = typed_const(x, c)
        local coll = collation(c, x)
        local aff = compare_affinity(c.aff, x.aff)
        if
          (coll and coll.compare ~= T.strcmp)
          or aff == "json"
          or aff == "decfloat"
          or DATETIME_AFF[aff]
          or c.xtype
          or x.xtype
        then
          return nil
        end
        return { column = sc.def.columns[cid].name, op = op, x = x, aff = aff }
      end
      for _, t in ipairs(where and not outer_join and and_terms(where, {}) or {}) do
        if t.kind == "binary" and FLIP[t.op] then
          local cid, col, other, op = own(t.left), t.left, t.right, t.op
          if not cid then
            cid, col, other, op = own(t.right), t.right, t.left, FLIP[t.op]
          end
          quals[#quals + 1] = cid and qual(col, other, op, cid) or nil
        end
      end
      local none = {}
      subs[#subs + 1] = {
        store = sc.store,
        plan = {},
        get = function()
          local given = {}
          for _, q in ipairs(quals) do
            local v = q.x.f(none)
            if not T.is_datetime(v) then -- (texts beside one are read as its type)
              given[#given + 1] = { column = q.column, op = q.op, value = (apply(q.aff, v, v)) }
            end
          end
          return (med.scan(session, sc.schema, sc.def, given))
        end,
      }
    end
  end
end

-- What rowpattern.lua uses of the planner.
function M.match_planner()
  return {
    compile = compile,
    context = M.context,
    lookup_name = lookup_name,
    groupable = groupable,
    cmpfn = cmpfn,
    order_compare = order_compare,
    collecting = collecting,
    array_order = array_order,
    explicit_coll = explicit_coll,
    is_constant = is_constant,
    column_meta = column_meta,
  }
end

-- One SELECT (no compound): its plan. whole: it has the ORDER BY and LIMIT (else they
-- belong to the compound it is part of). oaggs: the aggregates of subqueries that are this
-- query's (outer_aggregate), { list = { node... } }; at.cx is set to its context.
-- t MATCH_RECOGNIZE (...), f of FROM: the plan of its query of t, then of the matches in it.
function M.match_plan(cx, f, outer)
  local session = cx.session
  local plan, inner = M.input_plan(cx, f.select, outer)
  if plan.cx.scopes[1].def.ptf then -- (SQL:2016 7.6)
    E.raise("ERROR", "MATCH_RECOGNIZE of %s(), a polymorphic function", f.select.from[1].name)
  end
  eqp.add(session, "MATCH_RECOGNIZE", f, "match")
  local rows = rows_of(cx, plan)
  return require("flatql.rowpattern").plan(cx, f.match, inner, rows, M.match_planner())
end

-- The plan of SELECT * FROM term, whose columns something else than a query names (a row
-- pattern's, a table argument's), and the term's scope with the plan's columns.
function M.input_plan(cx, sel, outer)
  local plan = M.select(cx.session, sel, cx.param, outer)
  if plan.correlated then
    cx.correlated = true
  end
  local input, inner = sel.from[1], plan.cx.scopes[1]
  if inner.base then -- (t AS a (columns))
    inner = { def = inner.def, base = inner.base, from = input }
  else
    inner = { def = inner.def, base = inner, from = { columns = {} } }
  end
  inner.def = subquery_def(plan, input.alias or input.name, 1)
  return plan, inner
end

-- A call of a polymorphic table function in FROM (ptf.lua): its def, and the origin of its columns.
-- materialized: plans a table argument under its line of EXPLAIN QUERY PLAN.
function M.ptf_def(cx, f, d, outer, materialized)
  local p = M.match_planner()
  p.rows_of, p.subquery_def, p.typed_def = rows_of, subquery_def, typed_def
  p.column_list, p.collation = column_list, collation
  function p.input(at, sel, around, name)
    return materialized(name, M.input_plan, at, sel, around)
  end
  return require("flatql.ptf").def(cx, f, d, outer, p)
end

---The rows of a table of FROM one at a time from its file, when it is streamed (storage/stream.lua)
---and this query can take them so: with the columns it uses, those colref noted in sc.columns. Nil
---for another table, and the second time in a statement (a correlated subquery, a routine called
---for each row): then its rows are asked for, which loads it.
---@param session table
---@param sc table a scope
---@return (fun(): table?)?
function M.scanned(session, sc)
  local stream = sc.columns and sc.store.stream
  if not stream then
    return nil
  end
  -- (in a routine's or a trigger's statement, whose run is a table, by the stream: its scopes
  -- are new ones each time)
  local run = session.runs
  local by = type(run) == "number" and sc or stream
  if by ~= sc then
    run = session.statement
  end
  if by.read_in == run then
    return nil
  end
  by.read_in = run
  return stream:rows(sc.columns)
end

local function select_once(session, s, param, outer, whole, oaggs, at)
  local rlm = session.realm
  local cx = M.context(session, nil, param)
  cx.outer = outer
  cx.check = outer and outer.check -- a CHECK's subquery: no current time either
  cx.session_coll = s.session_coll
  cx.outer_aggs = {} -- node -> its value here: a query that can have a subquery's aggregate
  at.cx = cx
  local scopes = cx.scopes
  local ncols = 0
  local subs = {}
  for k, f in ipairs(s.from or {}) do
    local schema, def, store
    local alias = f.alias
    local wrapped -- a table with AS alias (columns), read as (SELECT * FROM table)
    -- EXPLAIN QUERY PLAN: the query of a FROM term materialized (its rows made first).
    local mline -- its line (a lateral subquery's is CORRELATED)
    local function materialized(name, fn, ...)
      local line = session.eqp and eqp.add(session, "MATERIALIZE " .. name, f, "materialize")
      mline = line
      eqp.push(session, line)
      local ok, a, b = pcall(fn, ...)
      eqp.pop(session, line)
      if not ok then
        error(a, 0)
      end
      return a, b
    end
    local function subquery_term(sel)
      -- A subquery in FROM: its rows when the statement runs (it sees the queries outside
      -- this one, not this one's tables).
      local name = f.alias or ("(subquery-" .. k .. ")")
      local plan = materialized(name, M.select, session, sel, param, outer)
      if f.one_column and #plan.names ~= 1 then
        E.raise("ERROR", "subquery must return only one column")
      end
      local names = column_list(f.columns, #plan.names, f.alias)
      def = subquery_def(plan, f.alias, k, names, sel.quals)
      store = { idx = {}, rows = {} }
      subs[#subs + 1] = { store = store, get = rows_of(cx, plan), plan = plan }
      if plan.correlated then
        cx.correlated = true
      end
    end
    -- LATERAL (subquery): planned with this query as the one outside it, so that it reads
    -- the FROM terms before it (they are the scopes so far); one that reads some is made
    -- for each of their rows (sc.lateral, as a table-valued function reading them).
    local lateral
    local function lateral_term(sel)
      local name = f.alias or ("(subquery-" .. k .. ")")
      local saved = cx.used
      cx.used = {}
      local ok, plan = pcall(materialized, name, M.select, session, sel, param, cx)
      local used = cx.used
      cx.used = saved
      if not ok then
        if type(plan) == "table" and plan.outer_agg and plan.level == cx then
          -- An aggregate of this query's columns: this query is not yet planned past FROM
          -- (parse_agg.c check_agglevels_and_constraints, EXPR_KIND_FROM_SUBSELECT).
          E.raise(
            "ERROR",
            "aggregate functions are not allowed in FROM clause of their own query level"
          )
        end
        error(plan, 0)
      end
      if f.one_column and #plan.names ~= 1 then
        E.raise("ERROR", "subquery must return only one column")
      end
      local names = column_list(f.columns, #plan.names, f.alias)
      def = subquery_def(plan, f.alias, k, names, sel.quals)
      store = { idx = {}, rows = {} }
      local first = nil
      for m in pairs(used) do
        first = (not first or m < first) and m or first
      end
      if first and (f.join == "right" or f.join == "full") then
        -- The left side of a RIGHT or FULL JOIN is not this term's to read (parse_relation.c
        -- check_lateral_ref_ok: SQL:2008's rule).
        local o = scopes[first]
        E.raise(
          "ERROR",
          'invalid reference to FROM-clause entry for table "%s"',
          o.alias or o.def.name
        )
      elseif first then
        if mline and mline.detail:sub(1, 11) ~= "CORRELATED " then
          mline.detail = "CORRELATED " .. mline.detail
        end
        lateral = {
          deps = used,
          rows = for_row(cx, function()
            return plan.run()
          end),
        }
      else
        subs[#subs + 1] = { store = store, get = rows_of(cx, plan), plan = plan }
      end
      -- (A column of a query outside this one marked this one correlated on the way.)
    end
    local origin -- of the columns of MATCH_RECOGNIZE: the input's they are
    if f.match then
      local name = f.alias or ("(subquery-" .. k .. ")")
      local plan = materialized(name, M.match_plan, cx, f, outer)
      def = subquery_def(plan, f.alias, k, column_list(f.columns, #plan.names, f.alias))
      store, origin = { idx = {}, rows = {} }, plan.origin
      for i = 1, #(f.columns or {}) do
        origin[i] = nil
      end
      subs[#subs + 1] = { store = store, get = rows_of(cx, plan), plan = plan }
    elseif f.select and f.lateral then
      lateral_term(f.select)
    elseif f.select then
      subquery_term(f.select)
    elseif f.given then
      -- The target of an UPDATE ... FROM, or of an UPDATE / DELETE ... LIMIT (the
      -- executor's SELECT, update.c updateFromSelect): never a CTE.
      schema, def, store = f.given.schema, f.given.def, f.given.store
      if f.columns then
        def = renamed(def, f.columns, f.alias) -- (a data change delta table's: delta.lua)
      end
    elseif f.delta then
      M.refuse_delta(f)
    elseif f.json_table then
      def, store = typed_def(f, f.json_table.columns, cx), { idx = {}, rows = {} }
      if f.columns then
        def = renamed(def, f.columns, f.alias)
      end
    elseif f.args or table_function(session, f) then
      local made = f.args and require("flatql.sqlptf").of(session, f)
      def, store = unnest_def(f, cx), { idx = {}, rows = {} }
      if made then
        def, origin = M.ptf_def(cx, f, made, outer, materialized)
        alias = nil
      elseif not def then
        def = routine_def(f, cx)
      end
      if not def then
        local d = table_function(session, f)
        if d and d.polymorphic then
          def, origin = M.ptf_def(cx, f, d, outer, materialized)
          alias = nil -- (its own columns': ptf.lua)
        else
          M.no_tables(f)
          def = tvf_def(d, f)
          M.positional(f)
        end
      end
      if f.columns and not def.ptf then
        def = renamed(def, f.columns, f.alias)
      end
    else
      local cte = not f.schema and session.ctes and find_cte(session, f.name)
      if cte and cte.rec_term == s then
        -- The recursive table of a recursive SELECT: the row it runs for.
        local rd = cte.rec_def
        def = { name = f.alias or rd.name, columns = rd.columns, by_name = rd.by_name }
        if f.columns then
          def = renamed(def, f.columns, f.alias)
        end
        store = cte.rec_store
      elseif cte and cte.transition then
        -- A trigger's transition table (trigger.lua): rows of the trigger's table. ALTER's
        -- renaming hooks know its columns by the table's own definition.
        def = cte.transition
        if session.renaming then
          alias = f.alias or cte.name
        else
          def = { name = cte.name, columns = def.columns, by_name = def.by_name }
          def = f.columns and renamed(def, f.columns, f.alias) or def
        end
        store = { idx = {}, rows = cte.rows }
      elseif cte and f.tablesample then
        E.raise("ERROR", "TABLESAMPLE clause can only be applied to tables and materialized views")
      elseif cte and f.system_time then
        E.raise("ERROR", "FOR SYSTEM_TIME takes a system-versioned table: %s is a query", f.name)
      elseif cte then
        local plan = cte.plan and cte_plan(session, cte, param)
          or materialized(cte.name, cte_plan, session, cte, param)
        local names = over(column_list(f.columns, #plan.names, f.alias), cte.ast.columns)
        def = subquery_def(plan, f.alias or cte.name, k, names)
        store = { idx = {}, rows = {} }
        cte.get = cte.get or rows_of(cx, plan)
        cte.uses = (cte.uses or 0) + 1
        subs[#subs + 1] = { store = store, get = cte.get, plan = plan, cte = cte }
        if plan.correlated then
          cx.correlated = true
        end
      else
        schema, def, store = session.dbs:find(f.schema, f.name)
        if session.renaming then
          session.renaming.table(f, schema, def)
        end
        local mv = def.matview
        if mv and not mv.populated and not (session.renaming or session.eqp or session.no_scan) then
          -- execUtils.c:784 (ExecCheckRelationsScannable): it has rows once REFRESH gives
          -- them; a query only planned (EXPLAIN, a text checked by ALTER) is not refused.
          E.raise("ERROR", 'materialized view "%s" has not been populated', def.name)
        end
        if def.foreign and not f.columns then
          -- A foreign table: its rows scanned when the query runs (foreign_scans), into a
          -- store of this scope's own (a statement writing it has the table's).
          store = { idx = {}, rows = {} }
        end
        local own = f.one_table or f.columns or f.tablesample or session.renaming
        if def.of_type and not def.view and not own then
          -- With the rows of its subtables; made again when the query runs, if one was written.
          local family = require("flatql.subtable").family(session, schema, def, store)
          if family then
            def, store = family.def, family.store
            subs.families = subs.families or {}
            table.insert(subs.families, family)
          end
        end
        if f.system_time and not (def.sysperiod and def.sysperiod.mark) then
          E.raise(
            "ERROR",
            "FOR SYSTEM_TIME takes a system-versioned table: %s is not one",
            def.name
          )
        elseif f.system_time and session.renaming and session.renaming.period then
          session.renaming.period(nil, { from = f, def = def }, def.sysperiod)
        end
        if def.view and f.tablesample then
          E.raise(
            "ERROR",
            "TABLESAMPLE clause can only be applied to tables and materialized views"
          )
        elseif def.view then
          -- Its query, as a subquery (it sees no query around it).
          local plan, names =
            materialized(def.name, view_plan, session, schema, def, param, f.one_table)
          names = over(column_list(f.columns, #plan.names, f.alias), names)
          def = subquery_def(plan, f.alias or def.name, k, names)
          store = { idx = {}, rows = {} }
          subs[#subs + 1] = { store = store, get = rows_of(cx, plan), plan = plan }
        elseif f.columns or f.tablesample then
          -- A table with AS alias (columns): (SELECT * FROM table) AS alias (columns), its
          -- INDEXED BY inside; with TABLESAMPLE, its rows those the sample takes.
          wrapped = { def = def, schema = schema, alias = f.alias, index = k, from = f }
          schema = nil
          subquery_term({
            kind = "select",
            distinct = false,
            where = f.tablesample and sample_where(f.tablesample, def),
            columns = { { star = true } },
            from = {
              {
                schema = f.schema,
                name = f.name,
                one_table = f.one_table,
                ntok = f.ntok,
                stok = f.stok,
                indexed_by = f.indexed_by,
                not_indexed = f.not_indexed,
                system_time = f.system_time,
              },
            },
          })
          def.periods = periods_shown(wrapped.def)
        elseif f.system_time then
          -- Its rows and old versions of the time asked: no index has those.
          local get = require("flatql.sysversion").query(
            session,
            f.system_time,
            def,
            store,
            function(e)
              -- 7.6 SR 1 c: no column, a trigger's row's neither, no parameter of a routine.
              local pcx, trigger = M.context(session, nil, param), session.trigger
              pcx.point, session.trigger = true, nil
              local ok, x = pcall(compile, e, pcx)
              session.trigger = trigger
              return ok and x or error(x, 0)
            end
          )
          store = { idx = {}, rows = {} }
          subs[#subs + 1] = { store = store, get = get, plan = {} }
        end
      end
    end
    scopes[k] = {
      def = def,
      schema = schema,
      alias = alias,
      store = store,
      realm = rlm,
      index = k,
      offset = ncols,
      left = f.join == "left" or f.join == "full",
      right = f.join == "right" or f.join == "full",
      natural = f.natural,
      target = f.given ~= nil and not f.given.joined, -- a MERGE's are both read by ON
      using = f.using,
      on = f.on,
      indexed_by = not wrapped and f.indexed_by and M.indexed_by(store, f.indexed_by) or nil,
      not_indexed = not wrapped and f.not_indexed or nil,
      base = wrapped, -- a table with AS alias (columns): its own scope, for RENAME
      from = f,
      lateral = lateral,
      origin = origin,
    }
    if store and store.stream and not (f.given or s.cursor or session.renaming) then
      scopes[k].columns = {} -- the columns used, by number (M.scanned)
    end
    ncols = ncols + #def.columns
  end
  local scope = scopes[1]
  -- EXPLAIN QUERY PLAN: the tables' lines go here, before the subqueries' of WHERE and
  -- the result (where.c notes the loops first), once the access paths are known.
  local eqp_at = eqp.position(session)
  local joins = #scopes > 1 and require("flatql.join")
  local using = joins and joins.prepare(scopes, session.renaming and session.renaming.using)
  if joins then
    joins.partitions(cx)
  end
  local swhere = s.where
  for _, sc in ipairs(scopes) do
    if sc.def.tvf then
      swhere = table_functions(cx, subs, s.where)
      break
    end
  end
  foreign_scans(session, cx, subs, s.where)

  -- Result columns, * expanded (select.c selectExpander).
  local cols = {}
  for _, c in ipairs(spread(s.columns, cx)) do
    c = subscripted(c, cx)
    if c.star then
      local first = #cols
      if not scope then
        E.raise("ERROR", "no tables specified")
      end
      local seen = false
      for k, sc in ipairs(scopes) do
        local only -- t.* of a table in parentheses: its columns of them
        if
          c.table
          and sc.def.nested
          and not (sc.alias and scope_matches(sc, c.schema, c.table))
        then
          for cid, col in ipairs(sc.def.columns) do
            if qual_matches(col, c.schema, c.table) then
              only = only or {}
              only[cid] = true
            end
          end
        end
        if only or not c.table or not sc.def.ptf and scope_matches(sc, c.schema, c.table) then
          seen = true
          if session.renaming and not c.quiet then -- (MATCH_RECOGNIZE's names what it reads)
            -- t.* (RENAME TO), and * (ALTER COLUMN ... TYPE)
            local from = sc.def.ptf and only and M.origin_of(sc, (next(only)))
            session.renaming.star(c, from and from[1] or sc)
          end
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
            local qual = col.qual -- of joins in parentheses in parentheses
            if not qual and s.nested then
              qual = { schema = sc.schema, table = sc.alias or sc.def.name }
            end
            if (only and not only[cid]) or col.hidden then
              ast = nil
            elseif not joins then
              ast = { kind = "colref", cid = cid }
            elseif not c.table and k > 1 and sc.using_set and sc.using_set[lname] then
              ast = nil -- the right table's USING column: once, from the left
            elseif not c.table and right_after and later_using[lname] then
              ast = { kind = "column", name = col.name }
            elseif sc.def.nested then
              ast = { kind = "colref", src = k, cid = cid } -- its names may repeat
            else
              local visible = sc.alias or sc.def.name
              ast = { kind = "column", schema = sc.schema, table = visible, name = col.name }
            end
            if ast then
              cols[#cols + 1] = { ast = ast, name = col.name, qual = qual }
            end
          end
        end
      end
      if not seen then
        E.raise("ERROR", "no such table: %s", c.table)
      end
      if c.names then
        sqlrow().check_names(c.names, #cols - first)
        for i, name in ipairs(c.names) do
          cols[first + i].name, cols[first + i].alias = nil, name
        end
      end
    else
      cols[#cols + 1] = { ast = c.expr, alias = c.alias, text = c.text }
    end
  end
  if s.nested then
    -- Joins in parentheses: their columns' tables (subquery_def).
    s.quals = {}
    for i, c in ipairs(cols) do
      s.quals[i] = c.qual or false
    end
  end
  local aliases = {}
  for i, c in ipairs(cols) do
    if c.alias and not aliases[lower(c.alias)] then
      aliases[lower(c.alias)] = { ast = c.ast, index = i }
    end
  end
  cx.aliases = aliases

  -- WINDOW name AS (window), ...: the first of a name counts (window.c windowFind); a
  -- window may be based on one before it.
  local W = { fns = {}, defs = {}, compiled = {} }
  for _, wd in ipairs(s.windows or {}) do
    local key = lower(wd.name)
    if not W.defs[key] then
      W.defs[key] = chain_window(wd.spec, W.defs)
    end
  end
  cx.win = W

  local is_agg = s.group_by ~= nil or oaggs ~= nil
  local windowed = false
  for _, c in ipairs(cols) do
    is_agg = is_agg or has_agg(c.ast, rlm, cx) ~= nil
    windowed = windowed or has_window(c.ast)
  end
  -- An aggregate query by its GROUP BY or result columns: an aggregate in its WHERE is
  -- then caught later, with the other message (resolve.c:2009, expr.c:5454).
  cx.agg_select = is_agg
  if s.having and not is_agg then
    E.raise("ERROR", "HAVING clause on a non-aggregate query") -- resolve.c:2030
  end
  for _, o in ipairs(s.order_by or {}) do
    windowed = windowed or has_window(o.expr)
  end
  for _, o in ipairs(s.order_by or {}) do
    local agg = has_agg(o.expr, rlm, cx)
    if agg and windowed and not is_agg then
      -- window.c disallowAggregatesInOrderByCb
      E.raise("ERROR", "misuse of aggregate: %s()", agg.name)
    end
    is_agg = is_agg or agg ~= nil
  end

  -- GROUP BY's terms, for grouping() and, with grouping sets, the terms' values
  -- (grouping_ref); filled below.
  cx.gsets = s.group_by and { active = s.grouping_sets ~= nil, asts = {}, xs = {}, col_term = {} }
    or nil
  cx.clause = "where"
  local where, joined, describe_join
  if joins then
    joined, describe_join = joins.plan(cx, swhere, using --[[@as table[][] ]])
    if session.flagging then
      require("flatql.typeflag").condition(swhere, cx, "WHERE")
    end
  else
    cx.semis = swhere and not s.grouping_sets and not s.cursor and M.semi_terms(swhere) or nil
    where = swhere and compile(swhere, cx)
    distinct.condition(swhere, cx, "WHERE")
  end
  if is_agg then
    cx.agg = { slots = {}, base = ncols }
  end
  if oaggs then
    -- The subqueries' aggregates that are this query's: its first slots.
    cx.clause = "result"
    for _, node in ipairs(oaggs.list) do
      cx.outer_aggs[node] = compile(node, cx)
    end
  end

  -- GROUP BY: expressions, result column numbers, aliases.
  local groups
  if s.group_by then
    cx.clause = "group"
    groups = {}
    for i, g in ipairs(s.group_by) do
      local ast, col = g, nil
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
        col = g.value
      elseif
        g.kind == "column"
        and not g.table
        and aliases[lower(g.name)]
        and not lookup_name(g, cx)
      then
        -- A result column's alias: its expression.
        ast, col = aliases[lower(g.name)].ast, aliases[lower(g.name)].index
      end
      groups[i] = compile(ast, cx)
      groupable(ast, groups[i], cx, "GROUP BY")
      local gs = cx.gsets
      gs.asts[i], gs.xs[i] = ast, groups[i]
      if col and not gs.col_term[col] then
        -- The result column it names is that term's value, even where another term has
        -- the same expression (PostgreSQL's sortgroupref).
        gs.col_term[col] = i
      end
    end
  end

  -- The result, HAVING and ORDER BY see a grouping set's values (grouping_ref); compiled
  -- now, unlike a join's ON or WHERE (join.lua plans them when the query runs).
  local gsets = cx.gsets
  if gsets then
    gsets.on = true
  end
  cx.clause = "result"
  local names = {}
  for i, c in ipairs(cols) do
    local gs = cx.gsets
    if gs and gs.active and gs.col_term[i] then
      c.x = grouping_ref(gs, gs.col_term[i])
    else
      c.x = compile(c.ast, cx)
    end
    local named = c.ast.kind == "column" or c.ast.accessor or c.ast.kind == "field"
    names[i] = c.alias or c.name or (named and c.x.name) or c.text
    if s.distinct then
      groupable(c.ast, c.x, cx, "DISTINCT")
    end
  end
  cx.clause = "having"
  local having = s.having and compile(s.having, cx)
  distinct.condition(s.having, cx, "HAVING")

  -- ORDER BY: result column numbers, aliases (first), expressions.
  local terms, order_by = {}, {}
  cx.clause = "order"
  for i, o in ipairs(whole and s.order_by or {}) do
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
    local by -- what an index giving this order must have
    if t.col then
      local x = cols[t.col].x
      local coll = x.coll
      if e.kind == "collate" then
        coll = collations.resolve(session, e.collation, e.home)
      end
      t.cmp = cmpfn(coll)
      by = { x = x, ast = cols[t.col].ast, coll = coll }
    else
      local x = compile(e, cx)
      t.cmp, t.x = cmpfn(x.coll), x
      by = { x = x, ast = e, coll = x.coll }
    end
    array_order(cx, by.x)
    groupable(by.ast, by.x, cx, "ORDER BY")
    by.desc, by.nulls = t.desc, o.nulls
    terms[i] = t
    order_by[i] = by
  end

  if gsets then
    gsets.on = false
  end
  local limits = limits_of(s, M.context(session, nil, param), whole)
  local ties = whole and s.with_ties or false
  local lookup, by_index, minmax, access
  local function access_of(opts)
    local st = scope.store
    if scope.columns and st.stream then
      -- A streamed table: loaded when an index would answer, so that the next queries find it.
      local shape = { def = st.def, idx = st.stream.shape, rows = {} }
      if not M.access_plan(swhere, cx, shape, opts) then
        return nil
      end
    end
    return M.access_plan(swhere, cx, st, opts)
  end
  if scope and not joined and #subs == 0 then
    -- WITH TIES compares the rows after the last with it: it keeps its sort keys.
    local sortable = not is_agg and #W.fns == 0 and not s.distinct and not ties
    lookup, by_index, access = access_of({
      order = sortable and order_by or nil,
      indexed_by = scope.indexed_by,
      not_indexed = scope.not_indexed,
    })
    if by_index then
      terms = {} -- the rows come in the order asked
    end
    -- min(x) or max(x) the only aggregate, without GROUP BY: the first row WHERE keeps in
    -- an index's order of x (NULLs skipped) is the row it chooses, as a scan's (rows of
    -- one key in the table's order) (select.c minMaxQuery).
    local slot = cx.agg and #cx.agg.slots == 1 and cx.agg.slots[1]
    if
      is_agg
      and not s.group_by
      and slot
      and slot.d.trusted
      and (slot.d.name == "min" or slot.d.name == "max")
      and slot.n == 1
      and not slot.filter
      and not slot.order
    then
      local arg = slot.args[1]
      local first, _, first_access = access_of({
        order = { { x = arg, ast = slot.ast, coll = arg.coll, desc = slot.d.name == "max" } },
        indexed_by = scope.indexed_by,
        not_indexed = scope.not_indexed,
        only_order = true,
      })
      if first then
        access = first_access
        local af = arg.f
        minmax = function()
          for row in first() do
            if (not where or truth(where.f(row))) and af(row) ~= NULL then
              return { row }
            end
          end
          return nil
        end
      end
    end
  end

  if session.eqp then
    -- EXPLAIN QUERY PLAN: each table read, in the order it is joined, then what is sorted.
    local place = eqp_at + 1
    local function put(detail, node)
      eqp.add(session, detail, node, "scan", place)
      place = place + 1
    end
    local function name_of(sc)
      return sc.alias or sc.def.name or ("(subquery-" .. sc.index .. ")")
    end
    if not scope then
      put("SCAN CONSTANT ROW", s)
    elseif joined and describe_join then
      for _, step in ipairs(describe_join()) do
        local sc = scopes[step.j]
        local name, detail = name_of(sc), "SCAN " .. name_of(sc)
        if sc.def.tvf then
          detail = "SCAN " .. name .. " VIRTUAL TABLE"
        elseif sc.from.system_time and not sc.base then
          detail = "SCAN " .. name .. " FOR SYSTEM_TIME"
        elseif sc.def.foreign and sc.schema then
          detail = require("flatql.med").explain(session, sc.schema, sc.def, name)
        elseif step.ix then
          detail = M.access_detail(name, sc.def, { fits = { { ix = step.ix, eqs = { true } } } })
        elseif step.auto then
          detail = "SEARCH " .. name .. " USING AUTOMATIC INDEX (" .. step.auto .. ")"
        end
        if sc.partition then
          local by = {}
          for i, cid in ipairs(sc.partition) do
            by[i] = sc.def.columns[cid].name
          end
          detail = detail .. " PARTITION BY (" .. table.concat(by, ", ") .. ")"
        end
        put(detail .. (sc.left and " LEFT-JOIN" or ""), sc.from)
      end
    elseif scope.def.tvf then
      put("SCAN " .. name_of(scope) .. " VIRTUAL TABLE", scope.from)
    elseif scope.from.system_time and not scope.base then
      put("SCAN " .. name_of(scope) .. " FOR SYSTEM_TIME", scope.from)
    elseif scope.def.foreign and scope.schema then
      put(
        require("flatql.med").explain(session, scope.schema, scope.def, name_of(scope)),
        scope.from
      )
    else
      put(
        M.access_detail(name_of(scope), scope.def, (lookup or minmax) and access or nil),
        scope.from
      )
    end
    if s.group_by then
      eqp.add(session, "USE TEMP B-TREE FOR GROUP BY", s, "group")
    end
    if s.distinct then
      eqp.add(session, "USE TEMP B-TREE FOR DISTINCT", s, "distinct")
    end
    if #terms > 0 then
      eqp.add(session, "USE TEMP B-TREE FOR ORDER BY", s, "order")
    end
  end

  local ncol = #cols
  local fs = {}
  for i, c in ipairs(cols) do
    fs[i] = c.x.f
  end
  fs[1] = first_of_row(fs[1], cx)
  local distinct_keyfns, distinct_terms = {}, {}
  for i, c in ipairs(cols) do
    distinct_keyfns[i] = c.x.coll and c.x.coll.key or false
    distinct_terms[i] = { cmp = cmpfn(c.x.coll), nulls_first = true, keys = true }
  end

  -- What the result rows go through (M.chain). A term that is no result column has its value after
  -- them in the row.
  local output = {
    limits = limits,
    terms = terms,
    n = ncol,
    at = {},
    ties = ties,
    distinct = s.distinct and { keys = distinct_keyfns, terms = distinct_terms } or nil,
    whole = s.cursor, -- (its rows are noted by their tables: bases)
  }
  output.width = ncol
  for i, t in ipairs(terms) do
    if not t.col then
      output.width = output.width + 1
    end
    output.at[i] = t.col or output.width
  end

  local function emit_row(row)
    local vals = {}
    for i = 1, ncol do
      vals[i] = fs[i](row)
    end
    for i = 1, #terms do
      local t = terms[i]
      if not t.col then
        vals[output.at[i]] = t.x.f(row)
      end
    end
    return vals
  end
  local emit = emit_row
  -- A cursor's query reading one table (cursor.lua): each result row's table row, for
  -- WHERE CURRENT OF.
  local cursor
  if
    s.cursor
    and not is_agg
    and #W.fns == 0
    and not s.distinct
    and #scopes == 1
    and #subs == 0
    and scope.schema ~= nil
    and not (scope.from and scope.from.given)
    and not (scope.def.view or scope.def.tvf or scope.def.foreign or scope.def.matview)
  then
    local bases = setmetatable({}, { __mode = "k" })
    cursor = {
      schema = scope.schema,
      def = scope.def,
      store = scope.store,
      bases = bases,
      family = scope.def.family, -- (subtable.lua)
    }
    cursor.alias = scope.alias and scope.alias:lower()
    cursor.values = function(row) -- a table row's result row
      local vals = emit_row(row)
      for i = ncol + 1, output.width do
        vals[i] = nil
      end
      bases[vals] = row
      return vals
    end
    emit = function(row)
      local vals = emit_row(row)
      bases[vals] = row
      return vals
    end
  end

  -- A query reading only a subquery takes its rows one at a time (feed), as SQLite's co-routines:
  -- they are not kept. Not when they are wanted again (rows_of keeps them): by another reference to
  -- a CTE, or by this query's next run, for another row of the query it depends on. A lazy one (a
  -- recursive CTE, which may never end, a table function) gives them so each time to a query that
  -- keeps their order, whose LIMIT stops it.
  local nwin = #W.fns
  local only = #subs == 1 and not joined and scope and subs[1].store == scope.store and subs[1]
    or nil
  local lazy = only
    and only.plan.lazy
    and not is_agg
    and nwin == 0
    and #terms == 0
    and not s.distinct
  if only and not only.plan.feed then
    only = nil
  end

  local run_rows = {
    release = function()
      for _, sb in ipairs(subs) do
        sb.store.rows = {}
      end
      W.vals = nil
    end,
  }
  -- The rows of FROM: a list, an iterator, or nil and what gives them one at a time.
  local function source()
    if only and (lazy or not cx.correlated and not (only.cte and only.cte.uses > 1)) then
      return nil, only.plan.feed
    end
    for _, sb in ipairs(subs) do
      sb.store.rows = sb.get()
    end
    if #subs > 0 then
      M.until_end(session, run_rows)
    end
    for _, family in ipairs(subs.families or {}) do
      family.rows() -- (into its store: subtable.lua)
    end
    if not scope then
      return { {} }
    elseif joined then
      return nil, joined
    end
    return minmax and minmax()
      or lookup and lookup()
      or M.scanned(session, scope)
      or scope.store.rows
  end

  -- take(row) for each row of FROM: a list's, an iterator's (an index's order, a streamed
  -- file's) or, rows nil, what feed gives (a join's, a subquery's, which are not kept); until
  -- take says that it has enough.
  local function each_row(rows, feed, take)
    if rows == nil then
      feed(take)
    elseif type(rows) == "function" then
      for row in rows do
        if take(row) then
          return
        end
      end
    else
      for _, row in ipairs(rows) do
        if take(row) then
          return
        end
      end
    end
  end

  -- The result rows, given to take one at a time until it says that it has enough. max: the rows
  -- the caller needs at most (EXISTS and a scalar subquery need one).
  local function feed(take, max)
    local give, finish = M.chain(session, output, take, max)
    local rows, from = source()
    local holds = where
    local semis = cx.semis --[[@as table?]]
    if where and semis and semis.list[1] then
      local r, f = rows, from
      rows, from =
        nil, M.semi_rows(cx, where.f, ncols, function(some)
          each_row(r, f, some)
        end)
      holds = nil
    end
    -- With window functions, the rows are kept (each a copy: its own window values) and
    -- given their result columns once window.compute has the values.
    -- (windowparts.lua has those that work_mem has no room for: late.)
    local held = nwin > 0 and {} or nil
    local wmem = held and not s.grouping_sets and spill.account(session) or nil
    local wide, wkept, late = ncols + (is_agg and #cx.agg.slots or 0), 0, nil
    local function put(row)
      if held then
        local c = {}
        for i, v in pairs(row) do
          c[i] = v
        end
        if late then
          return late.add(c)
        end
        held[#held + 1] = c
        if wmem then
          local size = spill.size(c, wide) + 200 + 40 * nwin
          wkept, wmem.used = wkept + size, wmem.used + size
          if wmem.used > wmem.limit and wkept * 8 >= wmem.limit then
            late = M.window_parts(wmem, W, wide, c, function(r)
              return give(emit_row(r))
            end)
            if late then
              wmem.used = wmem.used - wkept
              for i = 1, #held do
                late.add(held[i])
              end
              held = {}
            end
            wmem = nil
          end
        end
        return
      end
      return give(emit(row))
    end
    if not is_agg then
      each_row(rows, from, function(row)
        if not holds or truth(holds.f(row)) then
          return put(row)
        end
      end)
    else
      local slots = cx.agg.slots
      -- Bare columns (select.c updateAccumulator): the row is copied when its "hit" is 0.
      -- min() and max() set it (0 for the row they choose, else 1); one with a FILTER sets
      -- it first to whether the row is the group's first, as does every row when there is
      -- no min() or max(): the "accumulator flag", which a query without GROUP BY has only
      -- when it has no min() or max() without FILTER.
      local any_minmax, plain_minmax = false, false
      for _, slot in ipairs(slots) do
        slot.minmax = (slot.d.name == "min" or slot.d.name == "max")
          and slot.d.trusted
          and slot.n == 1
          and not slot.order
        any_minmax = any_minmax or slot.minmax
        plain_minmax = plain_minmax or slot.minmax and not slot.filter
      end
      local has_acc = groups ~= nil or not plain_minmax
      local acc_hit = has_acc and not any_minmax
      local gkeyfns = {}
      for i, g in ipairs(groups or {}) do
        gkeyfns[i] = g.coll and g.coll.key or false
      end
      local gterms = {}
      for i, g in ipairs(groups or {}) do
        gterms[i] = { cmp = cmpfn(g.coll), nulls_first = true, keys = true }
      end
      local gcmp = order_compare(gterms)
      if type(rows) ~= "table" and s.grouping_sets and #s.grouping_sets > 1 then
        local list = {} -- (joined or read from the file once, read here for each set)
        each_row(rows, from, function(row)
          list[#list + 1] = row
        end)
        rows = list
      end
      local ngroups = groups and #groups or 0
      local function new_group(gvals, row)
        local g = { vals = gvals, states = {}, seen = {}, pending = {}, rep = row }
        for k, slot in ipairs(slots) do
          g.states[k] = realm.init(slot.d, slot.ctx)
        end
        return g
      end
      local values
      for _, slot in ipairs(slots) do
        values = values
          or slot.distinct
            and M.distinct_values(session, slots, function(g, k, args, keys)
              local to = slots[k]
              if to.order then
                g.pending[k] = g.pending[k] or {}
                g.pending[k][#g.pending[k] + 1] = { args = args, keys = keys }
              else
                g.states[k] = realm.step(to.d, to.ctx, g.states[k], args, to.n)
              end
            end)
      end
      -- A row into its group; first: the group's first.
      local function step(g, row, first)
        local acc = first and 0 or 1
        local hit = acc_hit and acc or nil
        for k, slot in ipairs(slots) do
          local buf = slot.buf
          for i = 1, slot.n do
            buf[i] = slot.args[i].f(row)
          end
          local skip, filter = false, slot.filter
          if filter then
            if has_acc and slot.minmax then
              hit = acc
            end
            skip = not truth(filter.f(row))
          end
          if not skip and slot.distinct then
            skip = not values.fresh(g, k, row)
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
            if any_minmax and slot.minmax then
              hit = chosen and 0 or 1
            end
          end
        end
        if hit == nil or hit == 0 then
          g.rep = row
        end
      end
      -- A group's row, when all of its rows are in it; true when there are enough.
      local function out(g, member)
        local env = { gs = member and g.vals, gin = member }
        for i = 1, ncols do
          env[i] = g.rep[i]
        end
        for k, slot in ipairs(slots) do
          local pending = g.pending[k]
          if pending then
            local cmp = order_compare(slot.order)
            spill.sort(pending, function(a, b)
              return cmp(a.keys, b.keys)
            end)
            for _, p in ipairs(pending) do
              g.states[k] = realm.step(slot.d, slot.ctx, g.states[k], p.args, slot.n)
            end
          end
          env[ncols + k] = realm.final(slot.d, slot.ctx, g.states[k])
        end
        return (not having or truth(having.f(env))) and put(env)
      end
      local mem = groups and spill.account(session)
      -- With grouping sets (PostgreSQL nodeAgg.c), the rows are grouped once for each set,
      -- the groups of a set after those of the set before; each group knows its set's terms
      -- (member), for the GROUP BY terms' values and grouping().
      for _, set in ipairs(s.grouping_sets or { false }) do
        local by, list = {}, {}
        local later -- the rows of groups that work_mem has no room for, behind their values
        local kept, room = 0, true
        each_row(rows, from, function(row)
          if not holds or truth(holds.f(row)) then
            local gkey, gvals = "", nil ---@type string, any
            if set then
              -- A grouping set: its terms' values, NULL for the others.
              gvals = {}
              for i = 1, ngroups do
                gvals[i] = NULL
              end
              for _, gi in ipairs(set) do
                gvals[gi] = groups[gi].f(row)
              end
              gkey = T.tuple_key(gvals, ngroups, gkeyfns)
            elseif groups then
              gvals = {}
              for i, g in ipairs(groups) do
                gvals[i] = g.f(row)
              end
              gkey = T.tuple_key(gvals, ngroups, gkeyfns)
            end
            local g = by[gkey]
            if g then
              return step(g, row)
            elseif later then
              for i = 1, ncols do
                gvals[ngroups + i] = row[i]
              end
              return later.add(gvals)
            end
            g = new_group(gvals, row)
            by[gkey] = g
            list[#list + 1] = g
            if mem and room then
              local size = 300 + 100 * #slots + spill.size(gvals, ngroups) + spill.size(row, ncols)
              kept, mem.used = kept + size, mem.used + size
              if mem.used > mem.limit and kept * 8 >= mem.limit then
                later = spill.sorter(mem, ngroups + ncols, gcmp)
                if not later.ready(row, ncols) then
                  later, room = nil, false
                end
              end
            end
            return step(g, row, true)
          end
        end)
        by = nil
        if values then
          values.settle()
          for _, g in ipairs(list) do
            g.seen = nil
          end
        end
        if (not groups or set and #set == 0) and #list == 0 then
          local nulls = {}
          for i = 1, ncols do
            nulls[i] = NULL
          end
          local gvals
          if set then
            gvals = {}
            for i = 1, ngroups do
              gvals[i] = NULL
            end
          end
          list[1] = new_group(gvals, nulls)
        end
        if groups then
          spill.sort(list, function(a, b)
            return gcmp(a.vals, b.vals)
          end)
        end
        local member
        if set then
          member = {}
          for _, gi in ipairs(set) do
            member[gi] = true
          end
        end
        local enough
        local function each(g)
          enough = out(g, member)
          return enough
        end
        local n = 0
        -- (the groups in memory before these, of equal ones: they were first)
        local function before(vals)
          while n < #list and (not vals or gcmp(list[n + 1].vals, vals) <= 0) do
            n = n + 1
            if each(list[n]) then
              return true
            end
          end
        end
        if later then
          M.peers(later.rows(), ngroups, gcmp, gkeyfns, function(p, vals)
            local row, first = {}, not p.g
            for i = 1, ncols do
              row[i] = vals[ngroups + i]
              vals[ngroups + i] = nil
            end
            p.g = p.g or new_group(vals, row)
            step(p.g, row, first)
          end, function(p)
            if values then
              values.settle()
            end
            return before(p.g.vals) or each(p.g)
          end)
        end
        if enough or before() then
          break
        end
        if mem then
          mem.used = mem.used - kept
        end
      end
    end
    if late then
      M.until_end(session, run_rows)
      late.finish()
    elseif held then
      local ordered
      W.vals, ordered = window.compute(held, W.fns, order_compare)
      M.until_end(session, run_rows)
      for _, row in ipairs(ordered) do
        if give(emit_row(row)) then
          break
        end
      end
    end
    finish()
  end

  local function run(max)
    local result, n = {}, 0
    feed(function(vals)
      n = n + 1
      result[n] = vals
    end, max)
    return result
  end

  local meta, alias_index = {}, {}
  for i, c in ipairs(cols) do
    meta[i] = column_meta(c.x)
    meta[i].ast, meta[i].cx, meta[i].of = c.ast, cx, c.x.meta
    meta[i].unnamed = not c.alias and c.ast.kind ~= "column" or nil
  end
  for name, a in pairs(aliases) do
    alias_index[name] = a.index
  end
  local exprs = {}
  for i, c in ipairs(cols) do
    exprs[i] = c.ast
  end
  return {
    names = names,
    run = run,
    feed = feed,
    lazy = lazy,
    cols = meta,
    last = meta,
    correlated = cx.correlated,
    cx = cx,
    exprs = exprs,
    aliases = alias_index,
    agg = is_agg,
    grouped = s.group_by and #s.group_by > 0 and not s.grouping_sets, -- (nullable.lua)
    win = nwin > 0,
    cursor = cursor,
    sel = s, -- (viewjoin.lua key)
  }
end

-- One SELECT, planned again for each aggregate of a subquery's that turns out to be its
-- own (outer_aggregate's signal names the query by its context).
local function select_core(session, s, param, outer, whole)
  local oaggs, at = nil, {}
  local mark = eqp.mark(session)
  while true do
    local ok, plan = pcall(select_once, session, s, param, outer, whole, oaggs, at)
    if ok then
      return plan
    end
    eqp.truncate(session, mark)
    local sig = plan
    if type(sig) ~= "table" or not sig.outer_agg or sig.level ~= at.cx then
      error(plan, 0)
    end
    oaggs = oaggs or { list = {} }
    for _, node in ipairs(oaggs.list) do
      if node == sig.outer_agg then
        error(plan, 0) -- planned again, still not found: never so
      end
    end
    oaggs.list[#oaggs.list + 1] = sig.outer_agg
  end
end

-- VALUES (...), (...): columns column1, column2, ... (as SQLite names them).
local function values_core(session, s, param, outer)
  local cx = M.context(session, nil, param)
  cx.session_coll = s.session_coll
  cx.outer = outer
  cx.check = outer and outer.check
  if session.eqp then
    local n = #s.values
    eqp.add(
      session,
      n == 1 and "SCAN CONSTANT ROW" or ("SCAN " .. n .. "-ROW VALUES CLAUSE"),
      s,
      "scan"
    )
  end
  local rows, selects = {}, {}
  for r, list in ipairs(s.values) do
    rows[r] = {}
    local special = false
    for _, e in ipairs(list) do
      special = special or has_window(e) or r == 1 and has_agg(e, session.realm) ~= nil
    end
    if special then
      -- A row with a window function (or the first with an aggregate) is a SELECT of
      -- its values (SQLite makes each row of VALUES a SELECT).
      local cols = {}
      for i, e in ipairs(list) do
        cols[i] = { expr = e }
      end
      local plan = select_core(session, { columns = cols }, param, outer, false)
      selects[r] = plan
      if plan.correlated then
        cx.correlated = true
      end
    else
      for i, e in ipairs(list) do
        rows[r][i] = compile(e, cx).f
      end
      if distinct.any(session) and r > 1 and not selects[1] then
        for i, e in ipairs(list) do
          distinct.matched("VALUES", {
            overload.type_of(s.values[1][i], cx) or overload.type_of(e, cx),
            overload.type_of(e, cx),
          }, 2)
        end
      end
      for i, e in ipairs(session.flagging and r > 1 and not selects[1] and list or {}) do
        local a, b = overload.type_of(s.values[1][i], cx), overload.type_of(e, cx)
        require("flatql.typeflag").matched(session, "VALUES", { a or b, b }, 2, e)
      end
      rows[r][1] = first_of_row(rows[r][1], cx)
    end
  end
  local names, meta, aliases = {}, {}, {}
  for i, e in ipairs(s.values[1]) do
    names[i] = "column" .. i
    aliases["column" .. i] = i
    meta[i] = selects[1] and selects[1].cols[i] or column_meta(compile(e, cx))
    if not selects[1] then
      meta[i].rows, meta[i].at, meta[i].cx = s.values, i, cx
    end
  end
  local n = #names
  local plan = {
    names = names,
    run = function(max)
      local out = {}
      for r, fs in ipairs(rows) do
        if max and r > max then
          break
        end
        local vals = {}
        if selects[r] then
          vals = selects[r].run()[1]
        else
          for i = 1, n do
            vals[i] = fs[i]({})
          end
        end
        out[r] = vals
      end
      return out
    end,
    cols = meta,
    last = meta,
    correlated = cx.correlated,
    cx = cx,
    exprs = s.values[1],
    rows = s.values,
    aliases = aliases,
  }
  if T.rows then
    plan.run = sqlrow().named_columns(plan.run, meta, cx.session)
  end
  return plan
end

-- Whether an ORDER BY term of a compound names result column j of a SELECT of it: the
-- same expression, or the same column (select.c resolveOrderByTermToExprList).
local function same_term(base, plan, j)
  local dump = require("flatql.parser").dump_expr
  local ok1, a = pcall(dump, base)
  local ok2, b = pcall(dump, plan.exprs[j])
  if ok1 and ok2 and a == b then
    return true
  end
  if base.kind == "column" then
    local ok, x = pcall(compile, base, plan.cx)
    local m = plan.cols[j]
    return ok and x.cid ~= nil and x.cid == m.cid and x.src == m.src
  end
  return false
end

-- A compound SELECT (select.c multiSelect), or VALUES: the SELECTs' rows combined left to
-- right. UNION, INTERSECT and EXCEPT compare rows by each column's collation (the first
-- SELECT's that has one, multiSelectCollSeq), keep one of equal rows as SQLite does (the
-- first of a side; UNION: the right side's over the left's) and give their rows sorted,
-- as SQLite's temporary index does; UNION ALL appends. ORDER BY names result
-- columns: by number, by an alias, or as a SELECT's column expression.
--
-- rec: the CTE it is the query of. When the last SELECTs, joined by the last operator
-- (UNION or UNION ALL), each name the CTE in their FROM, it is recursive (select.c
-- resolveFromTermToCte, generateWithRecursiveQuery): the SELECTs before them (the setup)
-- fill a queue; each row taken from it is a result row, and the recursive SELECTs run with
-- that row as the CTE's table, adding theirs to the queue. UNION adds no row twice; ORDER
-- BY makes the queue a priority queue (equal rows first in, first out); LIMIT and OFFSET
-- count the result rows, so a LIMIT ends a recursion that would not end.
local plan_select

-- A compound with CORRESPONDING [BY (columns)] (the standard's F301, 7.17): each such
-- operator's sides become SELECT of their common columns (the BY list, else the left's
-- that the right has, in the left's order) FROM them; the operators then nest from the
-- left, and the whole keeps ORDER BY and the limits.
local function corresponding(session, s, param, outer)
  local function alone(c)
    local x = {}
    for k, v in pairs(c) do
      x[k] = v
    end
    x.compound, x.order_by, x.limit, x.offset, x.with_ties, x.limit_percent, x.ctes =
      nil, nil, nil, nil, nil, nil, nil
    return x
  end
  local function names_of(q)
    local by, list = {}, M.select(session, q, param, outer).names
    for _, nm in ipairs(list) do
      local l = lower(nm)
      by[l] = (by[l] or 0) + 1
    end
    return list, by
  end
  local function from(q)
    return {
      kind = "select",
      distinct = false,
      columns = { { star = true } },
      from = { { select = q } },
    }
  end
  local left = alone(s)
  for _, c in ipairs(s.compound) do
    local right = c.select
    if c.corresponding then
      local lnames, lby = names_of(left)
      local _, rby = names_of(right)
      local common = {}
      for _, nm in ipairs(c.by or lnames) do
        local l = lower(nm)
        if c.by and not (lby[l] and rby[l]) then
          E.raise("ERROR", "column %s of CORRESPONDING BY is not in both queries", nm)
        elseif lby[l] and rby[l] then
          if lby[l] > 1 or rby[l] > 1 then
            E.raise("ERROR", "column name %s is not unique in a query of CORRESPONDING", nm)
          end
          common[#common + 1] = nm
        end
      end
      if #common == 0 then
        E.raise("ERROR", "the queries of CORRESPONDING have no column in common")
      end
      local function pick(q)
        local cols = {}
        for i, nm in ipairs(common) do
          cols[i] = { expr = { kind = "column", name = nm }, alias = nm, text = nm }
        end
        return { kind = "select", distinct = false, columns = cols, from = { { select = q } } }
      end
      left, right = pick(left), pick(right)
    end
    local x = from(left)
    x.compound = { { op = c.op, select = right } }
    left = from(x)
  end
  left.order_by, left.limit, left.offset = s.order_by, s.limit, s.offset
  left.with_ties, left.limit_percent = s.with_ties, s.limit_percent
  return left
end

local function compound(session, s, param, outer, rec)
  for _, c in ipairs(s.compound or {}) do
    if c.corresponding then
      if rec then
        E.raise("UNSUPPORTED", "CORRESPONDING in a recursive query is not supported")
      end
      return plan_select(session, corresponding(session, s, param, outer), param, outer)
    end
  end
  local cores, ops, selects = {}, {}, { s }
  for k, c in ipairs(s.compound or {}) do
    selects[k + 1] = c.select
    ops[k + 1] = c.op
  end
  local first_rec
  if rec then
    local last = ops[#selects]
    local k = #selects
    while k >= 2 and ops[k] == last and (last == "union" or last == "union all") do
      local refs = 0
      for _, f in ipairs(selects[k].from or {}) do
        if not f.select and not f.schema and lower(f.name) == lower(rec.name) then
          refs = refs + 1
        end
      end
      if refs == 0 then
        break
      end
      if refs > 1 then
        E.raise("ERROR", "multiple references to recursive table: %s", rec.name)
      end
      first_rec = k
      k = k - 1
    end
  end
  local function core(c)
    if c.values then
      return values_core(session, c, param, outer)
    end
    return select_core(session, c, param, outer, false)
  end
  -- EXPLAIN QUERY PLAN: a compound's parts under their operators (select.c
  -- multiSelect's ExplainQueryPlan), a recursive one's under SETUP and RECURSIVE STEP.
  local multi = #selects > 1 and session.eqp ~= nil
  local compound_line = multi
    and not first_rec
    and eqp.add(session, "COMPOUND QUERY", s, "compound")
  eqp.push(session, compound_line or nil)
  local function part_line(k)
    if not multi then
      return nil
    elseif first_rec then
      local word = k < first_rec and "SETUP" or "RECURSIVE STEP"
      return eqp.add(session, word, s, word)
    elseif k == 1 then
      return eqp.add(session, "LEFT-MOST SUBQUERY", selects[k], "part")
    end
    local op = ops[k]
    local word = op == "union all" and "UNION ALL" or (op:upper() .. " USING TEMP B-TREE")
    return eqp.add(session, word, selects[k], "part")
  end
  for k, c in ipairs(selects) do
    local part = part_line(k)
    eqp.push(session, part)
    if k == first_rec then
      -- The recursive table: the setup's columns (the CTE's names for them).
      local names = rec.ast.columns
      local n1 = #cores[1].names
      if names and #names ~= n1 then
        E.raise("ERROR", "table %s has %d values for %d columns", rec.name, n1, #names)
      end
      local m = {}
      for i = 1, n1 do
        m[i] = { parts = {} }
        for j = 1, k - 1 do
          m[i].parts[j] = cores[j].cols[i]
        end
        m[i].coll = collations.merge(m[i].parts)
        m[i].aff = compound_affinity(cores, i, k - 1)
      end
      rec.rec_def = subquery_def({ names = cores[1].names, cols = m }, rec.name, 1, names)
      rec.rec_store = { idx = {}, rows = {} }
      rec.err = "multiple recursive references: %s"
    end
    if first_rec and k >= first_rec then
      rec.rec_term = c
      cores[k] = core(c)
      rec.rec_term = nil
      if cores[k].win then
        E.raise("ERROR", "cannot use window functions in recursive queries")
      elseif cores[k].agg then
        E.raise("ERROR", "recursive aggregate queries not supported")
      end
    else
      cores[k] = core(c)
    end
    eqp.pop(session, part)
    -- The CTE's columns against its first SELECT's, before the SELECTs' against each other
    -- (select.c resolveFromTermToCte checks it when it expands the CTE).
    local names = k == 1 and rec and rec.ast.columns
    if names and #names ~= #cores[1].names then
      E.raise("ERROR", "table %s has %d values for %d columns", rec.name, #cores[1].names, #names)
    end
  end
  eqp.pop(session, compound_line or nil)
  local n = #cores[1].names
  for k = 2, #cores do
    if #cores[k].names ~= n then
      if ops[k] == "union all" and s.values and s.compound[k - 1].select.values then
        E.raise("ERROR", "all VALUES must have the same number of terms")
      end
      E.raise(
        "ERROR",
        "SELECTs to the left and right of %s do not have the same number of result columns",
        ops[k]:upper()
      )
    end
  end

  local compared = false
  for k = 2, #cores do
    if ops[k] ~= "union all" then
      compared = true
      for _, c in ipairs(cores) do
        groupable_columns(session, c.cols, n, ops[k]:upper())
      end
    end
  end

  -- Each column's collation and affinity.
  local meta, keyfns, sorted = {}, {}, {}
  local correlated = false
  for _, c in ipairs(cores) do
    correlated = correlated or c.correlated or false
  end
  for i = 1, n do
    local m = { column = nil, parts = {} }
    for k, c in ipairs(cores) do
      local cm = c.cols[i]
      m.parts[k] = cm
    end
    m.coll = collations.merge(m.parts, compared)
    if distinct.any(session) then
      local types = {}
      for k, cm in ipairs(m.parts) do
        types[k] = overload.of_column(session, cm)
      end
      distinct.matched((ops[2] or "values"):upper(), types, #cores)
    end
    if session.flagging then
      local types = {}
      for k, cm in ipairs(m.parts) do
        types[k] = overload.of_column(session, cm)
      end
      local what = (ops[2] or "values"):upper()
      require("flatql.typeflag").matched(session, what, types, #cores, s)
    end
    m.aff, m.mixed = compound_affinity(cores, i, #cores)
    meta[i] = m
    if session.typing then
      paramtype.columns(session, { m })
    end
    keyfns[i] = m.coll and m.coll.key or false
    sorted[i] = { cmp = cmpfn(m.coll), nulls_first = true, keys = true }
  end
  if T.rows then
    for _, c in ipairs(cores) do
      c.run, c.feed = sqlrow().named_columns(c.run, meta, session), nil
    end
  end

  -- ORDER BY (select.c resolveCompoundOrderBy).
  local terms = {}
  for i, o in ipairs(s.order_by or {}) do
    local e = o.expr
    local base = e.kind == "collate" and e.expr or e
    local col
    if base.kind == "literal" and type(base.value) == "number" then
      if base.value < 1 or base.value > n then
        E.raise(
          "ERROR",
          "%s ORDER BY term out of range - should be between 1 and %d",
          ordinal(i),
          n
        )
      end
      col = base.value
    else
      for _, c in ipairs(cores) do
        if base.kind == "column" and not base.table then
          col = c.aliases[lower(base.name)]
        end
        for j = 1, n do
          if col then
            break
          end
          if same_term(base, c, j) then
            col = j
          end
        end
        if col then
          break
        end
      end
    end
    if not col then
      E.raise("ERROR", "%s ORDER BY term does not match any column in the result set", ordinal(i))
    end
    groupable_columns(session, { meta[col] }, 1, "ORDER BY")
    local coll = meta[col].coll
    if e.kind == "collate" then
      coll = collations.resolve(session, e.collation, e.home)
    end
    local desc = o.desc == true
    local nulls_first = not desc
    if o.nulls then
      nulls_first = o.nulls == "first"
    end
    terms[i] = { col = col, cmp = cmpfn(coll), desc = desc, nulls_first = nulls_first }
  end
  local by_terms = order_compare(terms)

  local limits = limits_of(s, M.context(session, nil, param), true)

  local function key(r)
    return T.tuple_key(r, n, keyfns)
  end
  -- What gives a SELECT's rows, and those of the first to of them combined.
  local function core_feed(c)
    return c.feed
      or function(take)
        for _, row in ipairs(c.run()) do
          if take(row) then
            return
          end
        end
      end
  end
  local same = { n = n, keys = keyfns, terms = sorted }
  local function combine(to)
    local rows = core_feed(cores[1])
    for k = 2, to do
      local left, right, op = rows, core_feed(cores[k]), ops[k]
      if op == "union all" then
        rows = function(take)
          local enough
          local function each(row)
            enough = take(row)
            return enough
          end
          left(each)
          if not enough then
            right(take)
          end
        end
      else
        rows = M.set_operation(session, same, left, right, op)
      end
    end
    return rows
  end

  if first_rec then
    if s.with_ties then
      E.raise("UNSUPPORTED", "FETCH ... WITH TIES in a recursive query is not supported")
    end
    local store, union = rec.rec_store, ops[#cores] == "union"
    local function less(a, b)
      local c = by_terms(a.k, b.k)
      if c ~= 0 then
        return c < 0
      end
      return a.seq < b.seq
    end
    local function stream()
      local limit, offset = limits()
      local seen = union and {} or nil
      local queue, head, tail, seq = {}, 1, 0, 0
      local function push(r)
        if seen then
          local kk = key(r)
          if seen[kk] then
            return
          end
          seen[kk] = true
        end
        if #terms == 0 then
          tail = tail + 1
          queue[tail] = r
          return
        end
        -- A binary heap by ORDER BY, then by arrival.
        seq = seq + 1
        local kv = {}
        for t, term in ipairs(terms) do
          kv[t] = r[term.col]
        end
        local item = { r = r, k = kv, seq = seq }
        local i = #queue + 1
        queue[i] = item
        while i > 1 do
          local p = math.floor(i / 2)
          if not less(queue[i], queue[p]) then
            break
          end
          queue[i], queue[p] = queue[p], queue[i]
          i = p
        end
      end
      local function pop()
        if #terms == 0 then
          local r = queue[head]
          if r == nil then
            return nil
          end
          queue[head] = nil
          head = head + 1
          return r
        end
        local top = queue[1]
        if top == nil then
          return nil
        end
        local last = queue[#queue]
        queue[#queue] = nil
        if #queue > 0 then
          queue[1] = last
          local i, size = 1, #queue
          while true do
            local l, r = 2 * i, 2 * i + 1
            local m = i
            if l <= size and less(queue[l], queue[m]) then
              m = l
            end
            if r <= size and less(queue[r], queue[m]) then
              m = r
            end
            if m == i then
              break
            end
            queue[i], queue[m] = queue[m], queue[i]
            i = m
          end
        end
        return top.r
      end
      combine(first_rec - 1)(function(r)
        push(r)
      end)
      local pending
      local skipped, given = 0, 0
      return function()
        while true do
          if pending then
            -- The recursive step of the row given last (after it, as SQLite: a LIMIT
            -- reached ends before it).
            store.rows = { pending }
            pending = nil
            for k = first_rec, #cores do
              for _, r in ipairs(cores[k].run()) do
                push(r)
              end
            end
          end
          if limit and given >= limit then
            return nil
          end
          local r = pop()
          if r == nil then
            return nil
          end
          pending = r
          if skipped < offset then
            skipped = skipped + 1
          else
            given = given + 1
            return r
          end
        end
      end
    end
    return {
      names = cores[1].names,
      run = function(max)
        local out = {}
        if max == 0 then
          return out
        end
        for r in stream() do
          out[#out + 1] = r
          if max and #out >= max then
            break
          end
        end
        return out
      end,
      lazy = true,
      feed = function(take)
        for r in stream() do
          if take(r) then
            return
          end
        end
      end,
      cols = meta,
      last = cores[#cores].cols,
      correlated = correlated,
      cores = cores,
      recursive = true,
    }
  end

  local output = { limits = limits, terms = terms, at = {}, n = n, width = n, ties = s.with_ties }
  for i, t in ipairs(terms) do
    output.at[i] = t.col
  end
  local rows = combine(#cores)
  local function feed(take, max)
    local put, finish = M.chain(session, output, take, max)
    rows(put)
    finish()
  end

  local function run(max)
    local result, k = {}, 0
    feed(function(row)
      k = k + 1
      result[k] = row
    end, max)
    return result
  end

  return {
    names = cores[1].names,
    run = run,
    feed = feed,
    cols = meta,
    last = cores[#cores].cols,
    correlated = correlated,
    cores = cores,
    ops = ops,
  }
end

-- FETCH FIRST p PERCENT ROWS ONLY (the standard's F866): the query's rows without its
-- limits, then from OFFSET on CEILING(p * N / 100) of them, N all of them (Oracle's reading).
local function percent_plan(session, s, param, outer, rec)
  local inner = {}
  for k, v in pairs(s) do
    inner[k] = v
  end
  inner.limit_percent, inner.offset = nil, nil
  local plan = plan_select(session, inner, param, outer, rec)
  local cx = M.context(session, nil, param)
  local px = compile(s.limit_percent, cx)
  local ox = s.offset and compile(s.offset, cx)
  local out = {}
  for k, v in pairs(plan) do
    out[k] = v
  end
  out.feed, out.lazy = nil, nil
  local run = plan.run
  out.run = function(max)
    local rows = run()
    local p = px.f({})
    if p == NULL then
      p = 0
    end
    local pv = T.realvalue(p)
    local n = math.ceil(math.max(0, math.min(100, pv)) * #rows / 100)
    local offset = ox and limit_value(ox) or 0
    if offset < 0 then
      offset = 0
    end
    if max and max < n then
      n = max
    end
    local result = {}
    for i = offset + 1, math.min(offset + n, #rows) do
      result[#result + 1] = rows[i]
    end
    return result
  end
  return out
end

function plan_select(session, s, param, outer, rec)
  if s.limit_percent then
    return percent_plan(session, s, param, outer, rec)
  end
  if not s.compound and not s.values then
    return select_core(session, s, param, outer, true)
  end
  return compound(session, s, param, outer, rec)
end

---Plan a SELECT (a compound one, VALUES, one with a WITH clause): the names of its
---columns, a function giving its rows (arrays of values), what comparisons need of its
---columns (cols; last: of the last SELECT, as a subquery's value is compared), whether it
---reads an outer query's row, and (stream) a function giving its rows one at a time when
---it can.
---@param session table { dbs, realm }
---@param s table the select statement
---@param param fun(e: table): flatql.Value
---@param outer table? the context of the query it is a subquery of
---@param rec table? the CTE it is the query of
---@return table plan { names, run, stream?, cols, last, correlated }
function M.select(session, s, param, outer, rec)
  local plan
  if s.ctes then
    local ctes = s.ctes
    plan = M.with_ctes(session, ctes, outer, plan_select, session, s, param, outer, rec)
  else
    plan = plan_select(session, s, param, outer, rec)
  end
  if session.typing then
    paramtype.columns(session, plan.last)
  end
  return plan
end

return M
