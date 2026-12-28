-- The executor (ARCHITECTURE.md#a-statement): runs one parsed statement on a session's
-- databases. SELECT runs the planner's plan; INSERT, UPDATE and DELETE change a table's
-- rows and indexes, checking its declared types (STRICT), NOT NULL, CHECK, PRIMARY KEY and
-- UNIQUE, and fire triggers (trigger.lua); CREATE and DROP TABLE, VIEW, TRIGGER and INDEX
-- change the catalog. Every change pushes its undo on the session's journal, so a
-- statement that fails leaves nothing behind (txn.lua).
local M = {}

local E = require("flatql.error")
local T = require("flatql.types")
local planner = require("flatql.planner")
local databases = require("flatql.databases")
local assertion = require("flatql.assertion")
local collation = require("flatql.collation")
local ordering = require("flatql.ordering")
local constraint = require("flatql.constraint")
local storage = require("flatql.storage")
local spill = require("flatql.spill")
local sysversion = require("flatql.sysversion")
local index = require("flatql.index")
local trigger = require("flatql.trigger")
local eqp = require("flatql.eqp")
local med = require("flatql.med")
local fkey = require("flatql.fkey")
local cursor = require("flatql.cursor")
local distinct = require("flatql.distinct")
local overload = require("flatql.overload")
local inherit = require("flatql.inherit")

local NULL = T.NULL
local truth = T.truth

-- filling: REFRESH's or CREATE's rows of a materialized view, the only writes it takes.
local function writable(session, schema, def, store, filling)
  if def.view then
    E.raise("ERROR", "cannot modify %s because it is a view", def.name)
  elseif def.matview and not filling then
    E.raise("ERROR", 'cannot change materialized view "%s"', def.name) -- execMain.c:1125
  elseif store.readonly then
    E.raise("ERROR", "table %s.%s may not be modified", schema, def.name)
  elseif session.dbs:readonly_schema(schema) then
    E.raise("READONLY", "attempt to write a readonly database")
  elseif store.fmt and store.fmt.level == "readonly" then
    E.raise(
      "READONLY",
      "table %s is in the %s format, which flatql only reads",
      def.name,
      store.fmt.name
    )
  end
  session.dbs:materialize(store)
end

-- A table of a type that has no values of its own has no rows of its own either: it is no
-- updatable table (11.3 GR 4 n), its subtables are.
local function updatable(def)
  if def.abstract then
    local text = "cannot change table %s: its type %s is not instantiable"
    E.raise("ERROR", text, def.name, def.of_type)
  end
end

local instead_of -- INSERT, UPDATE, DELETE of a view (below)
local merge_statement -- MERGE (below)

local function default_of(session, def, cid, st, mem)
  return planner.default_value(session, def, cid, st, mem)
end

-- A value a SET or MERGE's INSERT gives a column, compiled.
local function set_value(session, def, cid, e, cx)
  local x = planner.compile(e, cx)
  if session.flagging then
    require("flatql.typeflag").store(session, def.columns[cid], overload.type_of(e, cx), e)
  end
  if distinct.any(session) then
    local conv, f = distinct.assign(session, def.columns[cid], overload.type_of(e, cx)), x.f
    if conv then
      return {
        f = function(row)
          return conv(f(row))
        end,
      }
    end
  end
  return x
end

-- The value of a VALUES item DEFAULT (the standard's F221): its place takes the column's
-- default, as a column not named does.
local DEFAULT = setmetatable({}, {
  __tostring = function()
    return "DEFAULT"
  end,
})

-- Whether place i of every row is DEFAULT (rows: an INSERT's VALUES' values, or MERGE's
-- INSERT's expressions).
local function all_default(rows, i)
  if not rows then
    return false
  end
  for _, vals in ipairs(rows) do
    local v = vals[i]
    if not (v == DEFAULT or type(v) == "table" and v.kind == "default") then
      return false
    end
  end
  return true
end

-- The identity columns among an INSERT's targets (rewriteHandler.c
-- rewriteTargetListIU): GENERATED ALWAYS takes no value unless OVERRIDING SYSTEM VALUE,
-- or DEFAULT in every row; OVERRIDING USER VALUE ignores the values given to any. The
-- places to ignore, or nil.
local function identity_targets(def, targets, overriding, rows)
  local skip
  for i, cid in ipairs(targets) do
    local col = def.columns[cid]
    if col.hidden then
      E.raise("ERROR", 'column "%s" is flatql\'s own: it cannot be written', col.name)
    elseif col.system and overriding ~= "user" and not all_default(rows, i) then
      -- 14.11 SR 11 b, d: ROW START and ROW END too, and no OVERRIDING SYSTEM VALUE
      E.raise("ERROR", 'cannot insert a non-DEFAULT value into column "%s"', col.name)
    elseif col.identity == "always" and overriding == nil and not all_default(rows, i) then
      E.raise("ERROR", 'cannot insert a non-DEFAULT value into column "%s"', col.name)
    elseif (col.identity or col.system) and overriding == "user" then
      skip = skip or {}
      skip[i] = true
    end
  end
  return skip
end

-- A generated column among an INSERT's targets: only DEFAULT, in every row (PostgreSQL's).
local function generated_targets(def, targets, rows)
  for i, cid in ipairs(targets) do
    local col = def.columns[cid]
    if col.generated and not all_default(rows, i) then
      E.raise("ERROR", 'cannot INSERT into generated column "%s"', col.name)
    end
  end
end

-- An UPDATE of a GENERATED ALWAYS identity column (rewriteHandler.c: only to DEFAULT).
local function identity_update(col, a)
  if col.hidden then
    E.raise("ERROR", 'column "%s" is flatql\'s own: it cannot be written', col.name)
  elseif col.self_ref then -- (9075-2 4.15.9)
    E.raise("ERROR", 'self-referencing column "%s" cannot be updated', col.name)
  elseif (col.system or col.identity == "always") and a.expr.kind ~= "column_default" then
    E.raise("ERROR", 'column "%s" can only be updated to DEFAULT', col.name)
  end
end

-- A SET list with its c = DEFAULT items (the standard's F221) made the column's default,
-- computed for each row it is written in; a generated column's dropped (it is computed
-- anyway, PostgreSQL's). A view's columns have none: NULL.
local function set_defaults(set, def, st)
  local out, seen = nil, {}
  for _, a in ipairs(set) do
    -- 9075-2 14.15 SR 8 (SQLite takes the last)
    local name = a.column:lower()
    if seen[name] then
      E.raise("ERROR", 'multiple assignments to same column "%s"', a.column)
    end
    seen[name] = true
  end
  for i, a in ipairs(set) do
    if a.expr.kind == "default" then
      if not out then
        out = {}
        for j = 1, i - 1 do
          out[j] = set[j]
        end
      end
      local cid = def.by_name[a.column:lower()]
      if def.view then
        out[#out + 1] =
          { column = a.column, tok = a.tok, expr = { kind = "literal", value = NULL } }
      elseif not (cid and def.columns[cid].generated) then
        local x = cid and { kind = "column_default", def = def, cid = cid, st = st } or a.expr
        out[#out + 1] = { column = a.column, tok = a.tok, expr = x }
      end
    elseif out then
      out[#out + 1] = a
    end
  end
  return out or set
end

-- A statement with another SET list (the parsed one is kept as it is: it is run again).
local function with_set(s, set)
  if set == s.set then
    return s
  end
  local c = {}
  for k, v in pairs(s) do
    c[k] = v
  end
  c.set = set
  return c
end

-- What computes a row's own values as it is written: the system's period (sysversion.lua), the
-- generated columns; nil when there are none.
local function computed(session, def, st)
  local gen = def.has_generated and planner.generated(session, def) or nil
  if not def.sysperiod then
    return gen
  end
  local stamp = sysversion.stamp(session, def, st)
  return function(row)
    stamp(row)
    if gen then
      gen(row)
    end
  end
end

-- A value checked against its column's declared type (STRICT: converted without loss, or
-- refused; design 7.7). loose: a value the table has already, of any length (types.store).
local function store_value(def, cid, v, session, loose)
  local col = def.columns[cid]
  local c = T.store(v, col, loose)
  if c == nil and T.is_decimal(v) and v.e == 0 and col.affinity == "INTEGER" then
    E.raise("MISMATCH", "integer out of range")
  elseif c == nil and (def.inferred or col.infer) then
    -- An inferred type widens instead of refusing (design 7.7): INTEGER to REAL, else to
    -- ANY (TEXT in CSV, which holds any value as text).
    local old = col.affinity
    local wide = (old == "INTEGER" and T.coerce(v, "REAL") ~= nil) and "REAL"
      or (def.text and "TEXT" or "ANY")
    col.affinity = wide
    if session then
      session.journal:push(function()
        col.affinity = old
      end)
    end
    c = T.coerce(v, wide)
  end
  if c ~= nil and col.xtype and col.xtype.input then
    local ok, x = pcall(col.xtype.input, c) -- the type's canonical value (design 16.10)
    if not ok then
      E.raise(
        "MISMATCH",
        "cannot store %s in %s column %s.%s: %s",
        tostring(T.totext(v)),
        col.type,
        def.name,
        col.name,
        type(x) == "table" and x.message or tostring(x)
      )
    end
    c = x
  end
  if c == nil then
    local kind = T.typeof(v):upper()
    local own = col.affinity == "ROW" or col.affinity == "OBJECT"
    local of = (T.is_collection(v) or T.is_row(v) or own) and col.affinity
    local xml = col.affinity == "XML" or T.is_xml(v)
    E.raise_state(
      "MISMATCH",
      (xml or own or of == "ARRAY" or of == "MULTISET") and (xml or of ~= kind) and "42804"
        or "22018",
      "cannot store %s value in %s column %s.%s",
      kind,
      col.type or col.affinity,
      def.name,
      col.name
    )
  end
  if col.domain then
    -- its domain's NOT NULL and CHECKs (domains.c domain_check), as the value is made one
    require("flatql.domain").check(session, col.domain, c)
  end
  return c
end

-- NOT NULL, then CHECK (insert.c sqlite3GenerateConstraintChecks); UNIQUE comes after.
local function check_row(session, def, row)
  for cid, col in ipairs(def.columns) do
    if col.notnull and row[cid] == NULL then
      local about = { def = def, column = cid }
      constraint.fail(about, "NOT NULL constraint failed: %s.%s", def.name, col.name)
    end
  end
  local checks = planner.checks(session, def)
  if checks then
    checks(row)
  end
  if def.under then -- (its supertables' too)
    local about, fmt, a, b = inherit.broken(session, def, row)
    if about then
      constraint.fail(about, fmt --[[@as string]], a, b)
    end
  end
end

-- For an upgrade's rows (upgrade.lua): the checks every write makes.
M.store_value, M.check_row = store_value, check_row

-- The largest INTEGER PRIMARY KEY in a store (cached; nil after a delete).
local function maxid(st)
  if st.maxid == nil then
    local m = 0
    local cid = st.def.rowid
    for _, row in ipairs(st.rows) do
      local v = row[cid]
      if type(v) == "number" and v > m then
        m = v
      end
    end
    st.maxid = m
  end
  return st.maxid
end

-- Conflict resolution (insert.c sqlite3GenerateConstraintChecks) ------------------------

-- A constraint failed under alg: FAIL keeps the statement's earlier rows, ROLLBACK ends
-- the transaction (M.run reads err.resolve); ABORT, and REPLACE where it cannot replace,
-- undo the statement.
local function violated(alg, about, fmt, ...)
  local err = constraint.new(about, fmt, ...)
  if alg == "fail" or alg == "rollback" then
    err.resolve = alg
  end
  error(err, 0)
end

-- The position of a row of the statement's store: found once for every row and kept while
-- rows change in place or are appended (set_pos); a delete forgets them (st.posof = nil).
-- Kept on the store, from one statement to the next (flatql_fdw's, one row each), checked
-- at each use: a stale position is found again.
local POSOF = { __mode = "k" }
local function pos_of(w, row)
  local st = w.st
  local map = st.posof
  local rows = st.rows
  local p = map and map[row]
  if p and rows[p] == row then
    return p
  end
  -- None yet, or one a trigger's statement made stale (it moved rows, or replaced one).
  map = setmetatable({}, POSOF)
  for i, r in ipairs(rows) do
    map[r] = i
  end
  st.posof = map
  return map[row]
end

local function set_pos(w, row, pos)
  local map = w.st.posof
  if map then
    map[row] = pos
  end
end

-- The UNIQUE indexes in the order SQLite checks them: an upsert's targets in the order of
-- their clauses, the INTEGER PRIMARY KEY after them (first when there are none), then the
-- others latest first (build.c sqlite3CreateIndex puts a new index at the head of the
-- table's list), those whose constraint says ON CONFLICT REPLACE after the rest
-- (build.c:4655). flatql's PRIMARY KEY index is the first made whatever the order of the
-- constraints, so it is checked last of its kind. defer: the INTEGER PRIMARY KEY's
-- REPLACE (its own, the statement naming none) goes last when the table has other
-- indexes (insert.c:2329).
local function check_order(def, st, targets, defer)
  if not targets and not defer and st.check_order_of == st.idx then
    return st.check_order
  end
  local order, used = {}, {}
  local function add(ix)
    if not used[ix] then
      used[ix] = true
      order[#order + 1] = ix
    end
  end
  for _, ix in ipairs(targets or {}) do
    add(ix)
  end
  if def.rowid and not defer then
    add(st.idx[1])
  end
  for _, replace in ipairs({ false, true }) do
    for k = #st.idx, 1, -1 do
      local ix = st.idx[k]
      if ix.map and (ix.on_conflict == "replace") == replace then -- a UNIQUE one
        add(ix)
      end
    end
  end
  if def.rowid then
    add(st.idx[1])
  end
  if not targets and not defer then
    st.check_order, st.check_order_of = order, st.idx -- kept while the indexes are
  end
  return order
end

-- An AUTOINCREMENT table's largest id ever used (st.seq), before a statement writes it:
-- at least its largest id now, and the one its database's values file records
-- (sequence.lua). Once a store: a store read again (its file changed) folds again.
local function fold_seq(st)
  if not st.folded then
    st.folded = true
    local mark = st.owner and st.key and st.owner:autoinc_mark(st.key) or 0
    st.seq, st.seq_disk = math.max(st.seq or 0, maxid(st), mark), mark
  end
end

-- What a statement writes with: its table, its conflict algorithm (alg: "abort", "fail",
-- "ignore", "replace" or "rollback"), the order of the UNIQUE checks. One per store, made
-- again for each statement (a statement writes one table, and none runs inside another's
-- writing): a new table per statement costs a single-row INSERT about a tenth.
local function writer(session, def, st, alg, upsert)
  if def.autoincrement then
    fold_seq(st)
  end
  local w = st.writer
  local nested = session.trig_depth and session.trig_depth > 0
  if nested or not w then
    -- keys: the key in each index (w.order's) of the row admit checked. A trigger's
    -- statement writes with one of its own: the statement firing it may be writing the
    -- same table with the store's.
    w = { keys = {} }
    if not nested then
      st.writer = w
    end
  end
  -- alg: the statement's (OR alg, REPLACE INTO), nil when it names none: then each
  -- constraint's own ON CONFLICT, else ABORT.
  w.session, w.def, w.st, w.alg = session, def, st, alg
  local defer = alg == nil and def.rowid and st.idx[1].on_conflict == "replace" and #st.idx > 1
  if upsert or defer or st.check_order_of ~= st.idx then
    w.order = check_order(def, st, upsert and upsert.targets, defer)
  else
    w.order = st.check_order
  end
  w.rowid_ix = def.rowid and st.idx[1] or nil
  w.gone, w.upsert, w.vals = nil, upsert, nil -- gone: rows REPLACE deleted
  -- The triggers that fire (trigger.select's lists): before and after the statement's
  -- writes; the DELETE triggers of rows REPLACE deletes (with recursive_triggers).
  w.tb, w.ta, w.rdb, w.rda, w.moving, w.set_cids = nil, nil, nil, nil, nil, nil
  w.refired, w.updating, w.fk, w.skip, w.view_checks = nil, nil, nil, nil, nil
  w.portion, w.top = nil, nil
  w.peers = nil -- the family's other tables with its keys (inherit.lua), found when first asked
  -- NEXT VALUE FOR's memories (planner's next_row): an INSERT's rows of VALUES, the row
  -- being written, a SET list's.
  w.memos, w.next_row, w.set_row = nil, {}, nil
  for _, ix in ipairs(st.idx) do
    if ix.deferrable or ix.period then
      -- its keys are checked at the statement's end or at COMMIT (check_deferrable)
      session.uq_pending = session.uq_pending or {}
      session.uq_pending[st] = true
      break
    end
  end
  return w
end

-- The deferrable UNIQUE indexes of the stores written since the last check (writer's
-- session.uq_pending): the immediate ones' at a statement's end, all at COMMIT or when
-- the statement is the transaction (all). A store that keeps no deferred index is done.
-- session.uq_later keeps the stores that had a deferred one until the transaction ends: a
-- ROLLBACK TO may bring back what SET CONSTRAINTS (again) found gone.
local function check_deferrable(session, all, again)
  local pending, later = session.uq_pending, session.uq_later
  if later and (all or again) then
    pending = pending or {}
    session.uq_pending = pending
    for st in pairs(later) do
      pending[st] = true
    end
  end
  if not pending then
    return
  end
  for st in pairs(pending) do
    local keep = false
    for _, ix in ipairs(st.idx) do
      local mode = ix.deferrable and fkey.mode(session, ix.name, ix.deferrable)
      if ix.fresh then
        index.check_fresh(st, ix)
      elseif mode == "immediate" or (all and ix.deferrable) then
        inherit.unique(session, st, ix)
      elseif ix.deferrable then
        keep = true
      end
    end
    if keep then
      session.uq_later = session.uq_later or {}
      session.uq_later[st] = true
    else
      pending[st] = nil
    end
  end
  if next(pending) == nil then
    session.uq_pending = nil
  end
end

-- A table (name; or every one of a database) whose deferred keys have duplicates now is not
-- dropped: its rows may have been copied elsewhere (PostgreSQL's CheckTableNotInUse, which
-- refuses one whose duplicates are gone too).
local function refuse_pending(session, schema, name)
  local d, sc = session.dbs:unit_of(schema)
  local prefix = sc .. "\0"
  for _, list in ipairs({ session.uq_pending or {}, session.uq_later or {} }) do
    for st in pairs(list) do
      local key = prefix .. st.def.name:lower()
      if d.stores[key] == st and (not name or st.def.name:lower() == name:lower()) then
        for _, ix in ipairs(st.idx) do
          if ix.deferrable and not pcall(inherit.unique, session, st, ix) then
            E.raise(
              "ERROR",
              "cannot drop table %s because it has deferred UNIQUE violations",
              st.def.name
            )
          end
        end
      end
    end
  end
end

-- Fire a list of triggers for a row of a statement writing w (trigger.fire). Whether one
-- raised IGNORE.
local function fire(w, list, new, old, unset)
  return trigger.fire(w.session, list, new, old, w.alg, unset)
end

-- A row in the way of REPLACE deleted: out of its store and its indexes. Its position.
-- While an UPDATE's REPLACE deletes a row with triggers for a UNIQUE index (not for the
-- INTEGER PRIMARY KEY), the table is locked to the triggers (insert.c:2680:
-- OP_CursorLock; SQLITE_CONSTRAINT_PINNED, "constraint failed"): a statement of theirs
-- that writes it fails. Unlocked when the statement fails (M.run).
local function pinned(w)
  local st = w.st
  local p = st.pinned
  if p and p ~= w then
    E.raise("CONSTRAINT", "constraint failed")
  elseif st.final then
    require("flatql.delta").check(w.session, st)
  end
end

-- A statement's table when it is FINAL TABLE's: nothing else may write it until it ends
-- (delta.lua; pinned).
local function final_table(session, s, st)
  if s.delta == "final" then
    st.final = session.trig_depth or 0
    session.final = session.final or {}
    table.insert(session.final, st)
  end
end

local function remove_row(w, row, ipk)
  local st, session = w.st, w.session
  pinned(w)
  local fires = w.rdb or w.rda
  local lock = fires and w.updating and not ipk
  if fires then
    w.refired = true -- the row's constraints are checked again (below, recheck)
    if lock then
      st.pinned = w -- insert.c:2680, OP_CursorLock
      session.pinned = session.pinned or {}
      session.pinned[st] = true
    end
  end
  if w.rdb then
    fire(w, w.rdb, nil, row) -- REPLACE's delete fires them with recursive_triggers (insert.c)
  end
  local fk = w.fk
  if fk then
    fkey.removing(fk, row)
  end
  if w.def.sysperiod then
    sysversion.keep(session, w.def, st, row)
  end
  local pos = pos_of(w, row)
  table.remove(st.rows, pos)
  databases.remove_keys(st, row)
  st.posof = nil
  w.gone = w.gone or {}
  w.gone[row] = true
  if session.trig_depth then
    trigger.moved(session, row, nil)
  end
  local saved_max = st.maxid
  st.maxid = nil
  session.dbs:touch(st)
  session.journal:push(function()
    table.insert(st.rows, pos, row)
    databases.add_keys(st, row)
    st.maxid = saved_max
  end)
  if fk then
    fkey.actions(fk, row, nil)
  end
  if w.rda then
    fire(w, w.rda, nil, row)
  end
  if lock then
    st.pinned = nil
    session.pinned[st] = nil
  end
  return pos
end

-- The other tables of the family that have a writer's keys (inherit.peers), false: none.
local function peers_of(w)
  if w.peers == nil then
    w.peers = inherit.peers(w.session, w.st) or false
  end
  return w.peers
end

-- Whether a row (an INSERT's, or an UPDATE's new values for old) may be stored: NOT NULL,
-- CHECK, then the UNIQUE indexes, a failure resolved by alg (the statement's), else by
-- the constraint's ON CONFLICT, else ABORT (insert.c:2019, 2102, 2541; a CHECK's own is
-- ignored). "ok" (REPLACE having deleted the rows in the way: with the position and the
-- row that had its INTEGER PRIMARY KEY), "ignore", or "upsert" with the row in the way
-- and the ON CONFLICT clause for it.
-- (A subtable's row: also those of its supertables, whose keys are unique over all their
-- subtables. A row of another table in the way is not REPLACEd or updated: it is an ABORT.)
local function admit(w, row, old, alg, upsert)
  local def, session = w.def, w.session
  if def.foreign then
    -- A foreign table's constraints are not checked here (create_foreign_table.sgml:455):
    -- they say what its source holds. It has no UNIQUE index.
    return "ok"
  end
  for cid, col in ipairs(def.columns) do
    if col.notnull and row[cid] == NULL then
      local a = alg or col.notnull_conflict or "abort"
      if a == "replace" and col.default_sql then
        row[cid] = store_value(def, cid, default_of(session, def, cid, w.st), session)
      end
      if row[cid] == NULL then
        if a == "ignore" then
          return "ignore"
        end
        local about = { def = def, column = cid }
        violated(a, about, "NOT NULL constraint failed: %s.%s", def.name, col.name)
      end
    end
  end
  local checks = planner.checks(session, def)
  local failed, check
  if checks then
    failed, check = checks(row, true)
  end
  if failed then
    if alg == "ignore" then
      return "ignore"
    end
    local about = { def = def, item = check }
    violated(alg or "abort", about, "CHECK constraint failed: %s", failed) -- REPLACE: as ABORT
  end
  if def.under then
    local about, fmt, a, b = inherit.broken(session, def, row)
    if about and alg == "ignore" then
      return "ignore"
    elseif about then
      violated(alg or "abort", about, fmt, a, b)
    end
  end
  local peers = def.of_type and peers_of(w)
  local at, was
  local keys = w.keys
  for n, ix in ipairs(w.order) do
    local k = databases.key(ix, row)
    keys[n] = k or false
    local other = k ~= nil and ix.map[k]
    if other and other ~= old then
      local clause = upsert and (upsert.by_index[ix] or upsert.any)
      local a = alg or ix.on_conflict or "abort"
      if clause then
        return "upsert", other, clause
      elseif a == "ignore" then
        return "ignore"
      elseif a == "replace" then
        local pos = remove_row(w, other, ix == w.rowid_ix)
        if ix == w.rowid_ix then
          at, was = pos, other
        elseif at and pos < at then
          at = at - 1
        end
      else
        local about = { def = ix.over and ix.over.def or def, index = ix.name }
        violated(a, about, "UNIQUE constraint failed: %s", ix.label)
      end
    elseif peers and peers[ix] and k ~= nil and inherit.taken(peers[ix], k) then
      local clause = upsert and (upsert.by_index[ix] or upsert.any)
      if clause and clause.nothing or not clause and (alg or ix.on_conflict) == "ignore" then
        return "ignore"
      end
      local about = { def = ix.over and ix.over.def or def, index = ix.name }
      violated(alg or "abort", about, "UNIQUE constraint failed: %s", ix.label)
    end
  end
  return "ok", at, was
end

-- A new row's INTEGER PRIMARY KEY when it has none: the next integer, as SQLite's rowid
-- (AUTOINCREMENT: never one used before).
local function assign_id(w, row)
  local def, st = w.def, w.st
  local cid = def.rowid
  if cid and row[cid] == NULL then
    local n = maxid(st)
    if def.autoincrement and (st.seq or 0) > n then
      n = st.seq
    end
    if n >= T.MAXINT then
      E.raise("ERROR", "database or disk is full")
    end
    row[cid] = n + 1
    local peers = def.of_type and peers_of(w)
    local list = peers and peers[st.idx[1]]
    while list and inherit.taken(list, databases.key(st.idx[1], row)) do -- a subtable's row
      row[cid] = row[cid] + 1
    end
  end
end

-- An admitted row stored (its keys, admit's, free): appended, or where the row it
-- replaced was (at).
local function add_row(w, row, at, was)
  local st, session, def = w.st, w.session, w.def
  pinned(w)
  if st.foreign then
    med.write(session, st.med_schema, def, st, "insert", nil, row)
  end
  local saved_max, saved_seq = st.maxid, st.seq
  local keys = w.keys
  for n, ix in ipairs(w.order) do
    local k = keys[n]
    if k then
      ix.map[k] = row
    end
  end
  local pos = at or #st.rows + 1
  if at then
    table.insert(st.rows, at, row)
    storage.replaced(st, was, row) -- it keeps the replaced row's place in its file
    st.posof = nil
  else
    st.rows[pos] = row
    set_pos(w, row, pos)
  end
  if st.ord then
    index.placed(st, row, pos)
    index.add_unmapped(st, row)
  elseif st.track then
    index.note(st, row, true)
  end
  session.dbs:touch(st)
  local cid = def.rowid
  if cid then
    local id = row[cid]
    if id > maxid(st) then
      st.maxid = id
    end
    if def.autoincrement and id > (st.seq or 0) then
      st.seq = id
    end
  end
  session.journal:push(function()
    table.remove(st.rows, pos)
    databases.remove_keys(st, row)
    st.maxid, st.seq = saved_max, saved_seq
  end)
  if w.fk then
    fkey.added(w.fk, row)
  end
  if w.capture then
    w.capture[#w.capture + 1] = row -- the rows a statement of flatql_fdw's wrote
  end
  return pos
end

-- A row changed in place to new, if admitted (alg). Whether it was.
-- After REPLACE's deletes fired triggers, which may have written the table: the UNIQUE
-- constraints once more, a conflict now an ABORT (insert.c:2760). An UPDATE's row that a
-- trigger deleted is left (update.c:1069, OP_NotExists: only the INTEGER PRIMARY KEY's
-- REPLACE gets here, pinned), one a trigger updated is written as it is now. The row's
-- now (nil: gone) and admit's position and row with its INTEGER PRIMARY KEY.
local function recheck(w, row, old)
  w.refired = nil
  if old then
    old = trigger.current(w.session, old)
    if not old then
      return nil
    end
  end
  local _, a, b = admit(w, row, old, "abort")
  return old, a, b
end

local function update_row(w, old, new, alg)
  if admit(w, new, old, alg) == "ignore" then
    return false
  end
  if w.refired then
    old = recheck(w, new, old)
    if not old then
      return false
    end
  end
  pinned(w)
  local st, session, fk = w.st, w.session, w.fk
  storage.guard(st, old, new)
  if st.foreign then
    med.write(session, st.med_schema, w.def, st, "update", old, new)
  end
  if w.def.sysperiod then
    sysversion.keep(session, w.def, st, old)
  end
  if fk then
    fkey.removing(fk, old, new)
  end
  databases.remove_keys(st, old)
  index.carry(st, old, new)
  local ok, err = pcall(databases.add_keys, st, new)
  if not ok then
    databases.add_keys(st, old)
    error(err, 0)
  end
  local rows = st.rows
  local pos = pos_of(w, old)
  rows[pos] = new
  set_pos(w, new, pos)
  storage.replaced(st, old, new)
  if session.trig_depth then
    trigger.moved(session, old, new)
  end
  if session.cursors or session.body_cursors then
    cursor.moved(session, old, new)
  end
  session.dbs:touch(st)
  local saved_max = st.maxid
  if w.def.rowid then
    st.maxid = nil
  end
  session.journal:push(function()
    databases.remove_keys(st, new)
    databases.add_keys(st, old)
    rows[pos] = old
    st.maxid = saved_max
  end)
  if fk then
    fkey.added(fk, new, old)
    fkey.actions(fk, old, new)
  end
  if w.capture then
    w.capture[#w.capture + 1] = new
  end
  return true
end

-- Each row of a statement written by fn(w, item), which counts the rows it changes in
-- w.n. A row is written by steps each whole (admit first, REPLACE's deletes last), so a
-- FAIL keeps what the statement did before it, its row's triggers' too (M.run; insert.c
-- OE_Fail). fn is a function of the module, not a closure per statement, so that LuaJIT's
-- traces of the loop hold from one statement to the next.
local function each_row(w, items, fn, ret, out)
  w.n, w.ret, w.out = 0, ret, out
  local session = w.session
  if not session.trig_depth then
    session.top_writer = w -- the statement's own rows, for a FAIL's changes() (M.run)
  end
  for _, item in ipairs(items) do
    fn(w, item)
  end
  return w.n
end

-- A row changed (old: what it was): counted, and given to RETURNING (the old one to OLD
-- TABLE).
local function changed(w, row, old)
  w.n = w.n + 1
  if w.top then
    w.top.n = w.n + w.top.before
  end
  local ret = w.ret
  if ret then
    w.out[#w.out + 1] = ret.values(w.gives_old and old or row)
  end
end

-- A statement's RETURNING clause compiled, or nil, and the list its rows go to.
---@return flatql.Returning?, table[]?
local function returning(session, s, def, schema, st, param)
  if s.gives then -- (the supertable's: write_family)
    return s.gives.ret, s.gives.out
  elseif not s.returning then
    return nil, nil
  end
  return planner.returning(session, s.returning, def, schema, st, param), {}
end

-- changes() / total_changes() (vdbeaux.c sqlite3VdbeSetChanges, from sqlite3VdbeHalt and
-- OP_ResetCount): an INSERT, UPDATE or DELETE's rows once it ends, a trigger's statement or
-- a foreign key's action too, added to the total at once (a later failure takes nothing
-- away). A trigger's firing keeps the counts it found (trigger.lua, VdbeFrame nDbChange).
local function counted(session, n)
  session.n_changes = n
  session.n_total = (session.n_total or 0) + n
end

-- A statement's result: its changes, and with RETURNING its rows.
local function result(n, ret, out)
  if ret then
    return { changes = n, names = ret.names, rows = out, last = ret.last }
  end
  return { changes = n }
end

-- An INSERT's ON CONFLICT clauses (upsert.c sqlite3UpsertAnalyzeTarget): each target
-- matched to a UNIQUE index (its columns in any order, a COLLATE the index's); DO UPDATE
-- compiled over the row in the way (the table's columns, by its alias when it has one)
-- followed by the row proposed (excluded.).
local function plan_upsert(session, s, def, schema, st, param)
  local n = #def.columns
  local tcx =
    planner.context(session, { def = def, schema = schema, alias = s.alias, store = st }, param)
  local cx =
    planner.context(session, { def = def, schema = schema, alias = s.alias, store = st }, param)
  cx.scopes[2] = {
    def = def,
    schema = schema,
    alias = "excluded",
    store = st,
    realm = session.realm,
    index = 2,
    offset = n,
    qualified_only = true,
  }
  cx.clause = "set"
  local up = { by_index = {}, targets = {} }
  local count = #s.upsert
  for k, c in ipairs(s.upsert) do
    local clause = { nothing = c.set == nil }
    if c.set then
      clause.sets = {}
      for i, a in ipairs(set_defaults(c.set, def, st)) do
        local cid = def.by_name[a.column:lower()]
        if not cid then
          E.raise("ERROR", "no such column: %s", a.column)
        elseif def.columns[cid].generated then
          E.raise("ERROR", 'cannot UPDATE generated column "%s"', def.columns[cid].name)
        end
        identity_update(def.columns[cid], a)
        clause.sets[i] = { cid = cid, x = set_value(session, def, cid, a.expr, cx) }
      end
      clause.next_row = cx.next_row
      clause.where = c.where and planner.compile(c.where, cx)
    end
    if not c.target then
      up.any = clause
    else
      local terms = {}
      for i, t in ipairs(c.target) do
        local e, coll = t.expr, nil
        if e.kind == "collate" then
          e, coll = e.expr, collation.resolve(session, e.collation, e.home).name
        end
        local x = planner.compile(e, tcx)
        terms[i] = { cid = x.column and x.cid or nil, coll = coll and coll:lower(), expr = e }
      end
      if c.target_where then
        planner.compile(c.target_where, tcx) -- for its errors
      end
      -- The first UNIQUE index whose terms are the target's in any order, and whose WHERE
      -- (a partial index's) is the target's (upsert.c sqlite3UpsertAnalyzeTarget).
      local found
      local function tree_of(text)
        return planner.index_tree(session, def, text)
      end
      local keys = {}
      for i, dix in ipairs(def.indexes) do
        keys[i] = dix
      end
      for _, dix in ipairs(inherit.indexes(def)) do
        keys[#keys + 1] = dix -- (its supertables')
      end
      for i, dix in ipairs(keys) do
        -- not a deferrable one (PostgreSQL: not an arbiter)
        local fits = dix.unique ~= false and not dix.deferrable and #dix.cols == #terms
        if fits and dix.where_sql then
          fits = c.target_where ~= nil
            and planner.same_expr(c.target_where, tree_of(dix.where_sql), session)
        end
        if fits then
          local all = true
          for m, cid in ipairs(dix.cols) do
            local want = not cid and tree_of(dix.exprs[m]) or nil
            if want and want.kind == "collate" then
              want = want.expr
            end
            local hit = false
            for _, t in ipairs(terms) do
              local same
              if cid then
                same = t.cid == cid
              else
                same = planner.same_expr(t.expr, want, session)
              end
              if same and (not t.coll or t.coll == (dix.colls[m] or "binary"):lower()) then
                hit = true
                break
              end
            end
            if not hit then
              all = false
              break
            end
          end
          if all then
            found = st.idx[i]
            break
          end
        end
      end
      if not found then
        E.raise(
          "ERROR",
          "%sON CONFLICT clause does not match any PRIMARY KEY or UNIQUE constraint",
          count == 1 and "" or (planner.ordinal(k) .. " ")
        )
      end
      if not up.by_index[found] then -- a later clause for the same index never fires
        up.by_index[found] = clause
        up.targets[#up.targets + 1] = found
      end
    end
  end
  return up
end

-- A row an UPDATE changes, as a BEFORE trigger left the table (update.c: the columns the
-- statement does not set read again): new's values of the columns set (cids), cur's of
-- the others.
local function reloaded(w, cur, new, cids)
  local r = {}
  for i = 1, #cur do
    r[i] = cur[i]
  end
  for _, cid in ipairs(cids) do
    r[cid] = new[cid]
  end
  if w.gen then
    w.gen(r)
  end
  return r
end

-- DO UPDATE on the row in the way (old) of a proposed row: the row it became, or nil when
-- its WHERE leaves it. Its constraints are ABORT's (upsert.c sqlite3UpsertDoUpdate).
local function do_update(w, clause, old, row)
  local def, session = w.def, w.session
  local n = #def.columns
  local both = {}
  for i = 1, n do
    both[i], both[n + i] = old[i], row[i]
  end
  if clause.where and truth(clause.where.f(both)) ~= true then
    return nil
  end
  local new = {}
  for i = 1, n do
    new[i] = old[i]
  end
  if clause.next_row then
    clause.next_row.memo = {}
  end
  for _, a in ipairs(clause.sets) do
    new[a.cid] = a.x.f(both)
  end
  for _, a in ipairs(clause.sets) do
    new[a.cid] = store_value(def, a.cid, new[a.cid], session)
  end
  if w.gen then
    w.gen(new)
  end
  local row_now = old
  if clause.ub then
    if fire(w, clause.ub, new, old) then
      return nil
    end
    row_now = trigger.current(session, old)
    if not row_now then
      return nil -- a trigger deleted it
    elseif row_now ~= old then
      new = reloaded(w, row_now, new, clause.set_cids)
    end
  end
  update_row(w, row_now, new, "abort")
  if clause.ua then
    fire(w, clause.ua, new, old)
  end
  return new
end

-- An INSERT's row of values (for w.targets) written.
local function insert_values(w, vals)
  local session, def, st = w.session, w.def, w.st
  local ncols = #def.columns
  local row, given = {}, {}
  local skip = w.skip
  local mem = w.next_row
  mem.memo = w.memos and w.memos[vals]
  for i, cid in ipairs(w.targets) do
    if not (skip and skip[i]) and vals[i] ~= DEFAULT then
      row[cid], given[cid] = vals[i], true
    end
  end
  for cid = 1, ncols do
    if not given[cid] then
      row[cid] = default_of(session, def, cid, st, mem)
    end
  end
  local tb = w.tb
  if def.rowid and row[def.rowid] == NULL and not tb then
    assign_id(w, row)
  end
  for i = 1, ncols do
    row[i] = store_value(def, i, row[i], session)
  end
  local gen = w.gen
  if gen then
    gen(row)
  end
  if tb then
    -- BEFORE INSERT sees the row before its INTEGER PRIMARY KEY is given (NEW.id -1).
    local unset = def.rowid and row[def.rowid] == NULL
    if fire(w, tb, row, nil, unset) then
      return
    end
    if unset then
      assign_id(w, row)
    end
  end
  local r, a, b = admit(w, row, nil, w.alg, w.upsert)
  if r == "ok" and w.refired then
    local _
    _, a, b = recheck(w, row, nil)
  end
  local done ---@type table?
  if r == "ok" then
    if w.view_checks then
      -- WITH CHECK OPTION: after the constraints and keys (PostgreSQL's ExecInsert)
      w.view_checks(row)
    end
    local pos = add_row(w, row, a, b)
    -- last_insert_rowid() (OP_Insert's OPFLAG_LASTROWID): set even when the statement
    -- fails later; a table without an INTEGER PRIMARY KEY gives the row's place, one
    -- WITHOUT ROWID none (it keeps the last).
    if not def.without_rowid then
      session.last_rowid = def.rowid and row[def.rowid] or pos
    end
    done = row
  elseif r == "upsert" then
    ---@cast b table
    done = not b.nothing and do_update(w, b, a, row) or nil
  end
  if done then
    w.n = w.n + 1
    if w.ret then
      w.out[#w.out + 1] = w.ret.values(done)
    end
    if r == "ok" and w.ta then
      fire(w, w.ta, row, nil)
    end
  end
end

-- Rows with some of their values converted by casts (distinct.lua assign): convs[place].
local function converted(rows, convs)
  if not next(convs) then
    return rows
  end
  local out = {}
  for k, row in ipairs(rows) do
    local to = {}
    for i, v in ipairs(row) do
      to[i] = distinct.put(convs[i], v)
    end
    out[k] = to
  end
  return out
end

-- The rows of an INSERT: its VALUES or its SELECT, each as many values as targets (n
-- columns when it names none); and the memories of its VALUES rows with a NEXT VALUE FOR,
-- which their DEFAULTs share (planner's next_row).
-- typed: the columns of the targets (distinct.lua assign), when a type is to be looked at.
local function insert_sources(session, s, param, name, ntargets, ncols, typed)
  local function count_error(got)
    if s.columns then
      E.raise("ERROR", "%d values for %d columns", got, ntargets)
    end
    E.raise("ERROR", "table %s has %d columns but %d values were supplied", name, ncols, got)
  end
  if s.default_values then
    return { {} }
  elseif s.rows then
    local cx = planner.context(session, nil, param)
    local sources, memos = {}, nil
    for r, exprs in ipairs(s.rows) do
      if #exprs ~= ntargets then
        count_error(#exprs)
      end
      local vals = {}
      cx.next_row = { memo = {} }
      for i, e in ipairs(exprs) do
        vals[i] = e.kind == "default" and DEFAULT or planner.value(e, cx)
        if typed and typed[i] and e.kind ~= "default" then
          if session.flagging then
            require("flatql.typeflag").store(session, typed[i], overload.type_of(e, cx), e)
          end
          local conv = distinct.assign(session, typed[i], overload.type_of(e, cx))
          vals[i] = distinct.put(conv, vals[i])
        end
      end
      if next(cx.next_row.memo) then
        memos = memos or {}
        memos[vals] = cx.next_row.memo
      end
      sources[r] = vals
    end
    return sources, memos
  end
  local plan = planner.select(session, s.select, param)
  if #plan.names ~= ntargets then
    count_error(#plan.names)
  end
  local convs = {}
  for i, m in ipairs(typed and plan.last or {}) do
    if session.flagging then
      local t = overload.of_column(session, m)
      require("flatql.typeflag").store(session, typed[i], t, s.select)
    end
    convs[i] = distinct.assign(session, typed[i], overload.of_column(session, m))
  end
  return converted(plan.run(), convs)
end

-- An INSERT, UPDATE or DELETE of a view: its INSTEAD OF triggers fire for each row (an
-- INSERT's rows; the rows of the view an UPDATE or a DELETE picks, with UPDATE's new
-- values), NEW and OLD rows of the view's query (trigger.c, insert.c / update.c /
-- delete.c with a view). Without one that fires: "cannot modify v because it is a view".
-- Its changes are 0, as SQLite's; RETURNING gives NEW (OLD for DELETE).
-- fires: these triggers, known already, of a part of a view's write (stage): the rows are picked,
-- and the function given fires them.
function instead_of(session, s, param, schema, vdef, fires)
  if s.portion then
    E.raise("ERROR", "no such period: %s", s.portion.name) -- a view has none
  end
  local k = s.kind
  if k == "insert" and s.upsert then
    E.raise("ERROR", "cannot UPSERT a view") -- upsert.c
  end
  local trigs = trigger.of(session, schema, vdef)
  local cdef = planner.view_def(session, schema, vdef)
  local n = #cdef.columns
  local cids = {}
  for _, a in ipairs(k == "update" and s.set or {}) do
    cids[#cids + 1] = cdef.by_name[a.column:lower()]
  end
  local list = fires
    or select(3, trigger.select(session, trigs, k, cdef, k == "update" and cids or nil))
  if not list then
    -- No INSTEAD OF trigger for it: the view's table written, when the view is
    -- automatically updatable (viewwrite.lua; PostgreSQL's rewriteHandler.c).
    local viewwrite = require("flatql.viewwrite")
    local info = viewwrite.analyze(session, schema, vdef, s.one_table or k == "insert")
    if info and not info.item then
      return M.stage_view(session, s, param, schema, vdef, info)()
    end
    return M.write(session, viewwrite.rewrite(session, s, param, schema, vdef, info), param)
  end
  if s.delta == "final" then
    E.raise("ERROR", "FINAL TABLE of the view %s, which INSTEAD OF triggers write", vdef.name)
  end
  if k == "update" then
    s = with_set(s, set_defaults(s.set, vdef, nil))
  end
  for i, a in ipairs(k == "update" and s.set or {}) do
    if not cdef.by_name[a.column:lower()] then
      E.raise("ERROR", "no such column: %s", a.column)
    end
    cids[i] = cdef.by_name[a.column:lower()]
  end
  local ret, out
  if s.returning then
    local st = { def = cdef, rows = {}, idx = {} }
    ret, out = planner.returning(session, s.returning, cdef, schema, st, param), {}
  end
  local function fired(new, old)
    if not trigger.fire(session, list, new, old, s.alg) and ret then
      out[#out + 1] = ret.values(s.delta ~= "old" and new or old)
    end
  end
  if k == "insert" then
    local targets = {}
    if s.default_values then
      targets = {} -- every column NULL (a view has no defaults)
    elseif s.columns then
      for i, name in ipairs(s.columns) do
        local cid = cdef.by_name[name:lower()]
        if not cid then
          E.raise("ERROR", "table %s has no column named %s", vdef.name, name)
        end
        targets[i] = cid
      end
    else
      for i = 1, n do
        targets[i] = i
      end
    end
    local typed = (distinct.any(session) or session.flagging) and {} or nil
    for i, cid in ipairs(typed and targets or {}) do
      typed[i] = distinct.column(session, cdef.columns[cid])
    end
    for _, vals in ipairs(insert_sources(session, s, param, vdef.name, #targets, n, typed)) do
      local new = {}
      for i = 1, n do
        new[i] = NULL
      end
      for i, cid in ipairs(targets) do
        new[cid] = vals[i] == DEFAULT and NULL or vals[i] -- a view's columns have no default
      end
      fired(new, nil)
    end
    return result(0, ret, out)
  end
  -- UPDATE, DELETE: SELECT the view's columns, then the SET values, FROM [from...,] view
  -- WHERE ... [ORDER BY ... LIMIT ...].
  if s.order_by and not s.limit then
    E.raise("ERROR", "ORDER BY without LIMIT on %s", k:upper())
  end
  local from = {}
  for i, f in ipairs(s.from or {}) do
    from[i] = f
  end
  from[#from + 1] = {
    name = s.table,
    schema = schema,
    alias = s.alias,
    one_table = s.one_table,
    join = s.from and "," or nil,
  }
  local cols = {}
  for i = 1, n do
    cols[i] = { expr = { kind = "colref", src = #from, cid = i } }
  end
  for i, a in ipairs(k == "update" and s.set or {}) do
    cols[n + i] = { expr = a.expr }
  end
  local q = {
    kind = "select",
    columns = cols,
    from = from,
    where = s.where,
    order_by = s.order_by,
    limit = s.limit,
    offset = s.offset,
  }
  local plan = planner.select(session, q, param)
  local convs = {}
  for i, cid in ipairs(k == "update" and distinct.any(session) and cids or {}) do
    local t = overload.of_column(session, plan.last[n + i])
    convs[n + i] = distinct.assign(session, distinct.column(session, cdef.columns[cid]), t)
  end
  local rows = converted(plan.run(), convs)
  local function go()
    for _, r in ipairs(rows) do
      local old = {}
      for i = 1, n do
        old[i] = r[i]
      end
      if k == "update" then
        local new = {}
        for i = 1, n do
          new[i] = old[i]
        end
        for i, cid in ipairs(cids) do
          new[cid] = r[n + i]
        end
        fired(new, old)
      else
        fired(nil, old)
      end
    end
    return result(0, ret, out)
  end
  return fires and go or go()
end

-- The UPDATE triggers of an upsert's DO UPDATE (upsert.c: it is an UPDATE of the row).
local function upsert_triggers(session, trigs, def, clause)
  if clause.sets then
    local cids = {}
    for i, a in ipairs(clause.sets) do
      cids[i] = a.cid
    end
    clause.set_cids = cids
    clause.ub, clause.ua = trigger.select(session, trigs, "update", def, cids)
  end
end

local function begin_upsert(session, trigs, def, clause)
  if clause.sets then
    trigger.begin(session, trigs, "update", def, clause.set_cids)
  end
end

-- The DELETE triggers of the rows a REPLACE deletes: they fire with recursive_triggers
-- (insert.c:2229).
local function replace_triggers(session, w, trigs, def)
  if session.recursive_triggers then
    w.rdb, w.rda = trigger.select(session, trigs, "delete", def, nil, true)
  end
end

local function insert_statement(session, s, param)
  local schema, def, st = session.dbs:find(s.schema, s.table)
  if def.view then
    return instead_of(session, s, param, schema, def)
  end
  updatable(def)
  writable(session, schema, def, st)
  final_table(session, s, st)
  if def.foreign then
    med.writable(session, schema, def, "insert")
    st.med_schema = schema
    if med.outermost(session, st) then
      st.rows, st.origs = {}, {} -- an INSERT reads none of its rows
    end
  end
  local ncols = #def.columns
  local targets = {}
  if s.columns then
    for i, name in ipairs(s.columns) do
      local cid = def.by_name[name:lower()]
      if not cid then
        E.raise("ERROR", "table %s has no column named %s", def.name, name)
      end
      targets[i] = cid
    end
  else
    for i = 1, ncols do
      local c = def.columns[i]
      if not c.generated and not c.hidden then -- insert.c:1110: the others take the values
        targets[#targets + 1] = i
      end
    end
    ncols = #targets
  end
  if s.default_values then
    targets = {}
  end
  local typed = (distinct.any(session) or session.flagging) and {} or nil
  for i, cid in ipairs(typed and targets or {}) do
    typed[i] = def.columns[cid]
  end
  local sources, memos = s.given, nil
  if not sources then
    sources, memos = insert_sources(session, s, param, def.name, #targets, ncols, typed)
  end
  generated_targets(def, targets, s.rows and sources)
  local up = s.upsert and plan_upsert(session, s, def, schema, st, param)
  local ret, out = returning(session, s, def, schema, st, param)
  local w = writer(session, def, st, s.alg, up)
  w.capture = s.capture
  w.targets, w.memos = targets, memos
  w.view_checks = s.view_checks and require("flatql.viewwrite").checker(session, s, def, schema)
  w.skip = identity_targets(def, targets, s.overriding, s.rows and sources)
  w.fk = fkey.plan(session, schema, def, "insert")
  w.gen = computed(session, def, st)
  local trigs = trigger.of(session, schema, def)
  if trigs then
    w.tb, w.ta = trigger.select(session, trigs, "insert", def)
    for _, clause in pairs(up and up.by_index or {}) do
      upsert_triggers(session, trigs, def, clause)
    end
    if up and up.any then
      upsert_triggers(session, trigs, def, up.any)
    end
    replace_triggers(session, w, trigs, def)
    trigger.begin(session, trigs, "insert", def)
    for _, clause in pairs(up and up.by_index or {}) do
      begin_upsert(session, trigs, def, clause)
    end
    if up and up.any then
      begin_upsert(session, trigs, def, up.any)
    end
  end
  return result(each_row(w, sources, insert_values, ret, out), ret, out)
end

-- FOR PORTION OF p FROM x TO y (9075-2 14.9, 14.14): the statement with its WHERE for the rows
-- whose period has a time of the portion, and the portion: { from, to (as written), start, stop (as
-- the columns store them), per, rows (the rows changed, as they were) }. An empty portion (x not
-- before y, or NULL) has no row.
local function portioned(session, s, def, param)
  local p = s.portion
  local per = def.periods and def.periods[p.name:lower()]
  if not per then
    E.raise("ERROR", "no such period: %s", p.name)
  elseif per.system then
    E.raise("ERROR", "FOR PORTION OF cannot take the period SYSTEM_TIME")
  elseif s.delta then
    E.raise("ERROR", "FOR PORTION OF may not be in a data change delta table") -- 7.6 SR
  end
  for _, a in ipairs(s.set or {}) do
    local cid = def.by_name[a.column:lower()]
    if cid == per.from or cid == per.to then
      E.raise("ERROR", 'cannot SET column "%s" of the period of FOR PORTION OF', a.column)
    end
  end
  local cx = planner.context(session, nil, param)
  local col = def.columns[per.from]
  local function point(e)
    local v = planner.value(e, cx)
    if v == NULL then
      return NULL, NULL
    end
    local kind = T.typeof(v)
    if type(v) == "string" then
      v = store_value(def, per.from, v, session)
    elseif kind ~= "date" and kind ~= "timestamp" and kind ~= "timestamptz" then
      E.raise("ERROR", "FOR PORTION OF takes dates or timestamps, not type %s", T.type_name(v))
    end
    local cast = { kind = "cast", expr = { kind = "literal", value = v }, type = col.type }
    return v, planner.value(cast, cx)
  end
  local from, start = point(p.from)
  local to, stop = point(p.to)
  local function bound(cid, op, v)
    local name = def.columns[cid].name
    local c = { kind = "column", table = s.alias or s.table, schema = nil, name = name }
    return { kind = "binary", op = op, left = c, right = { kind = "literal", value = v } }
  end
  local where
  if from == NULL or to == NULL or T.compare(from, to) >= 0 then
    where = { kind = "literal", value = 0 }
  else
    local lo, hi = bound(per.to, ">", from), bound(per.from, "<", to)
    where = { kind = "binary", op = "AND", left = lo, right = hi }
  end
  if s.where then
    where = { kind = "binary", op = "AND", left = s.where, right = where }
  end
  return setmetatable({ where = where }, { __index = s }),
    { from = from, to = to, start = start, stop = stop, per = per, rows = {} }
end

-- What the portion of a statement leaves of each row it changed (15.7 GR 8, 15.13 GR 10): inserted,
-- each by an INSERT, before the portion and after it. Identity and generated columns are made anew.
local function leave(session, schema, def, portion, param)
  local per, cids, names = portion.per, {}, {}
  for cid, c in ipairs(def.columns) do
    if not (c.generated or c.identity or c.system or c.hidden) then
      cids[#cids + 1], names[#names + 1] = cid, c.name
    end
  end
  local function put(row, at, v)
    local vals = {}
    for i, cid in ipairs(cids) do
      if cid == at then
        vals[i] = v
      else
        vals[i] = row[cid]
      end
    end
    local s = { kind = "insert", schema = schema, table = def.name, columns = names }
    s.given = { vals }
    trigger.statement(session, insert_statement, session, s, param)
  end
  for _, row in ipairs(portion.rows) do
    local s, e = row[per.from], row[per.to]
    if T.compare(s, portion.from) < 0 and T.compare(portion.from, e) < 0 then
      put(row, per.to, portion.start)
    end
    if T.compare(s, portion.to) < 0 and T.compare(portion.to, e) < 0 then
      put(row, per.from, portion.stop)
    end
  end
end

-- The rows of a table a WHERE selects: by index when it can, else by scan.
local function selected(session, s, def, st, schema, param)
  local scope = { def = def, schema = schema, alias = s.alias, store = st }
  local cx = planner.context(session, scope, param)
  cx.clause = "where"
  local where = s.where and planner.compile(s.where, cx)
  distinct.condition(s.where, cx, "WHERE")
  local only = planner.lookup(s.where, cx, st, {
    indexed_by = s.indexed_by and planner.indexed_by(st, s.indexed_by),
    not_indexed = s.not_indexed,
  })
  local set
  if only then
    set = {}
    for _, r in ipairs(only) do
      set[r] = true
    end
  end
  return cx,
    function(row)
      if set and not set[row] then
        return false
      end
      return not where or truth(where.f(row)) == true
    end
end

-- UPDATE ... FROM, and the ORDER BY / LIMIT of an UPDATE or a DELETE, as SQLite runs them
-- (update.c updateFromSelect, delete.c sqlite3LimitWhere): a SELECT picks the rows to
-- change, SELECT pos, set... FROM from..., t WHERE ... [GROUP BY pos] [ORDER BY ...]
-- [LIMIT ...], where pos is a row's rowid (its INTEGER PRIMARY KEY, else its position in
-- the table: a column of the target that no name reaches) and set... the SET values with
-- FROM (computed over the join). FROM's
-- tables are joined first, the target after them (parse.y:1025 makes a FROM of several
-- tables a subquery: its RIGHT JOIN does not reach the target). A row
-- the join gives twice takes its last (SQLite's temporary table keeps a rowid's last
-- write; which one is arbitrary in SQLite); with LIMIT, GROUP BY pos makes one of each
-- (that query's bare columns). Gives the rows in the table's order and, with FROM, a map
-- from each to its SELECT row.
local function picked_plan(session, s, def, st, schema, param)
  if s.order_by and not s.limit then
    E.raise("ERROR", "ORDER BY without LIMIT on %s", s.kind:upper())
  end
  local n = #def.columns
  local columns = {}
  for i, c in ipairs(def.columns) do
    columns[i] = c
  end
  columns[n + 1] = { name = "" }
  local tdef = setmetatable({ columns = columns }, { __index = def })
  local rowid = def.rowid
  local rows = {}
  for i, r in ipairs(st.rows) do
    local c = {}
    for k = 1, n do
      c[k] = r[k]
    end
    c[n + 1] = rowid and r[rowid] or i
    rows[i] = c
  end
  local from = {}
  for i, f in ipairs(s.from or {}) do
    from[i] = f
  end
  from[#from + 1] = {
    given = { def = tdef, store = { idx = {}, rows = rows }, schema = schema },
    name = def.name,
    alias = s.alias,
    join = s.from and "," or nil,
  }
  if s.indexed_by then
    planner.indexed_by(st, s.indexed_by) -- no such index
  end
  local pos = { kind = "colref", src = #from, cid = n + 1 }
  local cols = { { expr = pos } }
  for i, a in ipairs(s.from and s.set or {}) do
    -- (a column's DEFAULT is computed for each row it is written in: update_statement)
    local default = a.expr.kind == "column_default"
    cols[i + 1] = { expr = default and { kind = "literal", value = NULL } or a.expr }
  end
  local q = {
    kind = "select",
    columns = cols,
    from = from,
    where = s.where,
    group_by = s.from and s.limit and { pos } or nil,
    order_by = s.order_by,
    limit = s.limit,
    offset = s.offset,
  }
  local plan = planner.select(session, q, param)
  local convs = {}
  local looked = distinct.any(session) or session.flagging
  for i, a in ipairs(looked and s.from and s.set or {}) do
    local col = def.columns[def.by_name[a.column:lower()]]
    if session.flagging then
      local t = overload.of_column(session, plan.last[i + 1])
      require("flatql.typeflag").store(session, col, t, a.expr)
    end
    convs[i + 1] = distinct.assign(session, col, overload.of_column(session, plan.last[i + 1]))
  end
  for _, o in ipairs(not s.from and s.order_by or {}) do
    -- Not an aggregate query: the ORDER BY's aggregate has no value (expr.c:5454).
    local agg = planner.has_agg(o.expr, session.realm)
    if agg then
      E.raise("ERROR", "misuse of aggregate: %s()", agg.name)
    end
  end
  -- select.c:7832 (SF_UFSrcCheck): the target may not be in FROM again under its name.
  for _, f in ipairs(s.from or {}) do
    if
      not f.select
      and not f.args
      and (f.alias or ""):lower() == (s.alias or ""):lower()
      and not (not f.schema and planner.find_cte(session, f.name))
      and session.dbs:exists(f.schema or session.dbs.current, f.name)
      and select(2, session.dbs:find(f.schema, f.name)) == def
    then
      E.raise("ERROR", "target object/alias may not appear in FROM clause: %s", s.alias or def.name)
    end
  end
  return plan, convs
end

local function picked(session, s, def, st, schema, param)
  local plan, convs = picked_plan(session, s, def, st, schema, param)
  local rowid = def.rowid
  local by_pos = {}
  for _, r in ipairs(converted(plan.run(), convs)) do
    by_pos[r[1]] = r
  end
  local olds, vals = {}, s.from and {} or nil
  for i, row in ipairs(st.rows) do
    local r = by_pos[rowid and row[rowid] or i]
    if r then
      olds[#olds + 1] = row
      if vals then
        vals[row] = r
      end
    end
  end
  return olds, vals
end

-- An UPDATE's row changed by its SET (w.sets), each reading the row as it was; with FROM,
-- the values picked computed (w.vals), but for a DEFAULT.
local function update_values(w, old)
  if w.gone and w.gone[old] then
    return
  end
  local def, session, sets = w.def, w.session, w.sets
  local first = old -- the row as the statement picked it
  if w.moving then
    old = trigger.current(session, old) -- as a trigger of an earlier row left it
    if not old then
      return
    end
  end
  local new = {}
  for i = 1, #old do
    new[i] = old[i]
  end
  local v = w.vals and w.vals[first]
  if w.set_row then
    w.set_row.memo = {}
  end
  for i, a in ipairs(sets) do
    if v and not a.default then
      new[a.cid] = v[i + 1]
    else
      new[a.cid] = a.x.f(old)
    end
  end
  for _, a in ipairs(sets) do
    new[a.cid] = store_value(def, a.cid, new[a.cid], session)
  end
  local portion = w.portion
  if portion then -- the row is cut to it
    local per = portion.per
    if T.compare(new[per.from], portion.from) <= 0 then
      new[per.from] = portion.start
    end
    if T.compare(new[per.to], portion.to) >= 0 then
      new[per.to] = portion.stop
    end
  end
  if w.gen then
    w.gen(new)
  end
  local row_now = old
  if w.tb then
    if fire(w, w.tb, new, old) then
      return
    end
    row_now = trigger.current(session, old)
    if not row_now then
      return -- a trigger deleted it (update.c: OP_NotExists)
    elseif row_now ~= old then
      new = reloaded(w, row_now, new, w.set_cids)
    end
  end
  if update_row(w, row_now, new, w.alg) then
    if portion then
      portion.rows[#portion.rows + 1] = row_now
    end
    if w.view_checks then
      w.view_checks(new) -- WITH CHECK OPTION (ExecUpdate: after the constraints)
    end
    changed(w, new, row_now)
    if w.ta then
      fire(w, w.ta, new, old)
    end
  end
end

-- The rows a statement of flatql_fdw's handler changes (s.only, rows its scan gave), as they
-- are now: the row the store has for it since it was read with its CST (storage
-- materialize), a row a trigger changed since its new one; one it deleted is gone.
local function only(session, st, rows)
  local out = {}
  for _, r in ipairs(rows) do
    local now = trigger.current(session, st.was and st.was[r] or r)
    if now then
      out[#out + 1] = now
    end
  end
  return out
end

-- The rows an UPDATE or a DELETE on a supertable without ONLY writes, its subtables' too (fam:
-- subtable.lua): picked of them all by run, which is the statement itself, then each table's
-- written, as what it shows of the supertable's columns said.
local function write_family(session, s, param, schema, def, st, fam, run)
  for _, m in ipairs(fam.members) do
    writable(session, m.schema, m.def, m.st)
  end
  local found = s.picked or s.only and { rows = s.only }
  if not found then
    found = {}
    local first = {}
    for k, v in pairs(s) do
      first[k] = v
    end
    first.staging, first.returning = found, nil
    run(session, first, param)
  end
  local top = { n = 0, before = 0 } -- the rows changed before a FAIL (M.run), of all tables
  if not session.trig_depth then
    session.top_writer, session.trig_depth = top, 0 -- (0: rows are found again as they moved)
  end
  local subtable = require("flatql.subtable")
  local ret, out = returning(session, s, def, schema, st, param)
  local n = 0
  for _, m in ipairs(fam.members) do -- the triggers FOR EACH STATEMENT of each, rows or none
    local cids = s.set and {} or nil
    for i, a in ipairs(s.set or {}) do
      cids[i] = m.def.by_name[a.column:lower()]
    end
    trigger.begin(session, trigger.of(session, schema, m.def), s.kind, m.def, cids)
  end
  for _, x in ipairs(subtable.split(fam, found)) do
    local one = {}
    for k, v in pairs(s) do
      one[k] = v
    end
    one.schema, one.table, one.member, one.shown = schema, x.m.def.name, x.m, def
    one.where, one.from, one.limit, one.order_by, one.returning = nil, nil, nil, nil, nil
    one.indexed_by, one.not_indexed = nil, nil
    one.picked, one.only = x.vals and x or nil, not x.vals and x.rows or nil
    one.gives = ret and { ret = subtable.returning(ret, x.m), out = out }
    one.top, top.before = top, n
    n = n + run(session, one, param).changes
  end
  return result(n, ret, out)
end

-- The family a statement on a table is of, nil when it is on the table alone.
local function family_of(session, s, schema, def, st)
  if not def.of_type or def.view or s.one_table or s.member then
    return nil
  end
  return require("flatql.subtable").family(session, schema, def, st)
end

local function update_statement(session, s, param)
  local schema, def, st = session.dbs:find(s.schema, s.table)
  if def.view then
    return instead_of(session, s, param, schema, def)
  end
  updatable(def)
  local fam = family_of(session, s, schema, def, st)
  if fam and not s.staging then
    return write_family(session, s, param, schema, def, st, fam, update_statement)
  elseif fam then
    def, st = fam.def, fam.store
  end
  writable(session, schema, def, st)
  final_table(session, s, st)
  if def.foreign then
    med.writable(session, schema, def, "update")
    st.med_schema = schema
    if med.outermost(session, st) then
      med.fill(session, schema, def, st) -- else a trigger's: the rows the outer one writes
    end
  end
  local portion
  if s.portion then
    s, portion = portioned(session, s, def, param)
  end
  s = with_set(s, set_defaults(s.set, def, st))
  local sets = {}
  for i, a in ipairs(s.set) do
    local cid = def.by_name[a.column:lower()]
    if not cid then
      E.raise("ERROR", "no such column: %s", a.column)
    elseif def.columns[cid].generated then
      E.raise("ERROR", 'cannot UPDATE generated column "%s"', def.columns[cid].name)
    end
    identity_update(def.columns[cid], a)
    sets[i] = { cid = cid }
  end
  -- The rows to change found first (a REPLACE may delete some of them on the way).
  local olds, vals = {}, nil
  local cx
  if s.picked then
    olds, vals = s.picked.rows, s.picked.vals -- (staged)
  elseif s.from or s.limit or s.order_by then
    olds, vals = picked(session, s, def, st, schema, param)
    cx =
      planner.context(session, { def = def, schema = schema, alias = s.alias, store = st }, param)
  else
    local match
    cx, match = selected(session, s, def, st, schema, param)
    if s.only then
      olds = only(session, st, s.only)
    else
      for _, row in ipairs(st.rows) do
        if match(row) then
          olds[#olds + 1] = row
        end
      end
    end
  end
  for i, a in ipairs(cx and s.set or {}) do
    cx.clause = "set"
    sets[i].default = a.expr.kind == "column_default"
    if not s.from or sets[i].default then
      sets[i].x = set_value(session, def, sets[i].cid, a.expr, cx)
    end
  end
  if s.staging then
    local now, given = {}, vals or {}
    for _, row in ipairs(olds) do
      local v = { false }
      if cx.next_row then
        cx.next_row.memo = {}
      end
      for i, a in ipairs(sets) do
        if a.x then
          v[i + 1] = a.x.f(row)
        else
          v[i + 1] = given[row][i + 1]
        end
      end
      now[row] = v
    end
    s.staging.rows, s.staging.vals = olds, now
    return { changes = 0 }
  end
  local ret, out = returning(session, s, def, schema, st, param)
  local w = writer(session, def, st, s.alg)
  w.sets, w.vals, w.updating, w.top = sets, vals, true, s.top
  w.gives_old = s.delta == "old"
  w.set_row = cx and cx.next_row or nil
  w.capture = s.capture
  w.view_checks = s.view_checks and require("flatql.viewwrite").checker(session, s, def, schema)
  w.gen = computed(session, def, st)
  local cids = {}
  for i, a in ipairs(sets) do
    cids[i] = a.cid
  end
  w.portion = portion
  if portion then
    cids[#cids + 1], cids[#cids + 2] = portion.per.from, portion.per.to
  end
  w.fk = fkey.plan(session, schema, def, "update", cids)
  if w.fk then
    w.fk.portion = portion
  end
  local trigs = trigger.of(session, schema, def)
  w.moving = trigs ~= nil or fkey.acts(w.fk) or s.picked ~= nil
  if trigs then
    w.set_cids = cids
    w.tb, w.ta = trigger.select(session, trigs, "update", def, cids)
    replace_triggers(session, w, trigs, def)
    trigger.begin(session, trigs, "update", def, cids)
  end
  local n = each_row(w, olds, update_values, ret, out)
  if portion then
    leave(session, schema, def, portion, param)
  end
  return result(n, ret, out)
end

-- A DELETE's rows deleted one at a time, firing its triggers (delete.c
-- sqlite3GenerateRowDelete): BEFORE, the row out (unless a trigger deleted it), AFTER.
-- The rows of a DELETE that fires triggers or has foreign keys, one at a time (delete.c).
-- Without triggers on the table or RETURNING's subqueries (lazy: nothing reads the table
-- between two rows but the foreign keys' actions, which fkey.children and the settling
-- points of databases.mark_dead see to), a row leaves st.rows when the statement ends;
-- else at once, where the table's triggers may find it gone or moved.
-- gone: a list the rows deleted are put in.
local function delete_loop(session, def, st, removed, before, after, ret, out, fk, lazy, gone)
  if def.autoincrement then
    fold_seq(st) -- before its largest id may go
  end
  local w = writer(session, def, st, nil)
  w.fk = fk
  local n, hint = 0, 1
  local pending = session.pending
  if not lazy then
    databases.settle_all(session, pending)
  end
  for _, row in ipairs(removed) do
    local cur = trigger.current(session, row)
    if lazy and cur == row and not (st.dead and st.dead[row]) then
      pinned(w)
      if def.sysperiod then
        sysversion.keep(session, def, st, row)
      end
      if fk then
        fkey.removing(fk, row)
      end
      databases.remove_keys(st, row)
      databases.mark_dead(pending, st, row)
      local saved_max = st.maxid
      st.maxid = nil
      session.dbs:touch(st)
      trigger.moved(session, row, nil)
      session.journal:push(function()
        databases.add_keys(st, row)
        st.maxid = saved_max
      end)
      n = n + 1
      if gone then
        gone[#gone + 1] = row
      end
      if ret then
        out[#out + 1] = ret.values(row)
      end
      if fk then
        fkey.actions(fk, row, nil)
      end
      cur = nil -- done: not found again below
    elseif cur and st.dead then
      databases.settle(session, st) -- a row an action changed: found by its place
    end
    if cur and before then
      if fire(w, before, nil, cur) then
        cur = nil
      else
        cur = trigger.current(session, cur)
      end
    end
    local rows = st.rows
    local pos
    if cur then
      -- Where it is: after the row deleted before it, unless a trigger moved the rows.
      for i = hint, #rows do
        if rows[i] == cur then
          pos = i
          break
        end
      end
      for i = 1, pos and 0 or #rows do
        if rows[i] == cur then
          pos = i
          break
        end
      end
    end
    if pos then
      ---@cast cur table
      pinned(w)
      if st.foreign then
        med.write(session, st.med_schema, def, st, "delete", cur, nil)
      end
      if fk then
        fkey.removing(fk, cur)
      end
      if def.sysperiod then
        sysversion.keep(session, def, st, cur)
      end
      hint = pos
      table.remove(rows, pos)
      databases.remove_keys(st, cur)
      local saved_max = st.maxid
      st.maxid = nil
      session.dbs:touch(st)
      trigger.moved(session, cur, nil)
      session.journal:push(function()
        table.insert(st.rows, pos, cur)
        databases.add_keys(st, cur)
        st.maxid = saved_max
      end)
      n = n + 1
      if gone then
        gone[#gone + 1] = cur
      end
      if ret then
        out[#out + 1] = ret.values(cur)
      end
      if fk then
        fkey.actions(fk, cur, nil)
      end
      if after then
        fire(w, after, nil, cur)
      end
    end
  end
  return result(n, ret, out)
end

local function delete_rows(session, def, st, removed, before, after, ret, out, fk, gone)
  storage.guard_delete(st, removed)
  local lazy = not before and not after and not (ret and ret.per_row) and not st.foreign
  if not lazy or session.pending then
    return delete_loop(session, def, st, removed, before, after, ret, out, fk, lazy, gone)
  end
  -- The first such DELETE of the statement: the one whose end settles them all.
  local pending = {}
  session.pending = pending
  local ok, a = pcall(function()
    return delete_loop(session, def, st, removed, before, after, ret, out, fk, true, gone)
  end)
  session.pending = nil
  if not ok then
    databases.forget_dead(pending)
    error(a, 0)
  end
  databases.settle_all(session, pending)
  return a
end

-- A foreign key's action on its child rows (fkey.actions): deleted (vals nil), or their
-- key's columns set to vals (a function: a row's; fkey.DEFAULT: the column's DEFAULT;
-- marks: what the statement did to MATCH PARTIAL keys, partial.lua), written as a DELETE or
-- an UPDATE OR ABORT of the child table writes them, its triggers firing.
fkey.apply = function(session, l, rows, vals, marks)
  local schema, def = l.schema, l.cdef
  local _, _, st = session.dbs:find(schema, def.name)
  if st.lazy then
    -- Read for values only until now: written, it has other rows (storage.materialize).
    writable(session, schema, def, st)
    local now = {}
    for i, r in ipairs(rows) do
      now[i] = st.was[r]
    end
    rows = now
  end
  local trigs = trigger.of(session, schema, def)
  if not vals then
    local before, after = trigger.select(session, trigs, "delete", def)
    trigger.begin(session, trigs, "delete", def)
    local fk = fkey.plan(session, schema, def, "delete")
    fkey.share(fk, marks)
    counted(session, delete_rows(session, def, st, rows, before, after, nil, nil, fk).changes)
    return
  end
  databases.settle_all(session, session.pending) -- the UPDATE finds rows by their place
  local w = writer(session, def, st, "abort")
  local sets, cids = {}, {} ---@type table, integer[]
  for j, cid in ipairs(l.ccids) do
    sets[j], cids[j] = { cid = cid }, cid
  end
  local function values(new)
    local v = { false } ---@type any[]
    for j, cid in ipairs(cids) do
      local x = new[j]
      if x == fkey.DEFAULT then
        x = default_of(session, def, cid, st)
      end
      v[j + 1] = x
    end
    return v
  end
  local per = {}
  local each = type(vals) == "function"
  local v = not each and values(vals)
  for _, r in ipairs(rows) do
    per[r] = v or values(vals(r))
  end
  w.sets, w.vals, w.updating, w.moving = sets, per, true, true
  w.gen = computed(session, def, st)
  w.fk = fkey.plan(session, schema, def, "update", cids)
  fkey.share(w.fk, marks)
  if trigs then
    w.set_cids = cids
    w.tb, w.ta = trigger.select(session, trigs, "update", def, cids)
    replace_triggers(session, w, trigs, def)
    trigger.begin(session, trigs, "update", def, cids)
  end
  counted(session, each_row(w, rows, update_values, nil, nil))
end

-- EXPLAIN QUERY PLAN of an UPDATE or a DELETE: how its WHERE reads the table (selected,
-- or picked's SELECT), then its SET's subqueries; nothing written.
local function explain_write(session, s, param)
  local schema, def, st = session.dbs:find(s.schema, s.table)
  if s.portion then
    s = portioned(session, s, def, param)
  end
  local fam = family_of(session, s, schema, def, st)
  if fam then
    def, st = fam.def, fam.store
  end
  if def.view then
    eqp.add(session, "SCAN " .. (s.alias or def.name), s, "scan")
    return
  end
  local cx
  if s.from or s.limit or s.order_by then
    picked_plan(session, s, def, st, schema, param)
    cx =
      planner.context(session, { def = def, schema = schema, alias = s.alias, store = st }, param)
  else
    local line = eqp.add(session, "", s, "scan") --[[@as table]]
    cx =
      planner.context(session, { def = def, schema = schema, alias = s.alias, store = st }, param)
    cx.clause = "where"
    if s.where then
      planner.compile(s.where, cx)
    end
    local _, _, desc = planner.access_plan(s.where, cx, st, {
      indexed_by = s.indexed_by and planner.indexed_by(st, s.indexed_by),
      not_indexed = s.not_indexed,
    })
    line.detail = planner.access_detail(s.alias or def.name, def, desc)
  end
  if s.set and not s.from then
    cx.clause = "set"
    for _, a in ipairs(s.set) do
      planner.compile(a.expr, cx)
    end
  end
end

-- EXPLAIN QUERY PLAN statement: the lines its planning notes (eqp.lua), the statement not
-- run. An INSERT's are its SELECT's; a statement planned no other way has none.
local function run_explain(session, s, param)
  local function plan(st)
    local k = st.kind
    if k == "select" or k == "insert" then
      st = require("flatql.delta").prepare(session, st, param, function(c)
        plan(c)
        return { changes = 0 }
      end) or st
    end
    if k == "select" then
      planner.select(session, st, param)
    elseif k == "insert" then
      if st.select then
        planner.select(session, st.select, param)
      end
    elseif k == "update" or k == "delete" then
      explain_write(session, st, param)
    elseif k == "merge" then
      merge_statement(session, st, param, true)
    end
  end
  local st = s.stmt
  local q = eqp.new()
  session.eqp = q
  local ok, err = pcall(function()
    if st.ctes and st.kind ~= "select" then
      return planner.with_ctes(session, st.ctes, nil, plan, st)
    end
    return plan(st)
  end)
  session.eqp = nil
  if not ok then
    error(err, 0)
  end
  return eqp.result(q)
end

local function delete_statement(session, s, param)
  local schema, def, st = session.dbs:find(s.schema, s.table)
  if def.view then
    return instead_of(session, s, param, schema, def)
  end
  updatable(def)
  local fam = family_of(session, s, schema, def, st)
  if fam and not s.staging then
    return write_family(session, s, param, schema, def, st, fam, delete_statement)
  elseif fam then
    def, st = fam.def, fam.store
  end
  writable(session, schema, def, st)
  final_table(session, s, st)
  if def.foreign then
    med.writable(session, schema, def, "delete")
    st.med_schema = schema
    if med.outermost(session, st) then
      med.fill(session, schema, def, st) -- else a trigger's: the rows the outer one writes
    end
  end
  local portion
  if s.portion then
    s, portion = portioned(session, s, def, param)
  end
  local match, removed
  if s.only then
    -- flatql_fdw's: the rows themselves, without a pass over the table (one statement a
    -- row: a pass each would make a DELETE of n rows cost n²).
    removed = only(session, st, s.only)
    local set = {}
    for _, row in ipairs(removed) do
      set[row] = true
    end
    match = function(row)
      return set[row] == true
    end
  elseif s.limit or s.order_by then
    local set = {}
    for _, row in ipairs((picked(session, s, def, st, schema, param))) do
      set[row] = true
    end
    match = function(row)
      return set[row] == true
    end
  else
    match = select(2, selected(session, s, def, st, schema, param))
  end
  if def.autoincrement then
    fold_seq(st) -- before its largest id may go
  end
  local ret, out = returning(session, s, def, schema, st, param)
  local old, kept = st.rows, nil
  local function partition()
    kept, removed = {}, {}
    for _, row in ipairs(old) do
      if match(row) then
        removed[#removed + 1] = row
      else
        kept[#kept + 1] = row
      end
    end
  end
  if not removed then
    partition()
  end
  if s.staging then
    s.staging.rows = removed
    return { changes = 0 }
  end
  local trigs = trigger.of(session, schema, def)
  local before, after = trigger.select(session, trigs, "delete", def)
  local began = trigger.begin(session, trigs, "delete", def)
  if #removed == 0 then
    return result(0, ret, out)
  end
  local fk = fkey.plan(session, schema, def, "delete")
  if portion then
    if fk then
      fk.portion = portion
    end
    local res = delete_rows(session, def, st, removed, before, after, ret, out, fk, portion.rows)
    leave(session, schema, def, portion, param)
    return res
  elseif before or after or fk or st.foreign or began or def.sysperiod then
    return delete_rows(session, def, st, removed, before, after, ret, out, fk)
  end
  pinned({ session = session, st = st }) -- a DELETE without triggers
  storage.guard_delete(st, removed)
  if session.trig_depth then
    for _, row in ipairs(removed) do
      trigger.moved(session, row, nil)
    end
  end
  -- flatql_fdw's DELETE of one row: out of the list in place (as delete_rows takes rows
  -- out: a statement's rows are a list of its own, never the store's).
  local pos
  if s.only and #removed == 1 and not ret then
    for i, r in ipairs(old) do
      if r == removed[1] then
        pos = i
        break
      end
    end
  end
  if pos then
    local row, saved = removed[1], st.maxid
    session.dbs:touch(st)
    table.remove(old, pos)
    databases.remove_keys(st, row)
    st.maxid, st.posof = nil, nil
    session.journal:push(function()
      table.insert(st.rows, pos, row)
      st.maxid = saved
      databases.add_keys(st, row)
    end)
    return result(1, ret, out)
  end
  if not kept then
    partition() -- in the table's order
  end
  local saved_max, done = st.maxid, 0
  session.dbs:touch(st)
  session.journal:push(function()
    st.rows, st.maxid = old, saved_max
    for k = 1, done do
      databases.add_keys(st, removed[k])
    end
  end)
  if ret and ret.per_row then
    -- A subquery of RETURNING sees the table as each row's delete leaves it: the rows go
    -- one at a time (as SQLite deletes them).
    local left = old
    for k, row in ipairs(removed) do
      databases.remove_keys(st, row)
      done = k
      local rest = {}
      for _, r in ipairs(left) do
        if r ~= row then
          rest[#rest + 1] = r
        end
      end
      left = rest
      st.rows, st.maxid = rest, nil
      out[#out + 1] = ret.values(row)
    end
    return result(#removed, ret, out)
  end
  for k, row in ipairs(removed) do
    databases.remove_keys(st, row)
    done = k
  end
  st.rows, st.maxid = kept, nil
  if ret then
    for _, row in ipairs(removed) do
      out[#out + 1] = ret.values(row)
    end
  end
  return result(#removed, ret, out)
end

local create_schema, drop_triggers_of
-- A statement writing a foreign table, counted while it runs (med.statement): a trigger's
-- statement on the same table writes the rows the outer one read.
local function writing(f)
  return function(session, s, param)
    local _, def, st = session.dbs:find(s.schema, s.table)
    if def.foreign then
      return med.statement(session, st, f, session, s, param)
    end
    return f(session, s, param)
  end
end
local function framed(f) -- with its frame of rows for the standard's AFTER triggers
  return function(session, s, param)
    return trigger.statement(session, f, session, s, param)
  end
end
local run_insert = writing(framed(insert_statement))
local run_update = writing(framed(update_statement))
local run_delete = writing(framed(delete_statement))
local run_merge

local run_create_index, run_drop_index, run_reindex, system_target

-- TRUNCATE (PostgreSQL's ExecuteTruncate, tablecmds.c): every row of each table out at
-- once, no DELETE trigger fired. A table another one's foreign key names must be truncated
-- with it, or CASCADE adds it (heap.c heap_truncate_check_FKs); with foreign keys off,
-- nothing is checked. An AUTOINCREMENT table goes on from its largest id, or from 1 with
-- RESTART IDENTITY. Undone by ROLLBACK; changes() as it was.
local function truncate_statement(session, s)
  local dbs, subtable = session.dbs, require("flatql.subtable")
  local list, seen = {}, {} -- seen: by database and name (a def may be read again)
  local function key(schema, name)
    return schema .. "." .. name:lower()
  end
  local function add(schema, def, st, alone)
    if seen[key(schema, def.name)] then
      return
    end
    if def.system then
      E.raise("ERROR", 'permission denied: "%s" is a system catalog', def.name)
    elseif def.view or def.matview then
      E.raise("ERROR", '"%s" is not a table', def.name)
    elseif def.foreign then
      E.raise("ERROR", 'cannot truncate foreign table "%s"', def.name)
    elseif def.sysperiod and def.sysperiod.mark then -- 14.10 SR 3
      E.raise("ERROR", 'cannot truncate system-versioned table "%s"', def.name)
    end
    writable(session, schema, def, st)
    seen[key(schema, def.name)] = true
    list[#list + 1] = { schema = schema, def = def, st = st }
    local d, sc = dbs:unit_of(schema)
    for _, r in ipairs(def.of_type and not alone and subtable.proper(d.catalog, sc, def.name) or {}) do
      local _, sdef, sst = dbs:find(schema, r[2])
      add(schema, sdef, sst, true)
    end
  end
  for _, t in ipairs(s.tables) do
    local schema, def, st = dbs:find(t.schema, t.name)
    add(schema, def, st, t.one_table)
  end
  local k = 1
  while k <= #list do
    local x = list[k]
    for _, cdef in ipairs(fkey.referencing(session, x.schema, x.def)) do
      if not seen[key(x.schema, cdef.name)] then
        if not s.cascade then
          E.raise("ERROR", "cannot truncate a table referenced in a foreign key constraint")
        end
        require("flatql.declare").notify(
          session,
          "notice",
          'truncate cascades to table "%s"',
          cdef.name
        )
        add(dbs:find(x.schema, cdef.name))
      end
    end
    k = k + 1
  end
  -- The foreign key violations its rows were counted for go with them (a deferred key's
  -- too): the child side of fkey.removing, before any table is emptied. The parent side
  -- needs nothing: every table that names one of them goes too.
  for _, x in ipairs(list) do
    local fp = fkey.plan(session, x.schema, x.def, "delete", nil, true)
    if fp and fp.child[1] then
      local child = { session = session, child = fp.child, parent = {} }
      for _, row in ipairs(x.st.rows) do
        fkey.removing(child, row)
      end
    end
  end
  for _, x in ipairs(list) do
    local st = x.st
    if st.pinned then
      E.raise("CONSTRAINT", "constraint failed")
    end
    local old, saved_max, saved_seq = st.rows, st.maxid, st.seq
    if s.restart then
      -- Its identity and serial columns' sequences (ExecuteTruncateGuts: ResetSequence).
      local d, sc = dbs:unit_of(x.schema)
      require("flatql.sequence").restart_owned(session, d, sc, x.def.name)
    end
    if x.def.autoincrement then
      fold_seq(st)
      st.seq = not s.restart and math.max(st.seq or 0, maxid(st)) or nil
      if s.restart then
        session.journal:push(dbs:autoinc_reset(x.schema, x.def.name))
        st.seq_disk = nil -- the file's goes at the commit (ROLLBACK: written again)
      end
    end
    dbs:touch(st)
    for _, row in ipairs(old) do
      databases.remove_keys(st, row)
    end
    st.rows, st.maxid, st.posof = {}, nil, nil
    session.journal:push(function()
      st.rows, st.maxid, st.seq = old, saved_max, saved_seq
      for _, row in ipairs(old) do
        databases.add_keys(st, row)
      end
    end)
  end
  return { changes = 0 }
end

-- MERGE (PostgreSQL's, 20devel: parse_merge.c transformMergeStmt, nodeModifyTable.c
-- ExecMerge). Its source's rows are read first, then joined with the target's rows as they
-- were: the places of a target row and a source row in each pair (an inner join; LEFT with
-- NOT MATCHED BY SOURCE clauses, RIGHT with NOT MATCHED ones, FULL with both). A pair's
-- first WHEN clause of its kind whose condition holds acts, through INSERT's, UPDATE's and
-- DELETE's own paths (constraints, triggers, foreign keys, RETURNING); its conditions and
-- values read the pair as joined. explain: planned only (EXPLAIN QUERY PLAN).

function merge_statement(session, s, param, explain)
  local schema, def, st = session.dbs:find(s.schema, s.table)
  if def.view or def.foreign or def.matview or system_target(session, s) then
    E.raise("ERROR", 'cannot execute MERGE on relation "%s"', def.name)
  end
  local terminal, has = {}, {}
  for _, c in ipairs(s.clauses) do
    if terminal[c.match] then
      E.raise("ERROR", "unreachable WHEN clause specified after unconditional WHEN clause")
    elseif not c.cond then
      terminal[c.match] = true
    end
    has[c.match] = true
  end
  updatable(def)
  if not explain then
    writable(session, schema, def, st)
    final_table(session, s, st)
  end
  -- The source: SELECT * of it, read before anything is written.
  local src = s.source
  local item = {
    schema = src.schema,
    name = src.name,
    select = src.select,
    args = src.args,
    alias = src.alias,
    columns = src.columns,
    system_time = src.system_time,
    match = src.match,
    ntok = src.ntok,
    stok = src.stok,
  }
  local sq = { kind = "select", columns = { { star = true } }, from = { item } }
  local splan = planner.select(session, sq, param)
  local salias = src.alias or src.name
  local tname = s.alias or def.name
  if salias and salias:lower() == tname:lower() then
    E.raise("ERROR", 'name "%s" specified more than once', tname)
  end
  local sdef = planner.subquery_def(splan, salias, 1)
  local srows = explain and {} or splan.run()
  -- The pairs: each side's rows with their place, a last column without a name.
  local n, ns = #def.columns, #sdef.columns
  local function placed(d, rows, m)
    local cols = {}
    for i, c in ipairs(d.columns) do
      cols[i] = c
    end
    cols[m + 1] = { name = "" }
    local out = {}
    for i, r in ipairs(rows) do
      local c = {}
      for k = 1, m do
        c[k] = r[k]
      end
      c[m + 1] = i
      out[i] = c
    end
    return setmetatable({ columns = cols }, { __index = d }), out
  end
  local trs = {}
  for i, r in ipairs(st.rows) do
    trs[i] = r
  end
  local fam = family_of(session, s, schema, def, st)
  if fam then -- (its subtables' rows too, each written in its table: subtable.lua)
    for i = 2, explain and 1 or #fam.members do
      local m = fam.members[i]
      writable(session, m.schema, m.def, m.st)
    end
    trs = fam.rows()
    session.trig_depth = session.trig_depth or 0
  end
  local tdef, trows = placed(def, trs, n)
  local sdef2, srows2 = placed(sdef, srows, ns)
  local jq = {
    kind = "select",
    columns = {
      { expr = { kind = "colref", src = 1, cid = n + 1 } },
      { expr = { kind = "colref", src = 2, cid = ns + 1 } },
    },
    from = {
      {
        given = { def = tdef, store = { idx = {}, rows = trows }, schema = schema, joined = true },
        name = def.name,
        alias = s.alias,
      },
      {
        given = { def = sdef2, store = { idx = {}, rows = srows2 }, joined = true },
        name = sdef.name,
        alias = salias,
        join = has.source and (has.target and "full" or "left")
          or has.target and "right"
          or "inner",
        on = s.on,
      },
    },
  }
  local jplan = planner.select(session, jq, param)
  -- The clauses, compiled over a pair's row: the target's columns, then the source's.
  local cx =
    planner.context(session, { def = def, schema = schema, alias = s.alias, store = st }, param)
  local tscope = cx.scopes[1]
  local sscope = {
    def = sdef,
    alias = salias,
    store = { idx = {}, rows = srows },
    realm = session.realm,
    index = 2,
    offset = n,
  }
  cx.scopes[2] = sscope
  local trigs = trigger.of(session, schema, def)
  local clauses = {}
  local marks = {} -- one statement's, whichever clause writes (fkey.share)
  for k, c in ipairs(s.clauses) do
    tscope.hidden, sscope.hidden = c.match == "target", c.match == "source"
    local cl = { match = c.match, action = c.action }
    cx.clause = "where"
    cl.cond = c.cond and planner.compile(c.cond, cx)
    cx.clause = "set"
    if c.action == "update" then
      local sets, cids = {}, {}
      for i, a in ipairs(set_defaults(c.set, def, st)) do
        local cid = def.by_name[a.column:lower()]
        if not cid then
          E.raise("ERROR", "no such column: %s", a.column)
        elseif def.columns[cid].generated then
          E.raise("ERROR", 'cannot UPDATE generated column "%s"', def.columns[cid].name)
        end
        identity_update(def.columns[cid], a)
        sets[i], cids[i] = { cid = cid, x = set_value(session, def, cid, a.expr, cx) }, cid
      end
      cl.sets, cl.cids = sets, cids
      cl.fk = fkey.plan(session, schema, def, "update", cids)
      cl.moving = trigs ~= nil or fkey.acts(cl.fk)
      if trigs then
        cl.tb, cl.ta = trigger.select(session, trigs, "update", def, cids)
      end
    elseif c.action == "insert" then
      local targets = {}
      if c.columns then
        for i, name in ipairs(c.columns) do
          local cid = def.by_name[name:lower()]
          if not cid then
            E.raise("ERROR", "table %s has no column named %s", def.name, name)
          end
          targets[i] = cid
        end
      elseif not c.default_values then
        for i = 1, n do
          if not (def.columns[i].generated or def.columns[i].hidden) then
            targets[#targets + 1] = i
          end
        end
      end
      local rows = c.values and { c.values }
      generated_targets(def, targets, rows)
      identity_targets(def, targets, nil, rows) -- MERGE's INSERT: no OVERRIDING (yet)
      local vals = {}
      if not c.default_values then
        if #c.values ~= #targets then
          if c.columns then
            E.raise("ERROR", "%d values for %d columns", #c.values, #targets)
          end
          E.raise(
            "ERROR",
            "table %s has %d columns but %d values were supplied",
            def.name,
            #targets,
            #c.values
          )
        end
        for i, e in ipairs(c.values) do
          vals[i] = e.kind == "default"
              and {
                f = function()
                  return DEFAULT
                end,
              }
            or set_value(session, def, targets[i], e, cx)
        end
      end
      cl.targets, cl.vals = targets, vals
      cl.fk = fkey.plan(session, schema, def, "insert")
      if trigs then
        cl.tb, cl.ta = trigger.select(session, trigs, "insert", def)
      end
    elseif c.action == "delete" then
      cl.fk = fkey.plan(session, schema, def, "delete")
      if trigs then
        cl.tb, cl.ta = trigger.select(session, trigs, "delete", def)
      end
    end
    fkey.share(cl.fk, marks)
    clauses[k] = cl
  end
  tscope.hidden, sscope.hidden = nil, nil
  -- RETURNING: the row written (deleted) and the pair's source row, merge_action().
  local state = { action = NULL }
  local ret, out, both
  if s.delta then -- the target's columns, of the old rows or the new
    ret, out = planner.returning(session, s.returning, def, schema, st, param), {}
  elseif s.returning then
    cx.merge_state = state
    local r = planner.returning_in(cx, s.returning)
    out = {}
    ret = {
      names = r.names,
      per_row = r.per_row,
      values = function(row)
        for i = 1, n do
          both[i] = row[i]
        end
        return r.values(both)
      end,
    }
  end
  if explain then
    return result(0, nil, nil)
  end
  -- What an UPDATE's or a DELETE's clause does in a subtable: its own keys and triggers.
  local function in_member(cl, m, its)
    local mdef, one = m.def, { sets = {}, cids = {} }
    for i, a in ipairs(cl.sets or {}) do
      local cid = m.places[a.cid]
      one.sets[i], one.cids[i] = { cid = cid, x = a.x }, cid
    end
    local cids = cl.sets and one.cids or nil
    one.fk = fkey.plan(session, schema, mdef, cl.action, cids)
    fkey.share(one.fk, marks)
    one.moving = true
    if its then
      one.tb, one.ta = trigger.select(session, its, cl.action, mdef, cids)
      trigger.begin(session, its, cl.action, mdef, cids)
    end
    return one
  end
  local w = writer(session, def, st, nil)
  w.ret, w.out, w.n = ret, out, 0
  if not session.trig_depth then
    session.top_writer = w -- the rows written before a FAIL (M.run)
  end
  local gen = computed(session, def, st)
  local main = { w = w, def = def, st = st, trigs = trigs, gen = gen, ret = ret }
  local writers = {} -- of the subtables, as main, with what each clause does there
  local function writer_of(m)
    if not writers[m] then
      local to = { w = writer(session, m.def, m.st, nil), def = m.def, st = m.st, clauses = {} }
      to.gen, to.trigs = computed(session, m.def, m.st), trigger.of(session, schema, m.def)
      to.ret = ret and require("flatql.subtable").returning(ret, m)
      to.w.n = 0
      writers[m] = to
      for k, cl in ipairs(clauses) do
        if cl.action == "update" or cl.action == "delete" then
          to.clauses[cl] = in_member(clauses[k], m, to.trigs)
        end
      end
    end
    return writers[m]
  end
  local members = fam and fam.members or {}
  for i = 2, #members do
    writer_of(members[i])
  end
  for _, cl in ipairs(clauses) do
    if trigs and cl.action ~= "nothing" then
      trigger.begin(session, trigs, cl.action, def, cl.cids)
    end
  end
  local touched = {}
  local ACTION = { insert = "INSERT", update = "UPDATE", delete = "DELETE" }
  local function value_at(row, i) -- NULL without a row (false is a value)
    if row and row[i] ~= nil then
      return row[i]
    end
    return NULL
  end
  for _, p in ipairs(jplan.run()) do
    local trow = p[1] ~= NULL and trs[p[1]] or nil
    local srow = p[2] ~= NULL and srows[p[2]] or nil
    local kind = (trow and srow) and "matched" or trow and "source" or "target"
    both = {}
    for i = 1, n do
      both[i] = value_at(trow, i)
    end
    for j = 1, ns do
      both[n + j] = value_at(srow, j)
    end
    local row = both
    local cl
    for _, c in ipairs(clauses) do
      if c.match == kind and (not c.cond or truth(c.cond.f(row)) == true) then
        cl = c
        break
      end
    end
    local a = cl and cl.action
    if a == "update" or a == "delete" then
      ---@cast trow table
      if touched[trow] then
        E.raise("ERROR", "MERGE command cannot affect row a second time")
      end
      touched[trow] = true
    end
    local at = fam and trow and fam.of[trow]
    local cur = trow and trigger.current(session, at and at.row or trow)
    local to = main
    if at and at.m.st ~= st and (a == "update" or a == "delete") then
      to = writer_of(at.m)
      cl = to.clauses[cl]
    end
    if a and a ~= "nothing" and (cur or a == "insert") then
      state.action = ACTION[a]
      -- The writer as the action's statement would set it.
      ---@cast cl table
      w = to.w
      w.tb, w.ta, w.fk, w.gen = cl.tb, cl.ta, cl.fk, to.gen
      w.sets, w.vals, w.updating, w.moving, w.set_cids = nil, nil, nil, nil, nil
      w.rdb, w.rda = nil, nil
      local gives = to.ret
      if s.delta and a == (s.delta == "old" and "insert" or "delete") then
        gives = nil
      end
      w.ret, w.out, w.gives_old = gives, out, s.delta == "old"
      if to.trigs and a ~= "delete" then
        replace_triggers(session, w, to.trigs, to.def)
      end
      if a == "insert" then
        local vals, mem = {}, cx.next_row or {}
        mem.memo = {}
        for i, x in ipairs(cl.vals) do
          vals[i] = x.f(row)
        end
        w.targets, w.memos = cl.targets, { [vals] = mem.memo }
        insert_values(w, vals)
      elseif a == "update" then
        local v = { false }
        if cx.next_row then
          cx.next_row.memo = {}
        end
        for i, x in ipairs(cl.sets) do
          v[i + 1] = x.x.f(row)
        end
        w.sets, w.vals, w.updating = cl.sets, { [cur] = v }, true
        w.moving, w.set_cids = cl.moving, cl.cids
        update_values(w, cur)
      else
        local tb, ta = cl.tb, cl.ta
        local d = delete_loop(session, to.def, to.st, { cur }, tb, ta, gives, out, cl.fk, false)
        w.n = w.n + d.changes
      end
    end
  end
  local changes = main.w.n
  for _, to in pairs(writers) do
    changes = changes + to.w.n
  end
  return result(changes, ret, out)
end

run_merge = framed(function(session, s, param)
  if s.ctes then
    return planner.with_ctes(session, s.ctes, nil, merge_statement, session, s, param)
  end
  return merge_statement(session, s, param)
end)

-- The data type of a column or a CAST declared with a type: a domain's (9075-2 11.3 SR 10 f).
local function data_type(session, typename)
  local dom = typename and require("flatql.domain").of_cast(session, typename)
  while dom and not dom.key and not dom.composite and not dom.unnamed do
    typename = dom.base
    dom = require("flatql.domain").of_cast(session, typename)
  end
  return typename
end

-- The type of a query's column that is an array, a multiset or a row, else nil: the declared one,
-- bound and all.
local COLLECTED = { array = true, multiset = true, row = true, object = true }
local function collection_type_of(session, m, cast)
  local name = data_type(session, m.type or cast)
  if name and (T.collection_type(name) or T.row_type(name) or T.affinity(name) == "XML") then
    return name
  end
  local t = (COLLECTED[m.aff] or T.xml) and overload.of_column(session, m)
  return t and (T.collection_type(t) or T.row_type(t) or T.affinity(t) == "XML") and t or nil
end

-- CREATE TABLE ... AS SELECT (build.c sqlite3EndTable, createTableStmt): its query's
-- columns, named as the query names them (a repeated name gets :1, :2, ...), each of the
-- type of the column it is (flatql's declared types) or its affinity's ("NUM", SQLite's name,
-- for an INTEGER or a REAL; none where SELECTs of a compound mix); and its rows.
local AS_TYPE = {
  integer = "INTEGER",
  real = "REAL",
  decimal = "DECIMAL",
  decfloat = "DECFLOAT",
  numeric = "NUM",
  text = "TEXT",
  json = "JSON",
  date = "DATE",
  time = "TIME",
  timetz = "TIMETZ",
  timestamp = "TIMESTAMP",
  timestamptz = "TIMESTAMPTZ",
  interval = "INTERVAL",
  xml = "XML",
}
local function as_select(session, s, param)
  local mv = s.matview
  -- WITH NO DATA plans the query only: it may read a materialized view not populated.
  local no_scan = session.no_scan
  session.no_scan = no_scan or (mv and not mv.populated) or s.no_data or nil
  local ok, plan = pcall(planner.select, session, s.as_select, param)
  session.no_scan = no_scan
  if not ok then
    error(plan, 0)
  end
  local core = s.as_select.compound == nil and s.as_select.columns or {}
  local given = mv and mv.names or {}
  if #given > #plan.names then
    E.raise("ERROR", "too many column names were specified") -- createas.c:212
  end
  local seen = {}
  local copy = {} -- the statement is cached: its columns are this run's
  for k, v in pairs(s) do
    copy[k] = v
  end
  s = copy
  s.columns = {}
  for i, name in ipairs(plan.names) do
    name = given[i] or name
    if given[i] and seen[name:lower()] then
      E.raise("ERROR", 'column "%s" specified more than once', name) -- tablecmds.c:2678
    end
    local nm, cnt = name, 0
    while seen[nm:lower()] do
      cnt = cnt + 1
      nm = name .. ":" .. cnt
    end
    seen[nm:lower()] = true
    local m, e = plan.cols[i], core[i] and core[i].expr
    local ty = collection_type_of(session, m, e and e.kind == "cast" and e.type)
      or m.type and T.affinity(data_type(session, m.type))
      or (e and e.kind == "cast" and T.affinity(data_type(session, e.type)))
      or not m.mixed and AS_TYPE[m.aff]
    local set = ty == "TEXT" and T.charsets and require("flatql.charset").of_column(session, m)
    ty = set and ty .. " CHARACTER SET " .. set.name:lower() or ty
    if distinct.any(session) then
      local t = overload.of_column(session, m)
      ty = distinct.declared(session, t, s.temp and "temp" or s.schema or session.dbs.current) or ty
    end
    s.columns[i] = {
      name = nm,
      type = ty and ty ~= "ANY" and ty or nil,
      notnull = false,
      autoincrement = false,
      collate = collation.kept(session, m, s.temp and "temp" or s.schema or session.dbs.current),
    }
  end
  if mv then
    -- A materialized view's text names its columns (as its query made them, or given).
    local names = {}
    for i, c in ipairs(s.columns) do
      names[i] = c.name
    end
    local sql = require("flatql.matview").sql_of(s.name, names, mv.select_sql)
    s.matview = { sql = sql, populated = mv.populated }
    if not mv.populated then
      return s, nil -- WITH NO DATA: planned, not run
    end
  elseif s.no_data then
    return s, {} -- CREATE TABLE ... AS ... WITH NO DATA (T172): the table, no rows
  end
  return s, plan.run()
end

-- The type of a column that LIKE takes from a table of the database home, as declared in schema.
local function type_of_like(session, typename, home, schema)
  if not typename or home == schema then
    return typename
  end
  local kept = require("flatql.domain").liked(session, typename, home, schema)
  return T.charsets and require("flatql.usercharset").liked(session, kept, home, schema) or kept
end

-- CREATE TABLE's LIKE clauses (the standard's <like clause>; PostgreSQL's
-- parse_utilcmd.c transformTableLikeClause): each puts the columns of a table or view
-- where it stands, with their types, NOT NULL and collations; INCLUDING DEFAULTS their
-- DEFAULTs, INCLUDING IDENTITY their identity (a new sequence, of the same options),
-- INCLUDING GENERATED their expressions (else a generated column is an ordinary one).
-- The statement comes back with its columns copied (a parsed statement is kept).
local function like_columns(session, s)
  local copy = {}
  for k, v in pairs(s) do
    copy[k] = v
  end
  local parser = require("flatql.parser")
  local seqmod = require("flatql.sequence")
  local cols, at = {}, 0
  local target = s.temp and "temp" or s.schema or session.dbs.current
  local function own_until(n)
    while at < n do
      at = at + 1
      cols[#cols + 1] = s.columns[at]
    end
  end
  for _, like in ipairs(s.likes) do
    own_until(like.position)
    local sc, def = session.dbs:find(like.schema, like.name)
    if not def or def.system then
      E.raise("ERROR", "no such table: %s", like.name)
    elseif def.sysperiod and def.sysperiod.mark then -- 11.3 SR 9 b i
      E.raise("ERROR", "LIKE cannot name system-versioned table %s", def.name)
    end
    local inc = like.include
    local source = def.columns
    if def.view then
      -- A view's columns are its query's, typed as CREATE TABLE AS types them.
      local quote = require("flatql.catalog").quote_name
      local q = (like.schema and (quote(like.schema) .. ".") or "") .. quote(def.name)
      local plan = planner.select(session, parser.parse("SELECT * FROM " .. q)[1], function()
        return NULL
      end)
      source = {}
      for i, name in ipairs(plan.names) do
        local m = plan.cols[i]
        local ty = collection_type_of(session, m)
          or m.type and T.affinity(data_type(session, m.type))
          or not m.mixed and AS_TYPE[m.aff]
        local set = ty == "TEXT" and T.charsets and require("flatql.charset").of_column(session, m)
        ty = set and ty .. " CHARACTER SET " .. set.name:lower() or ty
        if distinct.any(session) then
          local t = overload.of_column(session, m)
          ty = distinct.declared(session, t, s.schema or session.dbs.current) or ty
        end
        source[i] = { name = name, type = ty and ty ~= "ANY" and ty or nil }
      end
    end
    for _, c in ipairs(source) do
      local n = {
        name = c.name,
        type = type_of_like(session, c.type, sc, target),
        notnull = c.notnull == true,
        autoincrement = false,
        unique = false,
        liked = true,
      }
      if
        c.collation
        and c.collation ~= "type:char"
        and not (c.domain and c.collation == c.domain.collation)
      then
        n.collate = collation.declared(session, c, target)
      end
      if inc.defaults and c.default_sql and not c.identity then
        n.default_sql = c.default_sql
        n.default = parser.parse("SELECT " .. c.default_sql)[1].columns[1].expr
      end
      if inc.identity and c.identity then
        local ud, usc = session.dbs:unit_of(sc)
        local found = seqmod.identity_of(ud, usc, def.name, c.name)
        local options = {}
        if found then
          local r, C = found.row, seqmod.C
          options = {
            as = tostring(r[C.type]),
            start = r[C.start],
            increment = r[C.increment],
            maxvalue = r[C.max],
            minvalue = r[C.min],
            cache = r[C.cache],
            cycle = r[C.cycle] == true,
          }
        end
        n.identity = { when = c.identity, options = options }
      end
      if inc.generated and c.generated then
        n.generated = { sql = c.generated.sql, stored = c.generated.stored }
      end
      cols[#cols + 1] = n
    end
  end
  own_until(#s.columns)
  local seen = {}
  for _, c in ipairs(cols) do
    local l = c.name:lower()
    if seen[l] then
      E.raise("ERROR", 'column "%s" specified more than once', c.name) -- tablecmds.c:2678
    end
    seen[l] = true
  end
  copy.columns = cols
  return copy
end

-- SERIAL and identity columns (PostgreSQL's parse_utilcmd.c transformColumnDefinition,
-- generateSerialSequence): a SERIAL column becomes its integer type, NOT NULL, DEFAULT
-- (nextval('t_c_seq')); an identity column NOT NULL, of an integer type. The statement
-- comes back with its columns copied (a parsed statement is kept for its next run), and
-- the sequences to make once the table is.
local SERIALS = require("flatql.sequence").SERIALS
local function serial_columns(session, schema, s)
  local any = false
  for _, c in ipairs(s.columns) do
    any = any
      or c.identity and not c.identity.inherited
      or (c.type ~= nil and SERIALS[c.type:lower()] ~= nil)
  end
  if not any then
    return s, {}
  end
  local seqmod = require("flatql.sequence")
  local copy, map, seqs, taken = {}, {}, {}, { [s.name:lower()] = true }
  for k, v in pairs(s) do
    copy[k] = v
  end
  copy.columns, copy.checks = {}, {}
  for i, c in ipairs(s.columns) do
    local n = {}
    for k, v in pairs(c) do
      n[k] = v
    end
    map[c], copy.columns[i] = n, n
    local serial = c.type and SERIALS[c.type:lower()]
    if c.identity and c.identity.inherited then -- (a subtable's: subtable.lua)
      n.notnull = true
    elseif serial or c.identity then
      local o = {}
      for k, v in pairs(c.identity and c.identity.options or {}) do
        o[k] = v
      end
      if serial and c.default then
        E.raise(
          "ERROR",
          'multiple default values specified for column "%s" of table "%s"',
          c.name,
          s.name
        )
      elseif serial and c.identity then
        E.raise(
          "ERROR",
          'both default and identity specified for column "%s" of table "%s"',
          c.name,
          s.name
        )
      elseif o.owned ~= nil then
        E.raise("ERROR", "cannot change ownership of identity sequence")
      end
      local name
      if o.sequence_name then
        name = o.sequence_name[#o.sequence_name]
        if taken[name:lower()] or seqmod.relation_exists(session, schema, name) then
          E.raise("ERROR", 'relation "%s" already exists', name)
        end
      else
        name = seqmod.choose_name(session, schema, s.name, c.name)
        local base, k = name, 0
        while taken[name:lower()] do
          k = k + 1
          name = base .. k
        end
      end
      taken[name:lower()] = true
      if serial then
        n.type, o = serial, { as = serial }
        n.default_sql = "(nextval('" .. name:gsub("'", "''") .. "'))"
        n.default = require("flatql.parser").parse("SELECT " .. n.default_sql)[1].columns[1].expr
      else
        local ty = c.self_ref and "integer" or seqmod.type_of(c.type or "", true)
        o.as = o.as or ty
      end
      n.notnull = true
      seqs[#seqs + 1] = { name = name, options = o, column = c.name, identity = c.identity ~= nil }
    end
  end
  for i, ck in ipairs(s.checks or {}) do
    local n = {}
    for k, v in pairs(ck) do
      n[k] = v
    end
    n.column = ck.column and map[ck.column]
    copy.checks[i] = n
  end
  return copy, seqs
end

local function run_create_table(session, s, param)
  local dbs = session.dbs
  local schema = create_schema(session, s, "table")
  local d, sc = dbs:unit_of(schema) -- an attached database is its unit's main
  local unit = d.unit
  if unit.table and sc == "main" and s.name:lower() ~= unit.table:lower() then
    E.raise("ERROR", "a database of one file has one table: %s", unit.table)
  end
  local old = d.catalog:def(sc, s.name)
  if old then
    if s.if_not_exists then
      return 0
    end
    E.raise("ERROR", "%s %s already exists", old.view and "view" or "table", s.name)
  end
  if d.catalog:find_index(sc, s.name) then
    E.raise("ERROR", "there is already an index named %s", s.name)
  end
  if require("flatql.sequence").exists(session, schema, s.name) then
    if s.if_not_exists then
      return 0
    end
    E.raise("ERROR", 'relation "%s" already exists', s.name) -- a sequence's
  end
  require("flatql.domain").refuse_name(session, schema, s.name) -- its row type's (heap.c)
  local rows
  if s.likes then
    s = like_columns(session, s)
  elseif s.of then
    s = require("flatql.typedtable").columns(session, s, d, sc)
  end
  if s.as_select then
    s, rows = as_select(session, s, param)
  end
  if s.foreign then
    med.create_check(session, d, schema, s)
  end
  local seqs
  s, seqs = serial_columns(session, schema, s)
  local unique = {}
  for i, u in ipairs(s.unique) do
    unique[i] = require("flatql.catalog").entire_key(u, s.columns)
  end
  s = setmetatable({ unique = unique }, { __index = s })
  -- A file of that name not yet recorded is adopted: the declaration then checks its data
  -- (design 7.5); else the table's format is USING's, or the handle's (json by default).
  local file = not s.foreign and dbs:data_file(schema, s.name)
  if file and databases.blank_sheet(file) then
    file = false -- a new sheet takes its place
  end
  local format
  if s.foreign then
    format = nil -- a foreign table has no file
  elseif file and rows then
    E.raise("ERROR", "the file %s already exists", file.file)
  elseif file then
    if s.using and s.using:lower() ~= file.ext then
      E.raise("ERROR", "the file %s is %s, not %s", file.file, file.ext, s.using)
    end
    format = file.ext
  elseif unit.kind ~= "memory" and sc ~= "temp" and d.dirs[sc].book then
    format = d.dirs[sc].book.ext
    if s.using and s.using:lower() ~= format then
      E.raise(
        "ERROR",
        "database %s is a workbook: its tables are %s, not %s",
        schema,
        format,
        s.using
      )
    end
    local given = {}
    for _, w in ipairs(s.with) do
      given[w.key] = w.value
    end
    storage.options(assert(dbs.realm:format(format)), given)
  elseif unit.kind ~= "memory" and sc ~= "temp" then
    format = (s.using or (unit.table and d.dirs.main.single.ext) or d.format):lower()
    local fmt = dbs.realm:format(format)
    if not fmt then
      E.raise(
        "ERROR",
        "unknown format %s (%s)",
        s.using,
        table.concat(dbs.realm:format_extensions(true), ", ")
      )
    elseif fmt.container then
      E.raise(
        "ERROR",
        "a file of the format %s is a database, not a table: CREATE DATABASE name USING %s",
        format,
        format
      )
    end
    local given = {}
    for _, w in ipairs(s.with) do
      given[w.key] = w.value
    end
    storage.options(fmt, given) -- raises on an option the format does not have
    local info = d.dirs[sc]
    local path = info.single and info.single.path
      or databases.join(info.path, s.name .. "." .. format)
    if d.fs.exists(path) and d.pending.removes[path] == nil then
      E.raise("ERROR", "the file %s already exists", path)
    end
  end
  if not s.as_select and require("flatql.usercharset").default(d.catalog, sc) then
    local cols = {}
    for i, c in ipairs(s.columns) do
      local ty = not c.liked and require("flatql.usercharset").declared(session, c.type, schema)
      cols[i] = ty and ty ~= c.type and setmetatable({ type = ty }, { __index = c }) or c
    end
    s = setmetatable({ columns = cols }, { __index = s })
  end
  -- Collations exist, DEFAULTs are constant.
  for _, c in ipairs(s.columns) do
    require("flatql.domain").declared(session, c.type, schema, s.name)
    if c.collate then
      c.collate = collation.check(session, c.collate, schema)
    end
    require("flatql.sqlrow").only_null(c.type, c.default)
    if c.default then
      local cx = planner.context(session, nil, function()
        return NULL
      end)
      cx.default_of, cx.home = c.name, schema ~= "temp" and schema or nil
      planner.compile(c.default, cx)
    end
  end
  for _, u in ipairs(s.primary_key and { s.primary_key } or {}) do
    for _, k in ipairs(u.columns) do
      if k.collate then
        k.collate = collation.check(session, k.collate, schema)
      end
    end
  end
  for _, u in ipairs(s.unique) do
    for _, k in ipairs(u.columns) do
      if k.collate then
        k.collate = collation.check(session, k.collate, schema)
      end
    end
  end
  if sysversion.check(s) and s.versioning then
    local cols = {}
    for i, c in ipairs(s.columns) do
      cols[i] = c
    end
    cols[#cols + 1] = sysversion.mark_column()
    s = setmetatable({ columns = cols }, { __index = s })
  end
  local unsheet = not file and not s.foreign and dbs:new_sheet(schema, s.name)
  if unsheet then
    session.journal:push(unsheet)
  end
  session.journal:push(d.catalog:add_table(sc, s, format))
  for _, q in ipairs(seqs) do
    require("flatql.sequence").make(
      session,
      schema,
      q.name,
      q.options,
      s.name,
      q.column,
      q.identity
    )
  end
  -- CHECKs name the table's columns, hold no subquery or parameter; so do generated
  -- columns, without a loop.
  local ndef = assert(d.catalog:def(sc, s.name))
  require("flatql.period").check_table(ndef, s)
  sysversion.check_table(ndef)
  planner.checks(session, ndef, s.checks, schema)
  planner.check_defaults(session, ndef)
  if ndef.has_generated then
    planner.generated(session, ndef)
  end
  for _, ix in ipairs((T.multisets or T.rows or T.xml) and ndef.indexes or {}) do
    index.groupable(ndef, ix)
  end
  for _, fk in ipairs((T.multisets or T.xml) and s.foreign_keys or {}) do
    for _, name in ipairs(fk.columns) do
      T.groupable(ndef.columns[ndef.by_name[name:lower()]] or {}, "FOREIGN KEY")
    end
  end
  require("flatql.declare").table_created(session, d, sc, s, format)
  if file then
    -- Read the adopted file under its new declaration now: data that does not fit fails
    -- this statement, CHECKs too.
    local undo = dbs:drop_cached(schema, s.name)
    session.journal:push(undo)
    local _, adopted, st = dbs:find(schema, s.name)
    local checks = planner.checks(session, adopted)
    local domains = {}
    for cid, col in ipairs(adopted.columns) do
      if col.domain then
        domains[#domains + 1] = cid -- its domain's constraints (domain.lua)
      end
    end
    dbs:wrote(st) -- its CHECKs with a subquery, at the statement's end
    if checks or #domains > 0 then
      local check = require("flatql.domain").check
      for _, row in ipairs(st.rows) do
        for _, cid in ipairs(domains) do
          check(session, adopted.columns[cid].domain, row[cid])
        end
        if checks then
          checks(row)
        end
      end
    end
  end
  if rows and #rows > 0 then
    local _, def, st = dbs:find(schema, s.name)
    writable(session, schema, def, st, s.matview ~= nil)
    local w = writer(session, def, st, nil)
    w.targets = {}
    for i = 1, #def.columns do
      w.targets[i] = i
    end
    each_row(w, rows, insert_values)
  end
  if s.on_commit == "delete" or s.on_commit == "drop" then
    session.on_commit = session.on_commit or {}
    session.on_commit[s.name:lower()] = { name = s.name, action = s.on_commit }
  end
  return 0
end

-- REFRESH MATERIALIZED VIEW's rows (matview.c refresh_by_heap_swap): its rows replaced
-- by the query's, in the transaction (ROLLBACK gives back the old ones), through
-- INSERT's path (types, NOT NULL, its unique indexes).
local function refill_matview(session, schema, def, st, rows)
  local dbs = session.dbs
  writable(session, schema, def, st, true)
  if st.pinned then
    E.raise("CONSTRAINT", "constraint failed")
  end
  local old = st.rows
  dbs:touch(st)
  for _, row in ipairs(old) do
    databases.remove_keys(st, row)
  end
  local saved_max = st.maxid
  st.rows, st.maxid, st.posof = {}, nil, nil
  session.journal:push(function()
    for _, row in ipairs(st.rows) do
      databases.remove_keys(st, row)
    end
    st.rows, st.maxid, st.posof = old, saved_max, nil
    for _, row in ipairs(old) do
      databases.add_keys(st, row)
    end
  end)
  if #rows > 0 then
    local w = writer(session, def, st, nil)
    w.targets = {}
    for i = 1, #def.columns do
      w.targets[i] = i
    end
    each_row(w, rows, insert_values)
  end
end

-- The database of a CREATE (TABLE or VIEW): temp, the one named, else the current one.
function create_schema(session, s, what)
  local dbs = session.dbs
  local schema
  if s.temp then
    if s.schema and dbs:database(s.schema) ~= "temp" then
      E.raise("ERROR", "temporary %s name must be unqualified", what)
    end
    schema = "temp"
  elseif s.schema then
    schema = dbs:need_database(s.schema)
  else
    schema = dbs.current
  end
  dbs:holds(schema, what)
  if dbs:readonly_schema(schema) then
    E.raise("READONLY", "attempt to write a readonly database")
  end
  return schema
end

-- The databases a query names (FROM, subqueries, IN table): a view not TEMP may read only
-- its own (attach.c sqlite3FixSrcList), and the flatql database.
local function check_view_tables(session, node, schema, name, seen, what)
  if seen[node] then
    return
  end
  seen[node] = true
  local function check(db)
    local d = db and session.dbs:database(db)
    if d and d ~= schema and not session.dbs:is_system(d) then
      E.raise("ERROR", "%s %s cannot reference objects in database %s", what, name, db)
    end
  end
  for _, f in ipairs(node.from or {}) do
    if f.delta then
      planner.refuse_delta(f)
    elseif not f.select and not f.args then -- (a function's database: sqlpath.lua bind)
      check(f.schema)
    end
  end
  if node.kind == "merge" then
    check(node.source.schema)
  end
  if node.kind == "inlist" and node.table then
    check(node.table.schema)
  end
  for _, v in pairs(node) do
    if type(v) == "table" and getmetatable(v) == nil then
      check_view_tables(session, v, schema, name, seen, what)
    end
  end
end

-- CREATE VIEW: recorded with its query's text; the query is planned when a statement
-- reads the view (as SQLite, which checks its names then).
local function run_create_view(session, s)
  local dbs = session.dbs
  local schema = create_schema(session, s, "view")
  local d, sc = dbs:unit_of(schema)
  local unit = d.unit
  if unit.table and sc == "main" then
    E.raise("ERROR", "a database of one file has one table: %s", unit.table)
  end
  if dbs:exists(schema, s.name) then
    if s.if_not_exists then
      return 0
    end
    local old = d.catalog:def(sc, s.name)
    E.raise("ERROR", "%s %s already exists", old and old.view and "view" or "table", s.name)
  end
  if d.catalog:find_index(sc, s.name) then
    E.raise("ERROR", "there is already an index named %s", s.name)
  end
  if require("flatql.sequence").exists(session, schema, s.name) then
    if s.if_not_exists then
      return 0
    end
    E.raise("ERROR", 'relation "%s" already exists', s.name) -- a sequence's
  end
  require("flatql.domain").refuse_name(session, schema, s.name)
  if schema ~= "temp" then
    check_view_tables(session, s.select, schema, s.name, {}, "view")
  end
  session.journal:push(d.catalog:add_view(sc, s))
  if s.of then
    require("flatql.typedview").check(session, schema, d, sc, s)
  end
  if s.check_option then
    -- PostgreSQL's view.c: only on a view writes go through
    local _, def = dbs:find(schema, s.name)
    if not require("flatql.viewwrite").analyze(session, schema, def, true) then
      E.raise("ERROR", "WITH CHECK OPTION is supported only on automatically updatable views")
    end
  end
  require("flatql.declare").view_created(session, d, sc, s)
  return 0
end

-- DROP's dependents (PostgreSQL's dependency.c, the standard's <drop behavior>) ----------

-- The FOREIGN KEYs of other tables whose parent is a table (its catalog's rows).
local function fk_children(d, sc, name)
  local out, ln = {}, name:lower()
  for _, row in ipairs(d.catalog.rows.constraints) do
    if
      row[1] == sc
      and row[4] == "f"
      and type(row[8]) == "string"
      and row[8]:lower() == ln
      and tostring(row[2]):lower() ~= ln
    then
      out[#out + 1] = row
    end
  end
  return out
end

-- The foreign keys a DROP ... CASCADE takes with it (constraints rows) dropped; the name
-- of the first kept for the notice (fks.label).
local function drop_fks(session, schema, fks)
  if #fks == 0 then
    return
  end
  local d = session.dbs:unit_of(schema)
  local gone = {}
  for _, row in ipairs(fks) do
    gone[row] = true
  end
  local child = d.catalog:def(fks[1][1], fks[1][2])
  for _, c in ipairs(child and require("flatql.catalog").constraints_of(child) or {}) do
    if c.fk and c.fk.row == fks[1] then
      fks.label = ("constraint %s on table %s"):format(c.name, child.name)
    end
  end
  session.journal:push(d.catalog:remove_rows(function(_, row)
    return not gone[row]
  end))
end

-- The views, materialized views and CHECKs with a subquery (alter.views_planning's entries) a
-- DROP ... CASCADE takes with it dropped, with PostgreSQL's notice of them and of the foreign
-- keys (fks, dropped already). schema: the session's name of their database.
function M.drop_dependents(session, schema, views, fks)
  fks = fks or {}
  local n = #views + #fks
  if n == 0 then
    return
  end
  local declare = require("flatql.declare")
  if n == 1 then
    local v = views[1]
    local label = v and (v.label or (v.matview and "materialized view " or "view ") .. v.name)
      or fks.label
    declare.notify(session, "notice", "drop cascades to %s", label)
  else
    declare.notify(session, "notice", "drop cascades to %d other objects", n)
  end
  for _, v in ipairs(views) do
    local vs = v.schema == "temp" and "temp" or schema
    -- CASCADE: what depends on it fails already, so it drops alone
    if v.trigger then
      M.drop_trigger(session, { schema = vs, name = v.name })
    elseif v.constraint then
      local kept = { "constraints", "domain_constraints", "assertions" }
      session.journal:push(v.d.catalog:edit(kept, function(_, r)
        if r == v.constraint then
          return false
        end
        return nil
      end))
    elseif v.matview then
      M.drop_table_cascade(session, { schema = vs, name = v.name, matview = true, cascade = true })
    else
      -- (a subview may have gone with its superview)
      M.drop_view_cascade(session, { schema = vs, name = v.name, cascade = true, if_exists = true })
    end
  end
end

-- A DROP of a table or a view (def) whose drop() does it: the views that planned before
-- and do not after, and the foreign keys of other tables naming it, are its dependents.
-- RESTRICT (the default, PostgreSQL's): "cannot drop table t because other objects
-- depend on it"; CASCADE drops them too. So are the routines and triggers whose bodies use it
-- (9075-2 11.31 SR 7 e, g), and what calls a sequence owned by its columns.
local function with_dependents(session, schema, def, s, what, drop)
  local d, sc = session.dbs:unit_of(schema)
  local fks = what == "table" and fk_children(d, sc, def.name) or {}
  local function refuse()
    E.raise("ERROR", "cannot drop %s %s because other objects depend on it", what, def.name)
  end
  local reference = require("flatql.reference")
  local scopes = select(2, reference.scoped(d, sc, def.name))
  local subs = require("flatql.subtable").direct(d.catalog, sc, def.name)
  if (#fks > 0 or scopes or subs[1]) and not s.cascade then
    refuse()
  end
  for _, r in ipairs(subs) do -- 11.31 GR 1
    require("flatql.declare").notify(session, "notice", "drop cascades to %s %s", what, r[2])
    local cascade = def.view and M.drop_view_cascade or M.drop_table_cascade
    cascade(session, { schema = schema, name = r[2], cascade = true })
  end
  local callers = require("flatql.callers")
  local broken = scopes and callers.watch(session)
    or callers.watch(session, callers.BODIES, { def.name })
  local of_sequences =
    require("flatql.sequence").watch_owned(session, { schema = schema, table = def.name })
  local alter = require("flatql.alter")
  local mine = {}
  for _, v in ipairs(alter.views_planning(session, d, sc)) do
    -- (its CHECKs go too)
    local named = v.x.kind == "domain" or v.x.kind == "assertion" -- (a name of its own kind)
    local own = not named and v.name:lower() == def.name:lower() and v.schema == sc
    if not own then
      mine[#mine + 1] = v
    end
  end
  drop_fks(session, schema, fks) -- CASCADE: first, so that its rows have no children then
  drop()
  if scopes then
    reference.write(session, d, (reference.scoped(d, sc, def.name))) -- (rows the drop left)
  end
  local views = alter.views_failing(session, mine)
  if #views > 0 and not s.cascade then
    refuse()
  end
  M.drop_dependents(session, schema, views, fks)
  callers.follow(session, broken, s.cascade, refuse, function(st)
    M.cascade(session, st)
  end)
  of_sequences(s.cascade, refuse)
end
M.with_dependents = with_dependents

local function run_drop_view(session, s)
  local dbs = session.dbs
  local schemas
  if s.schema then
    schemas = { dbs:need_database(s.schema) }
  else
    schemas = { "temp", dbs.current }
  end
  for _, schema in ipairs(schemas) do
    local d, sc = dbs:unit_of(schema)
    local def = d.catalog:def(sc, s.name)
    if def and def.matview then
      E.raise(
        "ERROR",
        '"%s" is not a view; use DROP MATERIALIZED VIEW to remove a materialized view',
        def.name
      ) -- tablecmds.c:282
    elseif def and not def.view then
      E.raise("ERROR", "use DROP TABLE to delete table %s", def.name)
    elseif def then
      if dbs:readonly_schema(schema) then
        E.raise("READONLY", "attempt to write a readonly database")
      end
      with_dependents(session, schema, def, s, "view", function()
        drop_triggers_of(session, schema, def)
        session.journal:push(d.catalog:remove_table(sc, def.name))
      end)
      return 0
    end
  end
  if s.if_exists then
    return 0
  end
  E.raise("ERROR", "no such view: %s", (s.schema and (s.schema .. ".") or "") .. s.name)
end
M.drop_view_cascade = run_drop_view

-- The triggers of a table, dropped with it (build.c sqlite3DropTable: its own database's,
-- and TEMP ones on it).
function drop_triggers_of(session, schema, def)
  local dbs = session.dbs
  local d, sc = dbs:unit_of(schema)
  local lname = def.name:lower()
  local function on_it(row)
    return row[3] == "trigger" and trigger.parse(row).table:lower() == lname
  end
  -- TEMP ones on it (a TEMP table's, or another database's), found as they name it.
  local undo = dbs.catalog:remove_triggers(function(row)
    if row[1] ~= "temp" or not on_it(row) then
      return true
    end
    local ok, found = pcall(dbs.find, dbs, trigger.parse(row).table_schema, def.name)
    return not (ok and found == schema)
  end)
  if undo then
    session.journal:push(undo)
  end
  if schema ~= "temp" then
    undo = d.catalog:remove_triggers(function(row)
      return not (row[1] == sc and on_it(row))
    end)
    if undo then
      session.journal:push(undo)
    end
  end
end

-- CREATE TRIGGER (trigger.c sqlite3BeginTrigger, sqlite3FinishTrigger): in the database its
-- name says (TEMP; else the current one, or temp when the table is a TEMP one), on a table
-- of that database (a TEMP trigger's anywhere); recorded with its text. Its statements are
-- planned when it fires (as SQLite, which checks their names when a statement fires it).
local function run_create_trigger(session, s)
  local dbs = session.dbs
  local schema
  if s.temp then
    if s.schema then
      E.raise("ERROR", "temporary trigger may not have qualified name")
    end
    schema = "temp"
  elseif s.schema then
    schema = dbs:need_database(s.schema)
  else
    schema = dbs.current
    if not s.table_schema and dbs:exists("temp", s.table) then
      schema = "temp"
    end
  end
  if schema ~= "temp" and s.table_schema and dbs:database(s.table_schema) ~= schema then
    E.raise("ERROR", "trigger %s cannot reference objects in database %s", s.name, s.table_schema)
  end
  if schema ~= "temp" then
    -- Its statements' tables too (attach.c sqlite3FixTriggerStep: FROM, subqueries).
    local seen = {}
    for _, node in ipairs(s.body) do
      check_view_tables(session, node, schema, s.name, seen, "trigger")
    end
    if s.when then
      check_view_tables(session, s.when, schema, s.name, seen, "trigger")
    end
  end
  local where = schema -- a TEMP trigger's table is found as a statement finds it
  if schema == "temp" then
    where = s.table_schema
  end
  local _, def = dbs:find(where, s.table)
  if def.system or dbs:is_system(schema) then
    E.raise("ERROR", "cannot create trigger on system table")
  elseif def.matview then
    E.raise("ERROR", 'relation "%s" cannot have triggers', def.name) -- trigger.c:314
  elseif def.view and s.timing ~= "instead" then
    E.raise("ERROR", "cannot create %s trigger on view: %s", s.timing:upper(), def.name)
  elseif not def.view and s.timing == "instead" then
    E.raise("ERROR", "cannot create INSTEAD OF trigger on table: %s", def.name)
  elseif dbs:readonly_schema(schema) then
    E.raise("READONLY", "attempt to write a readonly database")
  end
  if s.std then
    trigger.check_form(s, def)
  end
  local d, sc = dbs:unit_of(schema)
  if d.catalog:find_trigger(sc, s.name) then
    if s.if_not_exists then
      return 0
    end
    E.raise("ERROR", "trigger %s already exists", s.name_text or s.name)
  end
  if schema ~= "temp" then
    for _, st in ipairs(s.body) do
      if s.std and st.schema and session.dbs:database(st.schema) ~= schema then
        E.raise("ERROR", "trigger %s cannot reference objects in database %s", s.name, st.schema)
      elseif not s.std and st.kind ~= "select" and st.schema then
        E.raise(
          "ERROR",
          "qualified table names are not allowed on INSERT, UPDATE, and DELETE statements "
            .. "within triggers"
        )
      end
    end
    check_view_tables(session, s, schema, s.name, {}, "trigger")
  end
  session.journal:push(d.catalog:add_trigger(sc, s, require("flatql.catalog").now(session)))
  return 0
end

-- DROP TRIGGER: the TEMP one of that name, else the current database's (or the named
-- database's).
function M.drop_trigger(session, s)
  local dbs = session.dbs
  local schemas = s.schema and { dbs:need_database(s.schema) } or { "temp", dbs.current }
  for _, schema in ipairs(schemas) do
    local d, sc = dbs:unit_of(schema)
    local row = d.catalog:find_trigger(sc, s.name)
    if row then
      if dbs:readonly_schema(schema) then
        E.raise("READONLY", "attempt to write a readonly database")
      end
      session.journal:push(assert(d.catalog:remove_triggers(function(r)
        return r ~= row
      end)))
      return 0
    end
  end
  if s.if_exists then
    return 0
  end
  E.raise("ERROR", "no such trigger: %s", (s.schema and (s.schema .. ".") or "") .. s.name)
end

local function run_drop_table(session, s)
  local dbs = session.dbs
  local ok, schema, def = pcall(dbs.find, dbs, s.schema, s.name)
  if not ok then
    if s.if_exists and E.is(schema) then
      return 0
    end
    error(schema, 0)
  end
  if def.view then
    E.raise("ERROR", "use DROP VIEW to delete view %s", def.name)
  elseif def.matview and not s.matview then
    -- tablecmds.c:282 (DropErrorMsgWrongType)
    E.raise(
      "ERROR",
      '"%s" is not a table; use DROP MATERIALIZED VIEW to remove a materialized view',
      def.name
    )
  elseif def.foreign then
    E.raise(
      "ERROR",
      '"%s" is not a table; use DROP FOREIGN TABLE to remove a foreign table',
      def.name
    ) -- tablecmds.c:302
  elseif def.system then
    E.raise("ERROR", "table %s.%s may not be dropped", schema, def.name)
  elseif dbs:readonly_schema(schema) then
    E.raise("READONLY", "attempt to write a readonly database")
  end
  if not s.at_commit then -- (ON COMMIT DROP's: COMMIT checks the keys)
    refuse_pending(session, schema, def.name)
  end
  local d, sc = dbs:unit_of(schema)
  if d.unit.table and sc == "main" then
    E.raise("ERROR", "the one table of a database of one file cannot be dropped")
  end
  with_dependents(
    session,
    schema,
    def,
    s,
    def.matview and "materialized view" or "table",
    function()
      -- A parent table's rows deleted first, its keys' actions run (fkey.c
      -- sqlite3FkDropTable; not its triggers): the statement fails if that leaves children
      -- without one. Other tables' keys are gone by now (CASCADE) or refused (RESTRICT): its
      -- own, referring to itself, remain.
      local fk = fkey.plan(session, schema, def, "delete", nil, true)
      if fk and (fk.parent[1] or (session.fk_deferred or 0) > 0) then
        local _, _, st = dbs:find(schema, def.name)
        dbs:materialize(st) -- before its rows are taken: an action may write it
        local rows = {}
        for i, r in ipairs(st.rows) do
          rows[i] = r
        end
        trigger.statement(session, delete_rows, session, def, st, rows, nil, nil, nil, nil, fk)
      end
      drop_triggers_of(session, schema, def) -- while TEMP ones still find it
      local undo_rows = dbs:drop_store(schema, def.name)
      local undo_catalog = d.catalog:remove_table(sc, def.name)
      session.journal:push(function()
        undo_catalog()
        undo_rows()
      end)
    end
  )
  return 0
end
M.drop_table_cascade = run_drop_table

-- Indexes -------------------------------------------------------------------------------

-- Names SQLite keeps for itself (build.c sqlite3CheckObjectName), and the names of the
-- indexes flatql makes for PRIMARY KEY and UNIQUE.
local function reserved_name(name)
  local l = name:lower()
  return l:sub(1, 7) == "sqlite_" or l:sub(1, 17) == "flatql_autoindex_"
end

-- CREATE INDEX (build.c sqlite3CreateIndex): on a declared table of the index's database
-- (the table's, unqualified); built over the table's rows at once, so a UNIQUE one fails
-- on a duplicate key there.
function run_create_index(session, s)
  local dbs = session.dbs
  local ok, schema, def, st = pcall(dbs.find, dbs, s.schema, s.table)
  if not ok then
    if E.is(schema) and not dbs:exists(s.schema or dbs.current, s.table) then
      -- Named with its database, as SQLite does (build.c sqlite3FixSrcList).
      E.raise("ERROR", "no such table: %s.%s", s.schema or dbs.current, s.table)
    end
    error(schema, 0)
  end
  if def.system then
    E.raise("ERROR", "table %s may not be indexed", def.name)
  elseif def.view then
    E.raise("ERROR", "views may not be indexed")
  elseif def.foreign then
    E.raise(
      "ERROR",
      'cannot create index on relation "%s"; this operation is not supported for foreign tables',
      def.name
    ) -- indexcmds.c:743
  end
  local d, sc = dbs:unit_of(schema)
  if reserved_name(s.name) then
    E.raise("ERROR", "object name reserved for internal use: %s", s.name)
  end
  if d.catalog:def(sc, s.name) or dbs:exists(schema, s.name) then
    E.raise("ERROR", "there is already a table named %s", s.name)
  end
  if require("flatql.sequence").exists(session, schema, s.name) then
    if s.if_not_exists then
      return 0
    end
    E.raise("ERROR", 'relation "%s" already exists', s.name) -- a sequence's
  end
  if d.catalog:find_index(sc, s.name) then
    if s.if_not_exists then
      return 0
    end
    E.raise("ERROR", "index %s already exists", s.name)
  end
  if dbs:readonly_schema(schema) then
    E.raise("READONLY", "attempt to write a readonly database")
  end
  if not d.catalog:def(sc, def.name) then
    E.raise(
      "ERROR",
      "table %s is not declared: CREATE TABLE adopts its file, then it may be indexed",
      def.name
    )
  end
  local kind = (s.using or "ordered"):lower()
  local itype = session.realm:index_type(kind)
  if not itype then
    E.raise(
      "ERROR",
      "unknown index type %s (hash, ordered, or an enabled extension's)%s",
      s.using,
      session.realm:unavailable_hint()
    )
  elseif s.unique and not itype.unique then
    E.raise("ERROR", "index type %s cannot be UNIQUE", kind)
  end
  if s.where then
    planner.index_expr(session, def, s.where, "where") -- for its errors
  end
  local terms = {}
  for n, t in ipairs(s.terms) do
    local e = t.expr
    if e.kind == "column" and not e.table then
      local cid = def.by_name[e.name:lower()]
      if not cid then
        E.raise("ERROR", "no such column: %s", e.name)
      end
      local col = def.columns[cid]
      local typed = col.xtype and col.xtype.coll and col.xtype.coll.name -- design 16.10
      local coll = t.collate or typed or collation.own(session, col, schema)
      coll = collation.check(session, coll, schema) -- no such collation sequence
      terms[n] = { cid = cid - 1, name = col.name, desc = t.desc == true, coll = coll }
    else
      planner.index_expr(session, def, e, "expr") -- for its errors
      local coll = t.collate or "BINARY"
      coll = collation.check(session, coll, schema)
      -- Its text with its COLLATE, as written (index_xinfo: cid -2, no name).
      terms[n] = { cid = -2, desc = t.desc == true, coll = coll, expr = t.sql }
    end
  end
  -- Built first: a UNIQUE index fails here on the rows as they are; the store then keeps
  -- it (its definition the same, index.build reuses it).
  local probe = {
    name = def.name,
    columns = def.columns,
    indexes = {
      {
        name = s.name,
        origin = "c",
        unique = s.unique == true,
        type = kind,
        where_sql = s.where_sql,
        nulls_not_distinct = s.nulls_not_distinct,
        cols = {},
        colls = {},
        desc = {},
        exprs = {},
      },
    },
  }
  local function order(name)
    return (d.catalog:order(sc, name))
  end
  for n, t in ipairs(terms) do
    local pix = probe.indexes[1]
    pix.cols[n], pix.colls[n], pix.desc[n] = t.cid >= 0 and t.cid + 1, order(t.coll), t.desc
    pix.exprs[n] = t.expr
  end
  local built = index.build(session.realm, probe, nil, function(text, what)
    return planner.index_expr(session, def, text, what).f
  end)[1]
  local saved = st.idx
  local all = {}
  for i, ix in ipairs(saved) do
    all[i] = ix
  end
  all[#all + 1] = built
  st.idx = all
  local fine, err = pcall(index.fill, st, { [built] = true })
  if not fine then
    st.idx = saved
    index.fill(st, {}) -- the rows' numbers as they were
    error(err, 0)
  end
  session.journal:push(
    d.catalog:add_index(
      sc,
      def.name,
      s.name,
      s.unique == true,
      kind,
      terms,
      s.where_sql,
      s.nulls_not_distinct
    )
  )
  dbs:find(schema, def.name) -- the store takes the new definition
  inherit.added(session, schema, def.name)
  return 0
end

-- The databases DROP INDEX and REINDEX look in, unqualified: temp, then the current one.
local function index_schemas(session, schema)
  if schema then
    return { session.dbs:need_database(schema) }
  end
  return { "temp", session.dbs.current }
end

function run_drop_index(session, s)
  local dbs = session.dbs
  for _, schema in ipairs(index_schemas(session, s.schema)) do
    local d, sc = dbs:unit_of(schema)
    local found = d.catalog and d.catalog:find_index(sc, s.name)
    if found then
      if found.origin ~= "c" then
        E.raise("ERROR", "index associated with UNIQUE or PRIMARY KEY constraint cannot be dropped")
      elseif dbs:readonly_schema(schema) then
        E.raise("READONLY", "attempt to write a readonly database")
      end
      session.journal:push(d.catalog:remove_index(sc, found.name))
      return 0
    end
  end
  if s.if_exists then
    return 0
  end
  E.raise("ERROR", "no such index: %s", (s.schema and (s.schema .. ".") or "") .. s.name)
end

-- REINDEX [[db.]name] (build.c sqlite3Reindex): a collation, a table or an index. flatql's
-- indexes are made from the rows whenever a table is read, so there is nothing to rebuild:
-- the name is checked.
function run_reindex(session, s)
  if not s.name then
    return 0
  end
  local dbs = session.dbs
  local named = s.schema and s.schema .. "." .. s.name or s.name
  if pcall(collation.resolve, session, named) then
    return 0
  end
  for _, schema in ipairs(index_schemas(session, s.schema)) do
    local d, sc = dbs:unit_of(schema)
    if dbs:exists(schema, s.name) or (d.catalog and d.catalog:find_index(sc, s.name)) then
      return 0
    end
  end
  E.raise("ERROR", "unable to identify the object to be reindexed")
end

-- ANALYZE [db | [db.]table | [db.]index] (analyze.c sqlite3Analyze). SQLite gathers
-- statistics for its planner (sqlite_stat1); flatql's planner counts, when a query runs,
-- the rows each index that fits would give (planner access_plan), so there is nothing to
-- gather: the name is checked.
local function run_analyze(session, s)
  if not s.name then
    return 0
  end
  local dbs = session.dbs
  if not s.schema and dbs:database(s.name) then
    return 0
  end
  for _, schema in ipairs(index_schemas(session, s.schema)) do
    local d, sc = dbs:unit_of(schema)
    if dbs:exists(schema, s.name) or (d.catalog and d.catalog:find_index(sc, s.name)) then
      return 0
    end
  end
  E.raise("ERROR", "no such table: %s", (s.schema and (s.schema .. ".") or "") .. s.name)
end

-- Databases (design 7.4) ----------------------------------------------------------------

local function writable_unit(session)
  if session.dbs.readonly then
    E.raise("READONLY", "attempt to write a readonly database")
  end
end

local function run_create_database(session, s)
  writable_unit(session)
  local undo = session.dbs:create_database(s.name, s.if_not_exists, s.path, s.charset, s.using)
  if undo then
    session.journal:push(undo)
  end
  return 0
end

local function run_drop_database(session, s, run)
  writable_unit(session)
  local found = session.dbs:database(s.name)
  if found then
    refuse_pending(session, found)
    -- Its functions other databases' objects call go with those (CASCADE), or stay.
    require("flatql.callers").drop_schema(session, found, s.cascade, run)
  end
  local undo = session.dbs:drop_database(s.name, s.if_exists)
  if undo then
    session.journal:push(undo)
  end
  return 0
end

-- CREATE SCHEMA (the standard's <schema definition>): a database, as CREATE DATABASE
-- makes, then its elements with the schema as theirs (PostgreSQL's schemacmds.c).
local dispatch
local function run_create_schema(session, s, param, autocommit)
  writable_unit(session)
  local dbs = session.dbs
  local key = dbs:database(s.name)
  -- (a subdirectory nobody recorded is taken, as CREATE DATABASE takes it)
  if key and (dbs.dirs[key] or {}).origin ~= "subdir" then
    if s.if_not_exists then
      require("flatql.declare").notify(
        session,
        "notice",
        'schema "%s" already exists, skipping',
        s.name
      )
      return 0
    end
    E.raise("ERROR", 'schema "%s" already exists', s.name)
  end
  -- (DEFAULT CHARACTER SET names one there is, or one of the schema's own elements)
  local own = false
  for _, el in ipairs(s.charset and s.elements or {}) do
    local _, name = require("flatql.charset").parts(s.charset)
    own = own or el.kind == "create_charset" and el.name:lower() == name:lower()
  end
  if s.charset and not own then
    require("flatql.usercharset").resolve(session, s.charset)
  end
  local made = { name = s.name, charset = s.charset }
  made.path = require("flatql.sqlpath").kept(s.path)
  run_create_database(session, made)
  for _, el in ipairs(s.elements) do
    if el.schema and el.schema:lower() ~= s.name:lower() then
      E.raise(
        "ERROR",
        "CREATE specifies a schema (%s) different from the one being created (%s)",
        el.schema,
        s.name
      )
    elseif el.temp then
      E.raise("ERROR", "cannot create temporary relation in non-temporary schema")
    end
    local c = {}
    for k, v in pairs(el) do
      c[k] = v
    end
    c.schema = s.name
    require("flatql.sqlpath").without(session, function()
      dispatch(session, c, param, nil, autocommit)
    end)
  end
  return 0
end

-- DROP SCHEMA: RESTRICT (the default) while the database holds anything, PostgreSQL's;
-- CASCADE drops it as DROP DATABASE does.
local function run_drop_schema(session, s, run)
  writable_unit(session)
  local dbs = session.dbs
  local declare = require("flatql.declare")
  for _, n in ipairs(s.names) do
    if not dbs:database(n) then
      if not s.if_exists then
        E.raise("ERROR", 'schema "%s" does not exist', n)
      end
      declare.notify(session, "notice", 'schema "%s" does not exist, skipping', n)
    else
      local objs = dbs:database_objects(n)
      if #objs > 0 and not s.cascade then
        E.raise("ERROR", "cannot drop schema %s because other objects depend on it", n)
      elseif #objs == 1 then
        declare.notify(session, "notice", "drop cascades to %s", objs[1])
      elseif #objs > 1 then
        declare.notify(session, "notice", "drop cascades to %d other objects", #objs)
      end
      run_drop_database(session, { name = n, cascade = s.cascade }, run)
    end
  end
  return 0
end

-- ATTACH: the file is an expression (attach.c), a parameter often.
local function run_attach(session, s, param)
  local cx = planner.context(session, nil, param)
  local v = planner.compile(s.file, cx).f({})
  if v == NULL or type(v) == "table" and not T.is_boxed(v) then
    E.raise("ERROR", "unable to open database: the file name must be text")
  end
  local path = type(v) == "table" and T.totext(v) or tostring(v)
  session.dbs:attach(path, s.name)
  return 0
end

-- Transactions (vdbe.c OP_AutoCommit, OP_Savepoint) ------------------------------------

-- The isolation level of the next transaction: SET TRANSACTION's (once), else the
-- session's (SET SESSION CHARACTERISTICS), else nil (the databases' default). Its READ
-- ONLY or READ WRITE the same way, into session.read_only (default: READ WRITE), and its
-- DIAGNOSTICS SIZE, into session.diagnostics_size (default: diagnostics.lua SIZE).
function M.take_level(session)
  local level = session.next_isolation
  session.next_isolation = nil
  session.sys_time = nil -- the transaction's time (sysversion.lua)
  local ro = session.next_read_only
  session.next_read_only = nil
  if ro == nil then
    ro = session.session_read_only
  end
  session.read_only = ro or nil
  session.diagnostics_size = session.next_diagnostics_size or session.session_diagnostics_size
  session.next_diagnostics_size = nil
  return level or session.session_isolation
end

-- The statements that start no transaction (9075-2 4.34.4), so that what SET TRANSACTION said is
-- for the one after them: a session's, a PRAGMA.
local NO_TRANSACTION = {
  set_session = true,
  set_isolation = true,
  set_constraints = true,
  use = true,
  pragma = true,
  attach = true,
  detach = true,
}

-- What SET TRANSACTION said, kept from a statement that starts none; the function that puts it
-- back when the statement has run (res: its result): for a PREPARE its text tells.
local function next_modes(session, s)
  local level, ro = session.next_isolation, session.next_read_only
  local size = session.next_diagnostics_size
  if level == nil and ro == nil and size == nil then
    return nil
  end
  local none = NO_TRANSACTION[s.kind] or s.kind == "declare_cursor" and s.statement ~= nil
  if none then
    session.next_isolation, session.next_read_only, session.next_diagnostics_size = nil, nil, nil
  elseif s.kind ~= "prepare" then
    return nil
  end
  return function(res)
    local st = res and res.prepared
    if none or st and (st.kind == "begin" or NO_TRANSACTION[st.kind]) then
      session.next_isolation, session.next_read_only = level, ro
      session.next_diagnostics_size = size
    end
  end
end

-- Whether a db:transaction() is running: its savepoint is a frame SQL cannot end.
local function in_lua_transaction(session)
  for _, sp in ipairs(session.savepoints) do
    if sp.frame then
      return true
    end
  end
  return false
end

-- A transaction begins (BEGIN, or SAVEPOINT outside one).
local function start(session, level, mode)
  local ok, err = pcall(session.dbs.begin, session.dbs, level, mode)
  if not ok then
    session.dbs:finish()
    error(err, 0)
  end
  local journal = session.journal
  journal.depth = journal.depth + 1
  session.tx = { mark = journal:mark(), level = level, mode = mode }
end

-- After COMMIT / ROLLBACK AND CHAIN (the standard's T261): a transaction begins as the one
-- that ended was (its isolation level, access mode, diagnostics size).
local function chained(session, s, run)
  if not s.chain then
    return run()
  end
  local tx, ro, size = session.tx, session.read_only, session.diagnostics_size
  run()
  start(session, tx.level, tx.mode)
  session.read_only, session.diagnostics_size = ro, size
end

-- A DIAGNOSTICS SIZE: at least one condition (9075-2 17.1, 17.2).
local function check_size(s)
  if s.diagnostics_size and s.diagnostics_size < 1 then
    E.raise("ERROR", "invalid condition number")
  end
end

-- The transaction ends: committed (on a failure, a deferred constraint's too, everything is
-- undone and the error raised: the transaction is over either way, 9075-2 4.18.2) or
-- rolled back.
local function finish(session, keep)
  local tx = session.tx
  local journal = session.journal
  session.tx, session.savepoints = nil, {}
  journal.depth = journal.depth - 1
  if keep then
    local ok, err = pcall(M.commit, session, tx.mark)
    session.dbs:finish()
    cursor.ended(session, ok)
    if not ok then
      error(err, 0)
    end
    journal:release(tx.mark)
  else
    session.fk_deferred, session.defer_fks, session.fk_periods = nil, nil, nil
    session.uq_pending, session.uq_later, session.assertions_due = nil, nil, nil
    session.constraint_modes, session.fk_counted = nil, nil
    journal:rollback(tx.mark)
    med.aborted(session)
    session.dbs:finish()
    cursor.ended(session, false)
  end
end

-- The savepoint of that name, the latest first, not looking past a db:transaction(), nor the
-- start of a CALL with a savepoint level of its own (T272); a ROLLBACK TO (back) not past
-- the start of a BEGIN ATOMIC (9075-2 17.8 GR 3 c).
local function savepoint(session, name, back)
  local sps = session.savepoints
  local key = name:lower()
  for i = #sps, 1, -1 do
    if sps[i].frame or sps[i].level or back and sps[i].atomic then
      break
    elseif sps[i].name == key then
      return i
    end
  end
  E.raise("ERROR", "no such savepoint: %s", name)
end

local function level_of(name)
  return databases.isolation_level(name)
end

local CONTROL = {}

function CONTROL.begin(session, s)
  if session.journal.depth > 0 then
    E.raise("ERROR", "cannot start a transaction within a transaction")
  end
  check_size(s)
  local level = M.take_level(session)
  level = s.isolation and level_of(s.isolation) or level
  if s.read_only ~= nil then
    session.read_only = s.read_only or nil -- BEGIN / START TRANSACTION READ ONLY
  end
  session.diagnostics_size = s.diagnostics_size or session.diagnostics_size
  start(session, level, s.mode)
end

function CONTROL.commit(session, s)
  if session.journal.depth == 0 then
    E.raise("ERROR", "cannot commit - no transaction is active")
  elseif in_lua_transaction(session) then
    E.raise("ERROR", "cannot commit inside db:transaction()")
  end
  chained(session, s, function()
    finish(session, true)
  end)
end

function CONTROL.rollback(session, s)
  if session.journal.depth == 0 then
    E.raise("ERROR", "cannot rollback - no transaction is active")
  elseif in_lua_transaction(session) then
    E.raise("ERROR", "cannot rollback inside db:transaction()")
  end
  chained(session, s, function()
    finish(session, false)
  end)
end

function CONTROL.savepoint(session, s)
  -- (In a procedure's body the CALL's transaction runs, if it has one of its own.)
  local starts = session.journal.depth == 0 and not session.body_cursors
  if starts then
    start(session, M.take_level(session))
  end
  local sps = session.savepoints
  sps[#sps + 1] = { name = s.name:lower(), mark = session.journal:mark(), starts = starts }
  med.savepoint(session, "savepoint", s.name:lower())
end

function CONTROL.release(session, s)
  local i = savepoint(session, s.name)
  local sps = session.savepoints
  local starts = sps[i].starts
  if starts and session.body_cursors then
    E.raise("ERROR", "a procedure cannot RELEASE the savepoint that began the transaction")
  end
  local kept = {} -- the starts of CALLs
  for k = #sps, i, -1 do
    if not sps[k].name then
      table.insert(kept, 1, sps[k])
    end
    sps[k] = nil
  end
  for _, sp in ipairs(kept) do
    sps[#sps + 1] = sp
  end
  cursor.released(session)
  med.savepoint(session, "release", s.name:lower())
  if starts then
    finish(session, true) -- the savepoint that began the transaction commits it
  end
end

function CONTROL.rollback_to(session, s)
  local i = savepoint(session, s.name, true)
  local sps = session.savepoints
  -- A wrapper is told ROLLBACK TO (below), not aborted, for what the journal undoes.
  session.fdw_rolling_to = true
  local ok, err = pcall(session.journal.rollback, session.journal, sps[i].mark)
  session.fdw_rolling_to = nil
  if not ok then
    error(err, 0)
  end
  for k = #sps, i + 1, -1 do
    sps[k] = nil
  end
  cursor.rolled_back_to(session, i)
  med.savepoint(session, "rollback_to", s.name:lower())
end

-- A procedure's body begins: what its savepoints are kept apart by, or nil when it is one
-- statement that shares its caller's (OLD SAVEPOINT LEVEL, no BEGIN ATOMIC).
local function enter_body(session, level, atomic)
  if level or atomic then
    local sps = session.savepoints
    local sp = { level = level, atomic = true }
    sps[#sps + 1] = sp
    return sp
  end
  return nil
end

-- It ends: its savepoints are destroyed.
local function leave_body(session, sp)
  local sps = session.savepoints
  for k = #sps, 1, -1 do
    local last = sps[k]
    sps[k] = nil
    if last == sp then
      break
    end
    med.savepoint(session, "release", last.name)
  end
  cursor.released(session)
end

-- SAVEPOINT, RELEASE and ROLLBACK TO in a procedure's body.
local function body_savepoint(session, s)
  if (session.trig_depth or 0) > 0 then
    E.raise("ERROR", "savepoints cannot be used in a procedure called by a trigger")
  end
  CONTROL[s.kind](session, s)
  return { changes = 0 }
end

-- SET CONSTRAINTS ALL | names DEFERRED | IMMEDIATE (the standard's F721; PostgreSQL's
-- AfterTriggerSetState): the modes of the transaction's deferrable constraints, by name (a
-- constraint's CONSTRAINT name, a PRIMARY KEY's or UNIQUE's index name, else the name made
-- for one without, catalog.constraints_of) or all of them,
-- until it ends (journaled: a ROLLBACK TO restores them). Made IMMEDIATE, what they
-- deferred is checked now. Outside a transaction it does nothing (PostgreSQL warns).
function CONTROL.set_constraints(session, s)
  local lower = string.lower
  if session.journal.depth == 0 then
    require("flatql.declare").notify(
      session,
      "warning",
      "SET CONSTRAINTS can only be used in transaction blocks"
    )
    return
  end
  local dbs = session.dbs
  -- The foreign keys named ({ schema, table, fk = its name }), and the names set: a
  -- PRIMARY KEY's or UNIQUE's mode is kept under its index's name.
  local found, set, made = {}, {}, false
  for _, n in ipairs(s.names or {}) do
    local l = lower(n.name)
    local any, able = false, false
    local schemas = n.schema and { n.schema } or { "temp", dbs.current or "main" }
    for _, schema in ipairs(schemas) do
      local cat, sc
      if schema == "temp" then
        cat, sc = dbs.catalog, "temp"
      else
        local unit
        unit, sc = dbs:unit_of(schema)
        cat = unit.catalog
      end
      for _, row in ipairs(cat.rows.constraints) do
        if row[1] == sc and row[4] == "f" and row[3] ~= NULL and lower(row[3]) == l then
          any = true
          if row[12] == true or row[12] == false then
            able = true
            found[#found + 1] = { schema = schema, table = row[2], row = row }
          end
        end
      end
      for _, row in ipairs(cat.rows.indexes) do
        local cname = row[12] ~= nil and row[12] ~= NULL and lower(tostring(row[12]))
        if row[1] == sc and (lower(row[4]) == l or cname == l) then
          any = true
          able = able or row[11] ~= NULL
          set[lower(row[4])] = true
        end
      end
    end
    for _, schema in ipairs(schemas) do
      local row = assertion.find(session, schema, n.name)
      if row then
        any, able = true, able or row[4] ~= NULL
      end
    end
    for _, schema in ipairs(any and {} or schemas) do
      local unit, sc = dbs:unit_of(schema)
      for _, tname in ipairs(unit.catalog:tables(sc)) do
        local def = unit.catalog:def(sc, tname)
        local c = def and not def.view and require("flatql.catalog").made_constraint(def, n.name)
        if c then
          any = true
          if c.fk and c.fk.deferrable then
            able, made = true, true
            found[#found + 1] = { schema = schema, table = def.name, row = c.fk.row }
            set[fkey.made_key(schema, def, c.fk)] = true
          elseif c.index and c.index.deferrable then
            able = true
            set[lower(c.index.name)] = true
          end
        end
      end
    end
    if not any then
      E.raise("ERROR", 'constraint "%s" does not exist', n.name)
    elseif not able then
      E.raise("ERROR", 'constraint "%s" is not deferrable', n.name)
    end
    set[l] = true
  end
  local old = session.constraint_modes
  local new = { all = s.names and old and old.all or nil, names = {} }
  new.made = s.names and (made or old and old.made) or nil -- a made name is among them
  if s.names then
    for k, v in pairs(old and old.names or {}) do
      new.names[k] = v
    end
    for n in pairs(set) do
      new.names[n] = s.mode
    end
  else
    new.all = s.mode
  end
  local mark = session.journal:mark()
  session.constraint_modes = new
  session.journal:push(function()
    session.constraint_modes = old
  end)
  if s.mode ~= "immediate" then
    return
  end
  -- What the constraints made immediate deferred: their keys now (as at COMMIT).
  -- One that does not hold fails the statement, which leaves the modes as they were.
  local ok, err = pcall(function()
    check_deferrable(session, false, true)
    fkey.check_periods(session, false)
    assertion.due(session, false)
    if (session.fk_deferred or 0) > 0 and not session.defer_fks then
      if not s.names then
        constraint.fail({ fkey = "any" }, "FOREIGN KEY constraint failed")
      end
      for _, f in ipairs(found) do
        local _, def = dbs:find(f.schema, f.table)
        local fks = def.fkeys or {}
        for i, fk in ipairs(fks) do
          if fk.row == f.row then
            for _, r in ipairs(fkey.check_rows(session, f.schema, { def }).rows) do
              if r[4] == #fks - i then
                constraint.fail({ def = def, item = fk }, "FOREIGN KEY constraint failed")
              end
            end
          end
        end
      end
    end
  end)
  if not ok then
    constraint.name(session, err)
    session.journal:rollback(mark)
    error(err, 0)
  end
end

-- SET CATALOG, SET SCHEMA, SET NAMES (9075-2 19.5 to 19.7): one catalog, flatql; charset.lua
-- has the character sets. SET TIME ZONE (19.4), SET PATH.
-- SET COLLATION (19.10): collation.lua.
local SESSION_NAMES =
  { catalog = "catalog", schema = "schema", names = "character set", collation = "collation" }
local function run_set_session(session, s, param)
  if s.what == "xml option" then
    session.xml_document = s.document -- (9075-14 16.1)
    T.xml_document = s.document
    session.dbs.gen = (session.dbs.gen or 0) + 1 -- prepared statements plan again
    return { changes = 0 }
  elseif s.what == "time zone" then
    -- (9075-2 19.4): LOCAL, no value: the zone it began with, UTC
    session.east = s.value
        and require("flatql.datetime").session_east(
          planner.value(s.value, planner.context(session, nil, param))
        )
      or 0
    T.east = session.east
    session.dbs.gen = (session.dbs.gen or 0) + 1 -- prepared statements plan again
    return { changes = 0 }
  end
  if s.what == "collation" and not s.value then
    collation.set(session, nil, s.charsets) -- SET NO COLLATION
    return { changes = 0 }
  end
  local v = planner.value(s.value, planner.context(session, nil, param))
  local text = type(v) == "string" and v:match("^%s*(.-)%s*$")
  if s.what == "transform group" then
    require("flatql.transform").set(session, v, s.type)
  elseif not text and s.what == "path" then
    E.raise("ERROR", "invalid schema name list specification: %s", tostring(v))
  elseif not text then
    E.raise(
      "ERROR",
      "invalid %s name: %s",
      SESSION_NAMES[s.what],
      v == NULL and "NULL" or tostring(v)
    )
  elseif s.what == "schema" then
    session.dbs:set_schema(text)
  elseif s.what == "path" then
    require("flatql.sqlpath").set(session, text)
  elseif s.what == "catalog" and text:gsub('^"(.*)"$', "%1"):lower() ~= "flatql" then
    E.raise("ERROR", 'invalid catalog name: "%s"', text)
  elseif s.what == "collation" then
    collation.set(session, text, s.charsets)
  elseif s.what == "names" then
    require("flatql.charset").set(session, text)
  end
  return { changes = 0 }
end

function CONTROL.set_isolation(session, s)
  local level = s.isolation and level_of(s.isolation)
  check_size(s)
  if s.scope == "session" then
    session.session_isolation = level or session.session_isolation
    if s.read_only ~= nil then
      session.session_read_only = s.read_only
    end
    session.session_diagnostics_size = s.diagnostics_size or session.session_diagnostics_size
  elseif session.journal.depth > 0 then
    E.raise("ERROR", "SET TRANSACTION sets the next transaction: run it before BEGIN")
  else
    session.next_isolation = level or session.next_isolation
    if s.read_only ~= nil then
      session.next_read_only = s.read_only
    end
    session.next_diagnostics_size = s.diagnostics_size or session.next_diagnostics_size
  end
end

-- The writes a read-only transaction takes (PostgreSQL's): those of a TEMP table's rows.
local ROW_WRITES = { insert = true, update = true, delete = true, merge = true, truncate = true }
local function temp_target(session, s)
  local k = s.kind
  if not ROW_WRITES[k] then
    return false
  end
  local list = k == "truncate" and s.tables or { { schema = s.schema, name = s.table } }
  for _, t in ipairs(list) do
    local ok, sc = pcall(session.dbs.find, session.dbs, t.schema, t.name)
    if not (ok and sc == "temp") then
      return false
    end
  end
  return true
end

-- PRAGMA (pragma.c): the ones flatql has; the others are refused.
local STD_TYPES = { ANY = true, BLOB = true, INT = true, INTEGER = true, REAL = true, TEXT = true }
local function on(v)
  local w = tostring(v):lower()
  return w == "1" or w == "on" or w == "yes" or w == "true"
end

-- sqlite3Atoi (util.c sqlite3GetInt32): a 32-bit integer's text (decimal, or 0x hex), else
-- 0 (PRAGMA user_version = x).
local function atoi(v)
  local z = tostring(v)
  local hex = z:match("^0[xX](%x+)$")
  if hex then
    hex = hex:gsub("^0+", "")
    local u = #hex <= 8 and tonumber(hex ~= "" and hex or "0", 16) or nil
    return (u and u < 2147483648) and u or 0
  end
  local sign, digits = z:match("^([+-]?)(%d+)")
  if not digits then
    return 0
  end
  digits = digits:gsub("^0+", "")
  if #digits > 10 then
    return 0
  end
  local n = tonumber(digits ~= "" and digits or "0")
  n = sign == "-" and -n or n
  if n > 2147483647 or n < -2147483648 then
    return 0
  end
  return n
end

-- The PRAGMAs that give rows, as SQLite's table has them (tool/mkpragmatab.tcl): their
-- columns (none: the PRAGMA's name), arg when they take an argument (Result1), schema
-- when a database may be named (SchemaOpt, SchemaReq). pragma_<name>() reads them
-- (M.pragma_function); PRAGMA pragma_list lists them with those that give none.
local PRAGMAS = {
  application_id = {},
  backup_keep = { schema = true },
  busy_timeout = { cols = { "timeout" } },
  cache_size = { schema = true },
  stream_size = { schema = true },
  work_mem = {},
  collation_list = { cols = { "seq", "name" } },
  compile_options = {},
  database_list = {}, -- flatql's columns (meta.lua)
  defer_foreign_keys = {},
  foreign_key_check = { cols = { "table", "rowid", "parent", "fkid" }, arg = true, schema = true },
  foreign_key_list = {
    cols = { "id", "seq", "table", "from", "to", "on_update", "on_delete", "match" },
    arg = true,
    schema = true,
  },
  flagging = {},
  foreign_keys = {},
  function_list = { cols = { "name", "builtin", "type", "enc", "narg", "flags" } },
  index_info = { cols = { "seqno", "cid", "name" }, arg = true, schema = true },
  index_list = {
    cols = { "seq", "name", "unique", "origin", "partial" },
    arg = true,
    schema = true,
  },
  index_xinfo = {
    cols = { "seqno", "cid", "name", "desc", "coll", "key" },
    arg = true,
    schema = true,
  },
  integrity_check = { arg = true, schema = true },
  isolation_level = {},
  pragma_list = { cols = { "name" } },
  quick_check = { arg = true, schema = true },
  recursive_triggers = {},
  table_info = {
    cols = { "cid", "name", "type", "notnull", "dflt_value", "pk" },
    arg = true,
    schema = true,
  },
  table_list = { arg = true }, -- flatql's columns (meta.lua)
  table_xinfo = {
    cols = { "cid", "name", "type", "notnull", "dflt_value", "pk", "hidden" },
    arg = true,
    schema = true,
  },
  user_version = {},
}
-- The PRAGMAs that give no rows (pragma_list only).
local PRAGMAS_NO_ROWS = { "optimize" }

-- An index by name (sqlite3FindIndex: temp, then the current database; or the one named):
-- its database and catalog row, or nil.
local function find_index(session, schema, name)
  local dbs = session.dbs
  for _, sc in ipairs(index_schemas(session, schema)) do
    local d, inner = dbs:unit_of(sc)
    local found = d.catalog and d.catalog:find_index(inner, name)
    if found then
      return d, inner, found
    end
  end
  return nil
end

-- PRAGMA index_list(t) (pragma.c PragTyp_INDEX_LIST): the table's indexes, the latest
-- first as SQLite keeps them (sqlite3CreateIndex puts a new one at the head).
local function index_list(session, s, names)
  local dbs = session.dbs
  local rows = { names = names, rows = {} }
  if s.value == nil then
    return rows
  end
  local ok, schema, def = pcall(dbs.find, dbs, s.schema, tostring(s.value))
  if not ok then
    if E.is(schema) and not E.is(schema, "ERROR") then
      error(schema, 0)
    end
    return rows -- no such table: no rows, as SQLite
  end
  local d, inner = dbs:unit_of(schema)
  if not d.catalog then
    return rows
  end
  local found = {}
  for _, row in ipairs(d.catalog.rows.indexes) do
    if row[1] == inner and type(row[2]) == "string" and row[2]:lower() == def.name:lower() then
      found[#found + 1] = row
    end
  end
  table.sort(found, function(a, b)
    return a[3] > b[3]
  end)
  for i, row in ipairs(found) do
    rows.rows[i] = { i - 1, row[4], row[5] == true and 1 or 0, row[6], row[7] == true and 1 or 0 }
  end
  return rows
end

-- PRAGMA index_info(i) and index_xinfo(i) (PragTyp_INDEX_INFO): its key's columns; xinfo
-- adds desc, coll and key (always 1: flatql's indexes hold no rowid after the key).
local function index_info(session, s, names, x)
  local rows = { names = names, rows = {} }
  if s.value == nil then
    return rows
  end
  local d, inner, found = find_index(session, s.schema, tostring(s.value))
  if not (d and found) then
    return rows
  end
  local cols = {}
  for _, row in ipairs(d.catalog.rows.index_columns) do
    if row[1] == inner and type(row[3]) == "string" and row[3]:lower() == found.name:lower() then
      cols[#cols + 1] = row
    end
  end
  table.sort(cols, function(a, b)
    return a[4] < b[4]
  end)
  for i, row in ipairs(cols) do
    if x then
      rows.rows[i] = { row[4], row[5], row[6], row[7] == true and 1 or 0, row[8], 1 }
    else
      rows.rows[i] = { row[4], row[5], row[6] }
    end
  end
  return rows
end

-- PRAGMA integrity_check / quick_check (pragma.c PragTyp_INTEGRITY_CHECK): each declared
-- table's rows against its NOT NULLs, its CHECKs and its types' lengths and ranges, which a
-- file's rows are not checked against when read; and the assertions. A key is checked when
-- the file is read (a duplicate fails the read), so quick_check is integrity_check. The
-- argument is a number of errors to stop at (default 100) or a table's name; the databases,
-- all of them or the one named.
local function integrity_check(session, s, name)
  local dbs = session.dbs
  local max, table_only = 100, nil
  if s.value ~= nil then
    local n = tonumber(s.value)
    if n and n == math.floor(n) then
      max = n > 0 and n or 100
    else
      local sc, def = dbs:find(s.schema, tostring(s.value))
      table_only = { schema = sc, def = def }
    end
  end
  local schemas
  if s.schema then
    schemas = { dbs:need_database(s.schema) }
  elseif table_only then
    schemas = { table_only.schema }
  else
    schemas = require("flatql.meta").databases(dbs)
  end
  local errors = {}
  local function report(msg)
    errors[#errors + 1] = { msg }
    return #errors >= max
  end
  for _, sc in ipairs(schemas) do
    if not dbs:is_system(sc) then
      local d, inner = dbs:unit_of(sc)
      local names = table_only and { table_only.def.name }
        or (d.catalog and d.catalog:tables(inner) or {})
      for _, tname in ipairs(names) do
        -- A file that fails to read (a type, a duplicate key, its syntax) is reported, as
        -- SQLite reports a page it cannot read, and the others still checked.
        local ok, _, def, st = pcall(dbs.find, dbs, sc, tname)
        if not ok then
          local e = _
          if not E.is(e) or e.code == "BUSY" or e.code == "BUSY_SNAPSHOT" then
            error(e, 0)
          end
          local where = e.file
              and (e.line and ("%s:%d: "):format(e.file, e.line) or (e.file .. ": "))
            or ""
          if report(("cannot read %s: %s%s"):format(tname, where, e.message)) then
            return { names = { name }, rows = errors }
          end
        elseif not def.view and not def.foreign and st and st.rows then
          local differs = d:schema_difference(inner, def, st)
          if
            differs
            and report(
              (
                st.book and "the notes of %s are not table %s: %s"
                or "the $schema of %s is not table %s: %s"
              ):format(st.file, def.name, differs)
            )
          then
            return { names = { name }, rows = errors }
          end
          local checks = planner.checks(session, def)
          for _, row in ipairs(st.rows) do
            for cid, c in ipairs(def.columns) do
              local why
              if c.notnull and row[cid] == NULL then
                why = ("NULL value in %s.%s"):format(def.name, c.name)
              else
                why = T.misfit(row[cid], c) -- too long, or beyond SMALLINT's range
                why = why and ("%s in %s.%s"):format(why, def.name, c.name)
              end
              if why and report(why) then
                return { names = { name }, rows = errors }
              end
            end
            if checks and checks(row, true) then
              if report(("CHECK constraint failed in %s"):format(def.name)) then
                return { names = { name }, rows = errors }
              end
            end
          end
          for _, why in ipairs(def.of_type and inherit.faults(session, st) or {}) do
            if report(why) then
              return { names = { name }, rows = errors }
            end
          end
          if checks and not assertion.holds(session, sc, def) then
            if report(("CHECK constraint failed in %s"):format(def.name)) then
              return { names = { name }, rows = errors }
            end
          end
        end
      end
      for _, aname in ipairs(table_only and {} or assertion.violated(session, sc)) do
        if report(('assertion "%s" violated'):format(aname)) then
          return { names = { name }, rows = errors }
        end
      end
    end
  end
  if #errors == 0 then
    errors[1] = { "ok" }
  end
  return { names = { name }, rows = errors }
end

-- PRAGMA function_list (PragTyp_FUNCTION_LIST): name, builtin, type (s scalar, w window
-- or aggregate), enc, narg (-1: any), flags (SQLITE_DETERMINISTIC 0x800 for a
-- deterministic one, SQLITE_INNOCUOUS 0x200000 for a built-in), one row per number of
-- arguments, by name.
local function function_list(session, names)
  local realm = session.realm
  local rows = {}
  local function add(fname, d, kind)
    local builtin = d.trusted and 1 or 0
    local flags = (d.deterministic and 0x800 or 0) + (d.trusted and 0x200000 or 0)
    local nargs = d.nargs
    local list = {}
    if type(nargs) == "table" then
      -- A list of counts (functions/: { 1, 2 }), or a set of them (window.lua's
      -- { [0] = true, [1] = true }).
      for k, v in pairs(nargs) do
        list[#list + 1] = type(v) == "number" and v or k
      end
      table.sort(list)
    else
      list[1] = nargs or -1
    end
    for _, n in ipairs(list) do
      rows[#rows + 1] = { fname, builtin, kind, "utf8", n, flags }
    end
  end
  for _, fname in ipairs(realm:names("functions")) do
    add(fname, realm:descriptor("functions", fname) or {}, "s")
  end
  -- Every aggregate is also a window function (SQLite's w: one with xValue).
  for _, fname in ipairs(realm:names("aggregates")) do
    add(fname, realm:descriptor("aggregates", fname) or {}, "w")
  end
  local window = require("flatql.window").BUILTIN
  for fname, d in pairs(window) do
    add(fname, { nargs = d.nargs, trusted = true }, "w")
  end
  table.sort(rows, function(a, b)
    if a[1] ~= b[1] then
      return a[1] < b[1]
    end
    return a[5] < b[5]
  end)
  return { names = names, rows = rows }
end

local function run_pragma(session, s)
  local dbs = session.dbs
  local name = s.name:lower()
  if s.schema then
    dbs:need_database(s.schema) -- unknown database x (pragma.c sqlite3TwoPartName)
  end
  if name == "optimize" then
    -- PRAGMA [db.]optimize [(mask)] (pragma.c): ANALYZE where it would help; nothing to do,
    -- as ANALYZE (run_analyze).
    if s.schema then
      dbs:need_database(s.schema)
    end
    return { changes = 0 }
  elseif name == "isolation_level" then
    if s.value == nil then
      return { names = { "isolation_level" }, rows = { { dbs.isolation } } }
    end
    local level = require("flatql.catalog").SETTINGS.isolation_level(s.value)
    if not level then
      E.raise("ERROR", "unknown isolation level %s", tostring(s.value))
    elseif dbs:readonly_schema("main") then
      E.raise("READONLY", "attempt to write a readonly database")
    end
    session.journal:push(dbs.catalog:set_setting("isolation_level", level))
    return { changes = 0 }
  elseif name == "backup_keep" then
    -- The backups of upgrades kept per extension (design 16.8), main's or the schema's.
    local schema = s.schema and dbs:need_database(s.schema) or "main"
    local d = dbs:unit_of(schema)
    if s.value == nil then
      return { names = { "backup_keep" }, rows = { { require("flatql.backup").keep(d) } } }
    end
    local n = require("flatql.catalog").SETTINGS.backup_keep(s.value)
    if not n then
      E.raise("ERROR", "backup_keep takes a number of backups, 0 or more")
    elseif dbs:readonly_schema(schema) then
      E.raise("READONLY", "attempt to write a readonly database")
    end
    session.journal:push(d.catalog:set_setting("backup_keep", n))
    return { changes = 0 }
  elseif name == "cache_size" then
    -- KiB of tables kept in memory (design 14.6): the schema's unit's (main's), for this
    -- session; 0: no limit.
    local d = dbs:unit_of(s.schema and dbs:need_database(s.schema) or "main")
    if s.value ~= nil then
      d:set_cache_size(s.value)
      d:shrink()
    end
    return { names = { "cache_size" }, rows = { { d.cache_kib or 0 } } }
  elseif name == "stream_size" then
    -- The bytes from which a table's file is read as a stream (design 14.7), as cache_size.
    local d = dbs:unit_of(s.schema and dbs:need_database(s.schema) or "main")
    if s.value ~= nil then
      d:set_stream_size(s.value)
    end
    return { names = { "stream_size" }, rows = { { d.stream_size } } }
  elseif name == "work_mem" then
    -- KiB of rows a statement keeps in memory (design 14.8): the session's.
    if s.value ~= nil then
      dbs:set_work_mem(s.value)
    end
    return { names = { "work_mem" }, rows = { { dbs.work_mem_kib } } }
  elseif name == "busy_timeout" then
    if s.value ~= nil then
      local n = tonumber(s.value)
      if not n then
        E.raise("ERROR", "busy_timeout takes a number of milliseconds")
      end
      ---@cast n number
      dbs.busy_timeout = n > 0 and math.floor(n) or 0
      for _, a in ipairs(dbs:attachments()) do
        a.dbs.busy_timeout = dbs.busy_timeout
      end
    end
    return { names = { "timeout" }, rows = { { dbs.busy_timeout or 0 } } }
  elseif name == "flagging" then
    -- Warnings for what is not the standard's SQL (F812, flagging.lua): for this session,
    -- off unless open's flagging option says otherwise.
    if s.value ~= nil then
      session.flagging = on(s.value) or nil
      return { changes = 0 }
    end
    return { names = { "flagging" }, rows = { { session.flagging and 1 or 0 } } }
  elseif name == "recursive_triggers" then
    -- Whether a trigger fires again within itself (and on REPLACE's deletes): for this
    -- session, off at first, as SQLite's.
    if s.value ~= nil then
      session.recursive_triggers = on(s.value) or nil
      return { changes = 0 }
    end
    return { names = { "recursive_triggers" }, rows = { { session.recursive_triggers and 1 or 0 } } }
  elseif name == "foreign_keys" then
    -- For this session (pragma.c PragTyp_FLAG): a no-op within a transaction, as SQLite's.
    if s.value == nil then
      return { names = { "foreign_keys" }, rows = { { fkey.enabled(session) and 1 or 0 } } }
    elseif session.journal.depth == 0 then
      session.foreign_keys = on(s.value)
    end
    return { changes = 0 }
  elseif name == "defer_foreign_keys" then
    -- Every key deferred until the transaction ends (pragma.c, SQLITE_DeferFKs).
    if s.value == nil then
      return { names = { "defer_foreign_keys" }, rows = { { session.defer_fks and 1 or 0 } } }
    end
    session.defer_fks = on(s.value) or nil
    return { changes = 0 }
  elseif name == "foreign_key_list" then
    if s.value == nil then
      return fkey.list({})
    end
    local ok, _, def = pcall(dbs.find, dbs, s.schema, tostring(s.value))
    if not ok then
      if E.is(_) and not E.is(_, "ERROR") then
        error(_, 0)
      end
      return fkey.list({})
    end
    return fkey.list(def)
  elseif name == "foreign_key_check" then
    local schema = s.schema and dbs:need_database(s.schema) or nil
    if s.value ~= nil then
      local sc, def = dbs:find(schema, tostring(s.value))
      return fkey.check_rows(session, sc, { def })
    end
    return fkey.check_rows(session, schema or dbs.current, nil)
  elseif name == "table_info" or name == "table_xinfo" then
    -- pragma.c:1222: table_xinfo has the hidden columns too (generated: 2 VIRTUAL, 3
    -- STORED), table_info does not, numbering the others without them.
    local xinfo = name == "table_xinfo"
    local rows = {}
    local names =
      { "cid", "name", "type", "notnull", "dflt_value", "pk", xinfo and "hidden" or nil }
    if s.value == nil then
      return { names = names, rows = rows }
    end
    local ok, schema, def = pcall(dbs.find, dbs, s.schema, tostring(s.value))
    if not ok then
      if E.is(schema) and not E.is(schema, "ERROR") then
        error(schema, 0)
      end
      return { names = names, rows = rows } -- no such table: no rows, as SQLite
    end
    if def.view then
      def = planner.view_def(session, schema, def) -- pragma.c:1231
    end
    local hidden = 0
    for cid, c in ipairs(def.columns) do
      local ty = c.type or ""
      if STD_TYPES[ty:upper()] then
        ty = ty:upper() -- a standard type's name, as SQLite keeps it (build.c:1629)
      end
      local h = c.generated and (c.generated.stored and 3 or 2) or c.hidden and 1 or 0
      if xinfo or h == 0 then
        rows[#rows + 1] = {
          cid - 1 - (xinfo and 0 or hidden),
          c.name,
          ty,
          c.declared_notnull and 1 or 0,
          c.default_sql or NULL,
          c.pk or 0,
          xinfo and h or nil,
        }
      else
        hidden = hidden + 1
      end
    end
    return { names = names, rows = rows }
  elseif name == "table_list" or name == "database_list" then
    local sql = "SELECT * FROM flatql." .. name
    local where, params = {}, {}
    if s.schema and name == "table_list" then
      where[#where + 1] = "schema = ?"
      params[#params + 1] = dbs:database(s.schema) or s.schema
    end
    if s.value ~= nil and name == "table_list" then
      where[#where + 1] = "name = ? COLLATE NOCASE" -- PRAGMA table_list(t): that table
      params[#params + 1] = tostring(s.value)
    end
    if #where > 0 then
      sql = sql .. " WHERE " .. table.concat(where, " AND ")
    end
    local q = require("flatql.parser").parse(sql)[1]
    local plan = planner.select(session, q, function(e)
      local v = params[e.index]
      if v == nil then
        return NULL
      end
      return v
    end)
    return { names = plan.names, rows = plan.run() }
  elseif name == "index_list" then
    return index_list(session, s, PRAGMAS.index_list.cols)
  elseif name == "index_info" or name == "index_xinfo" then
    return index_info(session, s, PRAGMAS[name].cols, name == "index_xinfo")
  elseif name == "integrity_check" or name == "quick_check" then
    return integrity_check(session, s, name)
  elseif name == "user_version" or name == "application_id" then
    -- SQLite's header values: flatql.settings' (the unit's, as the file's header is; its
    -- subdirectories share it); temp's are the session's.
    local schema = s.schema and dbs:need_database(s.schema) or "main"
    if schema == "temp" then
      local kept = session.temp_header or {}
      session.temp_header = kept
      if s.value == nil then
        return { names = { name }, rows = { { kept[name] or 0 } } }
      end
      local old = kept[name]
      kept[name] = atoi(s.value)
      session.journal:push(function()
        kept[name] = old
      end)
      return { changes = 0 }
    end
    local d = dbs:unit_of(schema)
    if s.value == nil then
      local v = require("flatql.catalog").int32(d.catalog:setting(name) or "0") -- "3.0": 3
      return { names = { name }, rows = { { tonumber(v) } } }
    elseif dbs:readonly_schema(schema) then
      E.raise("READONLY", "attempt to write a readonly database")
    end
    session.journal:push(d.catalog:set_setting(name, ("%d"):format(atoi(s.value))))
    return { changes = 0 }
  elseif name == "function_list" then
    return function_list(session, PRAGMAS.function_list.cols)
  elseif name == "collation_list" then
    local rows = {}
    for i, n in ipairs(session.realm:names("collations")) do
      local d = session.realm:descriptor("collations", n)
      rows[i] = { i - 1, (d and d.trusted) and n:upper() or n } -- BINARY, an extension's
    end
    return { names = PRAGMAS.collation_list.cols, rows = rows }
  elseif name == "pragma_list" then
    local list = {}
    for n in pairs(PRAGMAS) do
      list[#list + 1] = n
    end
    for _, n in ipairs(PRAGMAS_NO_ROWS) do
      list[#list + 1] = n
    end
    table.sort(list)
    local rows = {}
    for i, n in ipairs(list) do
      rows[i] = { n }
    end
    return { names = { "name" }, rows = rows }
  elseif name == "compile_options" then
    local rows = {}
    for i, o in ipairs(require("flatql.compileoptions")) do
      rows[i] = { o }
    end
    return { names = { "compile_options" }, rows = rows }
  end
  E.raise("UNSUPPORTED", "PRAGMA %s is not supported", s.name)
end

-- pragma_<name>(arg, schema): a PRAGMA that gives rows as a table-valued function
-- (pragma.c pragmaVtab): its columns, then the hidden arg and schema it takes; nil for a
-- name that is no such PRAGMA. It only reads: a PRAGMA's value is never set through it.
---@param fname string
---@return table?
function M.pragma_function(fname)
  local pname = fname:lower():match("^pragma_(.+)$")
  local p = pname and PRAGMAS[pname]
  if not p then
    return nil
  end
  local params = {}
  if p.arg then
    params[#params + 1] = "arg"
  end
  if p.schema then
    params[#params + 1] = "schema"
  end
  local columns = p.cols
  if not columns then
    if pname == "table_list" or pname == "database_list" then
      columns = {}
      for i, c in ipairs(require("flatql.meta").COMPUTED[pname]) do
        columns[i] = c[1]
      end
    else
      columns = { pname }
    end
  end
  return {
    name = fname,
    columns = columns,
    params = params,
    trusted = true,
    rows = function(ctx, args)
      local s = { name = pname }
      local k = 1
      if p.arg then
        local a = args[k]
        if a ~= nil and a ~= NULL then
          s.value = a
        end
        k = k + 1
      end
      if p.schema then
        local sc = args[k]
        if sc ~= nil and sc ~= NULL then
          s.schema = T.totext(sc)
        end
      end
      local r = run_pragma(ctx._session, s)
      return r.rows or {}
    end,
  }
end

-- The statements changes() counts.
local WRITES_ROWS = { insert = true, update = true, delete = true, merge = true }

local WRITES = {
  insert = true,
  merge = true,
  truncate = true,
  comment = true,
  create_sequence = true,
  alter_sequence = true,
  drop_sequence = true,
  create_domain = true,
  alter_domain = true,
  drop_domain = true,
  create_type = true,
  alter_type = true,
  drop_type = true,
  create_collation = true,
  create_charset = true,
  drop_charset = true,
  create_translation = true,
  drop_translation = true,
  create_xmlschema = true,
  drop_xmlschema = true,
  create_cast = true,
  drop_cast = true,
  create_ordering = true,
  drop_ordering = true,
  create_transform = true,
  alter_transform = true,
  drop_transform = true,
  drop_collation = true,
  create_assertion = true,
  drop_assertion = true,
  create_matview = true,
  refresh_matview = true,
  drop_matview = true,
  update = true,
  delete = true,
  create_table = true,
  drop_table = true,
  create_view = true,
  drop_view = true,
  create_trigger = true,
  drop_trigger = true,
  create_index = true,
  drop_index = true,
  alter_table = true,
  create_database = true,
  drop_database = true,
  create_schema = true,
  drop_schema = true,
  create_routine = true,
  drop_routine = true,
  call = true,
  create_extension = true,
  drop_extension = true,
  alter_extension = true,
  restore_backup = true,
  create_fdw = true,
  alter_fdw = true,
  drop_fdw = true,
  create_server = true,
  alter_server = true,
  drop_server = true,
  create_user_mapping = true,
  alter_user_mapping = true,
  drop_user_mapping = true,
  drop_foreign_table = true,
  import_foreign_schema = true,
}

---A statement of CASCADE.
---@param session table
---@param s table
function M.cascade(session, s)
  dispatch(session, s, function()
    return NULL
  end)
end

-- What a write to a system table does as DDL (syswrite.lua).
local SYS_EXEC = {
  create_view = run_create_view,
  drop_view = run_drop_view,
  create_trigger = run_create_trigger,
  drop_trigger = M.drop_trigger,
  drop_table = run_drop_table,
  drop_index = run_drop_index,
  store_value = store_value,
  check_row = check_row,
}

-- The system table an INSERT, UPDATE or DELETE writes (flatql.columns...), or nil.
function system_target(session, s)
  local dbs = session.dbs
  if not (s.schema and s.schema:lower() == "flatql") and dbs.current ~= "flatql" then
    return nil -- every other statement: the check costs nothing
  end
  local ok, schema, def = pcall(dbs.find, dbs, s.schema, s.table)
  if ok and schema == "flatql" and def.system then
    local t = def.name
    if require("flatql.syswrite").WRITABLE[t] then
      return t
    end
  end
  return nil
end

-- Where a statement's error happened, when the error does not say.
local function located(res, s)
  if E.is(res) and not res.line then
    res.file, res.line, res.col = res.file or "<sql>", s.line, s.col
  end
  return res
end

-- A statement of a trigger's program (trigger.fire): its result is not kept.
local function no_param()
  return NULL
end
---Run a statement a level deeper, as a trigger's (trigger.nest: changes() and
---last_insert_rowid() kept): flatql_fdw's handler's statements on its server's database.
---Returns a SELECT's rows, else the statement's result.
---@param session table
---@param st table a parsed statement (with s.only, s.capture: flatql_fdw's)
---@param param fun(e: table): flatql.Value
function M.nested(session, st, param)
  local res
  trigger.nest(session, function()
    local k = st.kind
    if k == "select" then
      res = planner.select(session, st, param).run()
    elseif k == "insert" then
      res = run_insert(session, st, param)
    elseif k == "update" then
      res = run_update(session, st, param)
    else
      res = run_delete(session, st, param)
    end
  end)
  return res
end

trigger.exec = function(session, st)
  local k = st.kind
  if k == "select" then
    planner.select(session, st, no_param).run()
  elseif k == "merge" then
    counted(session, run_merge(session, st, no_param).changes)
  elseif k == "call" then
    return require("flatql.routine").run(session, st, no_param, function(x, param, cache)
      -- The procedure sees none of the trigger's NEW and OLD, nor its transition tables.
      local tr, ctes = session.trigger, session.ctes
      session.trigger, session.ctes = nil, nil
      local res = dispatch(session, x, param or no_param, cache, false)
      session.trigger, session.ctes = tr, ctes
      return res
    end)
  elseif st.ctes then -- the standard's form: a WITH before a write
    local fn = k == "insert" and run_insert or k == "update" and run_update or run_delete
    local res = planner.with_ctes(session, st.ctes, nil, fn, session, st, no_param)
    counted(session, res.changes)
  elseif k == "insert" then
    counted(session, run_insert(session, st, no_param).changes)
  elseif k == "update" then
    counted(session, run_update(session, st, no_param).changes)
  else
    counted(session, run_delete(session, st, no_param).changes)
  end
end

-- One statement run within M.run's statement frame (and a CREATE SCHEMA's elements).
---An INSERT, UPDATE or DELETE (a view's, rewritten on its table: instead_of).
function M.write(session, s, param)
  local k = s.kind
  local fn = k == "insert" and run_insert or k == "update" and run_update or run_delete
  return fn(session, s, param)
end

local STAGED = { update = update_statement, delete = delete_statement }
local PARTS = {
  insert = writing(insert_statement),
  update = writing(update_statement),
  delete = writing(delete_statement),
}

-- One table's write of several (viewjoin.lua): the rows an UPDATE or a DELETE changes found
-- and its values computed, before any is written; the function given writes them. The
-- standard's AFTER triggers fire when the statement of the view ends, in its frame.
local function stage(session, s, param)
  local schema, def = session.dbs:find(s.schema, s.table)
  if def.view then
    local cdef, cids = planner.view_def(session, schema, def), {}
    for _, a in ipairs(s.kind == "update" and s.set or {}) do
      cids[#cids + 1] = cdef.by_name[a.column:lower()]
    end
    local trigs = trigger.of(session, schema, def)
    local of = s.kind == "update" and cids or nil
    local fires = select(3, trigger.select(session, trigs, s.kind, cdef, of))
    if fires and s.kind ~= "insert" then
      return instead_of(session, s, param, schema, def, fires)
    end
    local viewwrite = require("flatql.viewwrite")
    local info = not fires
      and viewwrite.analyze(session, schema, def, s.one_table or s.kind == "insert")
    if info and info.item then
      return stage(session, viewwrite.rewrite(session, s, param, schema, def, info), param)
    elseif info then
      return M.stage_view(session, s, param, schema, def, info)
    end
  elseif not def.foreign and STAGED[s.kind] then
    local found, first = {}, {}
    for k, v in pairs(s) do
      first[k] = v
    end
    first.staging, first.returning = found, nil
    STAGED[s.kind](session, first, param)
    local n = {}
    for k, v in pairs(s) do
      n[k] = v
    end
    n.picked, n.only = found.vals and found, not found.vals and found.rows or nil
    n.where = nil
    s = n
  end
  return function()
    return PARTS[s.kind](session, s, param)
  end
end

---A write of a view of a join or a UNION ALL, staged (viewjoin.lua).
function M.stage_view(session, s, param, schema, vdef, info)
  local exec = {
    stage = stage,
    write = function(ses, n, par)
      return PARTS[n.kind](ses, n, par)
    end,
  }
  session.trig_depth = session.trig_depth or 0 -- rows are found again as they moved
  return require("flatql.viewjoin").stage(session, s, param, schema, vdef, info, exec)
end

-- A commit's actions on temporary tables (CREATE TEMP TABLE ... ON COMMIT DELETE ROWS |
-- DROP: the standard's F531, PostgreSQL's PreCommit_on_commit_actions): their rows deleted,
-- or the table dropped, in the transaction before it commits.
local function on_commit_actions(session)
  local list = session.on_commit
  if not list then
    return
  end
  local parser = require("flatql.parser")
  for key, a in pairs(list) do
    if not session.dbs:exists("temp", a.name) then
      list[key] = nil
    else
      local q = '"' .. a.name:gsub('"', '""') .. '"'
      -- (tablecmds.c PreCommit_on_commit_actions drops with DROP_CASCADE)
      local sql = a.action == "drop" and ("DROP TABLE temp." .. q .. " CASCADE")
        or ("DELETE FROM temp." .. q)
      if a.action == "drop" then
        list[key] = nil
      end
      for _, st in ipairs(parser.parse(sql)) do
        st.at_commit = true
        dispatch(session, st, no_param, nil, false)
      end
    end
  end
  if next(list) == nil then
    session.on_commit = nil
  end
end

-- The statements about SQL descriptor areas (descriptor.lua).
local DESCRIPTORS = {
  allocate_descriptor = true,
  deallocate_descriptor = true,
  get_descriptor = true,
  set_descriptor = true,
  describe = true,
  copy_descriptor = true,
  pipe_row = true,
}

function dispatch(session, s, param, cache, autocommit)
  if session.orderings then
    ordering.enter(session) -- (a statement of a body too: what a function reads may be other rows)
  end
  local k = s.kind
  if k == "select" or k == "insert" and s.select then
    -- FINAL | NEW | OLD TABLE (a change) in its FROM: the change first
    local now, changes = require("flatql.delta").prepare(session, s, param, function(change)
      return dispatch(session, change, param, nil, autocommit)
    end)
    if now then
      local res = dispatch(session, now, param, nil, autocommit)
      counted(session, changes)
      return res
    end
  end
  s = require("flatql.sqlpath").bind(session, s)
  local dbs = session.dbs
  local write = WRITES[k] or (k == "pragma" and s.value ~= nil) or (k == "vacuum" and not s.into)
  if session.read_only and WRITES[k] and not temp_target(session, s) then
    E.raise( -- PostgreSQL's 25006
      "ERROR",
      "cannot execute %s in a read-only transaction",
      (k:gsub("_", " "):upper())
    )
  end
  dbs:access(write or false)
  if k == "select" then
    local plan
    if cache and cache.plan and cache.gen == dbs:generation() then
      plan = cache.plan
    else
      plan = planner.select(session, s, param)
      if cache then
        cache.plan, cache.gen = plan, dbs:generation()
      end
    end
    if session.reading == param and plan.feed then
      -- What reads them one at a time (reading): a large result waits in a temporary file.
      local list = spill.list(spill.account(session), #plan.names)
      plan.feed(list.add)
      local rows, more = list.done()
      return { names = plan.names, rows = rows, more = more, last = plan.last }
    end
    return { names = plan.names, rows = plan.run(), last = plan.last }
  elseif k == "declare_cursor" then
    return cursor.declare(session, s, param)
  elseif k == "allocate_cursor" then
    if s.statement then
      return cursor.allocate_dynamic(session, s, param)
    end
    return require("flatql.routine").allocate(session, s)
  elseif k == "open_cursor" then
    return cursor.open(session, s, param)
  elseif k == "fetch" then
    if s.into then
      E.raise("ERROR", "FETCH ... INTO can only be used in a procedure's body")
    elseif s.into_descriptor then
      local into = require("flatql.descriptor").into(session, s.into_descriptor, param)
      return into(cursor.fetch(session, s, param))
    end
    return cursor.fetch(session, s, param)
  elseif DESCRIPTORS[k] then
    return require("flatql.descriptor").run(session, s, param)
  elseif k == "close_cursor" then
    return cursor.close(session, s, param)
  elseif k == "truncate" then
    return truncate_statement(session, s)
  elseif k == "create_sequence" or k == "alter_sequence" or k == "drop_sequence" then
    return result(require("flatql.sequence")[k:match("^(%a+)_")](session, s))
  elseif k == "create_assertion" or k == "drop_assertion" then
    return result(assertion[k:match("^(%a+)_")](session, s))
  elseif k == "create_domain" or k == "alter_domain" or k == "drop_domain" then
    return result(require("flatql.domain")[k:match("^(%a+)_")](session, s, function(st)
      dispatch(session, st, param, nil, autocommit)
    end))
  elseif k == "create_collation" then
    return result(collation.create(session, s))
  elseif k == "drop_collation" then
    return result(collation.drop(session, s, function(st)
      dispatch(session, st, param, nil, autocommit)
    end))
  elseif k == "create_charset" then
    return result(require("flatql.usercharset").create(session, s))
  elseif k == "drop_charset" then
    return result(require("flatql.usercharset").drop(session, s))
  elseif k == "create_translation" then
    return result(require("flatql.translation").create(session, s))
  elseif k == "drop_translation" then
    return result(require("flatql.translation").drop(session, s, function(st)
      dispatch(session, st, param, nil, autocommit)
    end))
  elseif k == "create_xmlschema" then
    return result(require("flatql.xmlschema").create(session, s))
  elseif k == "drop_xmlschema" then
    return result(require("flatql.xmlschema").drop(session, s, function(st)
      dispatch(session, st, param, nil, autocommit)
    end))
  elseif k == "create_type" then
    return result(distinct.create(session, s))
  elseif k == "alter_type" then
    return result(require("flatql.altertype").run(session, s))
  elseif k == "drop_type" then
    return result(distinct.drop(session, s, function(st)
      dispatch(session, st, param, nil, autocommit)
    end))
  elseif k == "create_cast" then
    return result(require("flatql.usercast").create(session, s))
  elseif k == "drop_cast" then
    return result(require("flatql.usercast").drop(session, s, function(st)
      dispatch(session, st, param, nil, autocommit)
    end))
  elseif k == "create_ordering" then
    return result(ordering.create(session, s))
  elseif k == "drop_ordering" then
    return result(ordering.drop(session, s, function(st)
      dispatch(session, st, param, nil, autocommit)
    end))
  elseif k == "create_transform" or k == "alter_transform" or k == "drop_transform" then
    return result(require("flatql.transform")[k:match("^%a+")](session, s))
  elseif k == "comment" then
    return result(require("flatql.comment").run(session, s))
  elseif k == "merge" then
    return run_merge(session, s, param)
  elseif k == "insert" or k == "update" or k == "delete" then
    local fn = k == "insert" and run_insert or k == "update" and run_update or run_delete
    local function go()
      if s.ctes then
        -- Its WITH clause: for its SELECT and subqueries (never its target table).
        return planner.with_ctes(session, s.ctes, nil, fn, session, s, param)
      end
      return fn(session, s, param)
    end
    local sys = system_target(session, s)
    if sys then
      return require("flatql.syswrite").run(session, s, sys, go, SYS_EXEC)
    elseif s.where and s.where.kind == "current_of" then
      return cursor.write(session, s, param, go)
    end
    return go()
  elseif k == "create_table" then
    return { changes = run_create_table(session, s, param) }
  elseif k == "drop_table" then
    return { changes = run_drop_table(session, s) }
  elseif k == "create_view" then
    return { changes = run_create_view(session, s) }
  elseif k == "drop_view" then
    return { changes = run_drop_view(session, s) }
  elseif k == "create_matview" or k == "refresh_matview" or k == "drop_matview" then
    local mv = require("flatql.matview")
    mv.exec = mv.exec
      or {
        create_schema = create_schema,
        check_tables = check_view_tables,
        create_table = run_create_table,
        drop_table = run_drop_table,
        refill = refill_matview,
      }
    local f = k == "create_matview" and mv.create
      or k == "refresh_matview" and mv.refresh
      or mv.drop
    return { changes = f(session, s) }
  elseif k == "create_trigger" then
    return { changes = run_create_trigger(session, s) }
  elseif k == "drop_trigger" then
    return { changes = M.drop_trigger(session, s) }
  elseif k == "create_index" then
    return { changes = run_create_index(session, s) }
  elseif k == "drop_index" then
    return { changes = run_drop_index(session, s) }
  elseif k == "reindex" then
    return { changes = run_reindex(session, s) }
  elseif k == "analyze" then
    return { changes = run_analyze(session, s) }
  elseif k == "alter_table" then
    local changes = require("flatql.alter").run(session, s, function(st)
      dispatch(session, st, param, nil, autocommit)
    end)
    return { changes = changes }
  elseif k == "vacuum" then
    return { changes = require("flatql.vacuum").run(session, s, param) }
  elseif k == "pragma" then
    return run_pragma(session, s)
  elseif k == "use" then
    dbs:use(s.name)
    return { changes = 0 }
  elseif k == "set_session" then
    return run_set_session(session, s, param)
  elseif k == "create_database" then
    return { changes = run_create_database(session, s) }
  elseif k == "drop_database" then
    return { changes = run_drop_database(session, s) }
  elseif k == "create_routine" then
    local schema = s.routine == "method" and require("flatql.method").schema(session, s)
      or s.schema and dbs:need_database(s.schema)
      or dbs.current
    dbs:holds(schema, s.routine)
    if dbs:readonly_schema(schema) then
      E.raise("READONLY", "attempt to write a readonly database")
    end
    return { changes = require("flatql.routine").create(session, s, schema) }
  elseif k == "get_diagnostics" then
    E.raise("ERROR", "GET DIAGNOSTICS can only be used in a procedure's body")
  elseif k == "drop_routine" then
    return {
      changes = require("flatql.routine").drop(session, s, function(st)
        dispatch(session, st, param, nil, autocommit)
      end),
    }
  elseif k == "call" then
    local null = function()
      return T.NULL
    end
    return require("flatql.routine").run(session, s, param, function(st, par, kept)
      return dispatch(session, st, par or null, kept, autocommit)
    end)
  elseif k == "prepare" or k == "deallocate" then
    return require("flatql.dynamic").run(session, s, param, function(st, par)
      return dispatch(session, st, par, nil, autocommit)
    end)
  elseif k == "savepoint" or k == "release" or k == "rollback_to" then -- (in a CALL)
    return body_savepoint(session, s)
  elseif k == "create_schema" then
    return { changes = run_create_schema(session, s, param, autocommit) }
  elseif k == "drop_schema" then
    return {
      changes = run_drop_schema(session, s, function(st)
        dispatch(session, st, param, nil, autocommit)
      end),
    }
  elseif k == "attach" then
    return { changes = run_attach(session, s, param) }
  elseif k == "detach" then
    dbs:detach(s.name, not autocommit)
    return { changes = 0 }
  elseif k == "create_extension" then
    return { changes = require("flatql.declare").create(session, s) }
  elseif k == "drop_extension" then
    return { changes = require("flatql.declare").drop(session, s) }
  elseif k == "alter_extension" then
    return { changes = require("flatql.declare").alter(session, s) }
  elseif require("flatql.med").KINDS[k] then
    return { changes = require("flatql.med").run(session, s) }
  elseif k == "restore_backup" then
    return { changes = require("flatql.backup").restore(session, s) }
  elseif k == "explain" then
    return run_explain(session, s, param)
  elseif k == "load" then
    -- For this handle only, not undone by ROLLBACK (as ATTACH): design 16.4.
    dbs.realm:enable(s.name, "session")
    return { changes = 0 }
  end
  error("unknown statement " .. tostring(k))
end

-- A statement run (M.run) in the session's time zone.
local function run_statement(session, s, param, cache, into)
  T.refresh_locale()
  session.now = nil -- a statement's own time (date.lua)
  if session.flagging then
    require("flatql.flagging").statement(session, s)
  end
  if session.trig_depth or session.moved or session.trig_rows then
    trigger.reset(session) -- what a statement that failed in a trigger left
  end
  if session.pinned then
    for st in pairs(session.pinned) do
      st.pinned = nil -- a statement failed in the triggers of a REPLACE (pinned)
    end
    session.pinned = nil
  end
  -- A subquery that reads no outer row is computed once per statement (planner rows_of).
  -- calls an error left (routine.lua frames), and a procedure's parameters
  session.routine_frames, session.routine_body, session.diagnostics = nil, nil, nil
  session.body_cursors = nil
  local runs = session.runs -- a number, unless a statement failed in a run of its own
  session.runs = (type(runs) == "number" and runs or 0) + 1
  session.statement = (session.statement or 0) + 1 -- (what a routine or a trigger runs is of it)
  local k = s.kind
  local control = CONTROL[k]
  if control then
    ordering.enter(session)
    local ok, res = pcall(control, session, s)
    if not ok then
      constraint.name(session, res)
      error(located(res, s), 0)
    end
    return { changes = 0 }
  end
  local journal = session.journal
  local dbs = session.dbs
  local autocommit = journal.depth == 0
  local put_back = autocommit and next_modes(session, s)
  if k == "vacuum" and not autocommit then
    error(located(E.new("ERROR", "cannot VACUUM from within a transaction"), s), 0)
  end
  if autocommit then
    -- An upgrade holds EXCLUSIVE (design 16.7 step 2).
    local mode = k == "alter_extension" and "exclusive" or nil
    local ok, err = pcall(dbs.begin, dbs, M.take_level(session), mode)
    if put_back and k ~= "prepare" then
      put_back()
    end
    if not ok then
      dbs:finish()
      error(located(err, s), 0)
    end
  else
    dbs:statement()
  end
  local mark = journal:mark()
  session.fk_stmt = nil
  session.top_writer = nil
  -- The savepoints, as a CALL that fails leaves them: a procedure may RELEASE one.
  local savepoints = k == "call" and {} or nil
  for i, sp in ipairs(savepoints and session.savepoints or {}) do
    savepoints[i] = sp
  end
  assertion.reset(session)
  ordering.enter(session)
  local defines = session.flagging
    and (k == "create_schema" or require("flatql.routine").SCHEMA_STATEMENTS[k])
  local defined = defines and require("flatql.typeflag").defined(session)
  local ok, res = pcall(dispatch, session, s, param, cache, autocommit)
  if ok and defined then
    pcall(require("flatql.typeflag").definitions, session, defined)
  end
  if ok and put_back and k == "prepare" then
    put_back(res)
  end
  if ok and into then -- (EXECUTE ... INTO: part of the statement)
    ok, res = pcall(into, res)
  end
  if ok or (E.is(res) and res.resolve == "fail") then
    -- Violations of immediate foreign keys left by the statement (vdbe.c OP_FkCheck),
    -- what FAIL keeps too (vdbeaux.c sqlite3VdbeHalt); outside a transaction, of deferred
    -- ones too.
    local fok, ferr = true, nil
    if session.trig_rows then
      fok, ferr = pcall(trigger.finish_failed, session)
    end
    if fok then
      fok, ferr = pcall(fkey.check, session, true, autocommit)
    end
    if fok then
      fok, ferr = pcall(check_deferrable, session, autocommit)
    end
    if fok then
      fok, ferr = pcall(assertion.check, session, autocommit)
    end
    if not fok then
      ok, res = false, ferr --[[@as table]]
    end
  end
  session.fk_stmt = nil
  -- A constraint failing under FAIL keeps the statement's earlier rows (insert.c OE_Fail).
  local keep = ok or (E.is(res) and res.resolve == "fail")
  if keep and autocommit then
    -- Outside a transaction a statement is one: its changes reach the files now.
    local cok, cerr = pcall(on_commit_actions, session)
    if cok then
      cok, cerr = pcall(med.pre_commit, session)
    end
    if cok then
      cok, cerr = pcall(dbs.commit, dbs)
    end
    if not cok then
      journal:rollback(mark)
      med.aborted(session)
      pcall(dbs.invalidate, dbs) -- failing, it is tried again at the next
      dbs:finish()
      error(cerr, 0)
    end
    med.committed(session)
  end
  if WRITES_ROWS[k] then
    if ok then
      counted(session, res.changes)
    elseif keep then
      local w = session.top_writer -- FAIL: the rows before the failure
      counted(session, w and w.n or 0)
    else
      session.n_changes = 0 -- sqlite3VdbeHalt: a statement undone changed nothing
    end
  end
  session.top_writer = nil
  if not ok then
    constraint.name(session, res)
  end
  if savepoints and (autocommit or not keep) then
    session.savepoints = savepoints
  end
  if not keep then
    journal:rollback(mark)
    if autocommit then
      session.fk_counted, session.fk_periods = nil, nil
      med.aborted(session)
      dbs:finish()
    elseif E.is(res) and res.resolve == "rollback" and not in_lua_transaction(session) then
      finish(session, false) -- OR ROLLBACK: the transaction ends (db:transaction's: ABORT)
    end
    error(located(res, s), 0)
  end
  if autocommit then
    dbs:finish()
    session.fk_deferred, session.fk_counted, session.fk_periods = nil, nil, nil
    session.uq_pending, session.uq_later = nil, nil
    if k ~= "pragma" then
      session.defer_fks = nil -- until a transaction ends (vdbeaux.c sqlite3VdbeHalt)
    end
  end
  journal:release(mark)
  if not ok then
    error(located(res, s), 0)
  end
  if session.dbs.realm.notices[1] then
    require("flatql.declare").flush(session)
  end
  return res
end

-- A result's rows as the caller sees them: their TIMESTAMPTZ values with the text of the zone the
-- statement ran in (the rows may be a table's own: copied).
local function shown(row)
  local copy
  for j = 1, #row do
    if T.zone_kind(row[j]) == "point" then
      if not copy then
        copy = {}
        for k = 1, #row do
          copy[k] = row[k]
        end
      end
      copy[j] = require("flatql.datetime").shown(row[j])
    end
  end
  return copy or row
end

local function show(res)
  if type(res) ~= "table" then
    return res
  end
  for i, row in ipairs(res.rows or {}) do
    res.rows[i] = shown(row)
  end
  local more, east = res.more, T.east
  if more then -- (read after the statement)
    res.more = function()
      local row = more()
      if row then
        local now = T.east
        T.east = east
        row = shown(row)
        T.east = now
      end
      return row
    end
  end
  return res
end

---Run one statement. A SELECT (and a PRAGMA that gives a value) returns { names =
---{...}, rows = { {values}... } }; any other statement { changes = n }, an INSERT, UPDATE
---or DELETE with RETURNING both (its rows given once every change is done). A failure undoes
---the statement and raises. Outside a transaction (BEGIN, SAVEPOINT, db:transaction) a
---statement is one, committed when it ends.
---cache: a table of the statement's own where a SELECT keeps its plan, used again while
---nothing it depends on changed (Dbs:generation); param must then read the values of
---each run (a prepared statement's).
---@param session table { dbs, realm, journal, savepoints }
---@param s table a parsed statement
---@param param fun(e: table): flatql.Value the value of a parameter
---@param cache table?
---@param into (fun(res: table): table)? what takes the rows it gives
---@return table
function M.run(session, s, param, cache, into)
  -- What a program runs (host): the transform groups its values and its rows pass by, or true.
  local host = session.host
  session.host = nil
  -- Whether the caller takes the rows one at a time (M.program): of this statement only, known by
  -- its param (what it runs in turn needs lists).
  local reading = session.reading
  local mine = reading == true and s.kind == "select"
  session.reading = nil
  local transforms = type(host) == "table" and host or nil
  if transforms and s.kind ~= "execute" and s.kind ~= "execute_immediate" then
    local transform = require("flatql.transform")
    cache = cache or {}
    param = transform.param(session, transforms, s, param, cache)
    into = into
      or function(res)
        local own = res.transforms -- (a dynamic cursor's)
        return transform.rows(session, own == nil and transforms or own, res)
      end
  end
  if s.kind == "execute" or s.kind == "execute_immediate" then
    -- What a CALL left that failed (run_statement): the names here are the session's.
    session.routine_frames, session.routine_body, session.body_cursors = nil, nil, nil
    if session.flagging then
      require("flatql.flagging").statement(session, s)
    end
    local ok, res = pcall(
      require("flatql.dynamic").execute,
      session,
      s,
      param,
      function(st, p, plans, to, groups)
        session.host = host and groups or nil -- (its own: those it was prepared with)
        return M.run(session, st, p, plans, to)
      end
    )
    if not ok then
      error(located(res, s), 0)
    end
    return res
  end
  local before = T.east
  local xml_before = T.xml_document
  T.east, T.xml_document = session.east or 0, session.xml_document or false
  if session.collation or s.session_coll then
    collation.mark(session, s)
  end
  if session.charset or s.session_set then
    require("flatql.charset").mark(session, s)
  end
  local values = require("flatql.rowvalue")
  local orderings = values.orderings
  -- (one run in another, by a program or an extension's function, lets go of its own only)
  local outside, mem = session.hashed, session.mem
  session.hashed, session.mem = nil, nil
  session.reading = mine and not into and param or nil
  local ok, res = pcall(run_statement, session, s, param, cache, into)
  session.reading = reading ~= true and reading or nil
  values.orderings = orderings
  if session.hashed then -- (the plan is kept, its joins' hashes and subqueries' rows are not)
    for st in pairs(session.hashed) do
      st.hash = nil
      if st.release then
        st.release()
      end
    end
  end
  if session.mem then
    spill.close(session.mem)
  end
  session.hashed, session.mem = outside, mem
  if ok and (T.east ~= 0 or before ~= 0) then
    show(res)
  end
  T.east, T.xml_document = before, xml_before
  if not ok then
    error(res, 0)
  end
  return res
end

---Run a statement of a program, to which its rows go and which gives its parameters: values of
---user-defined types pass by the session's transform groups (transform.lua).
---@param session table
---@param s table
---@param param fun(e: table): flatql.Value
---@param cache table?
---@param transforms table|true|nil a prepared statement's, true for none; nil: those there are
---@param reading boolean? the caller takes a SELECT's rows one at a time: those of a large result
---  are then given by the result's `more`, not a list in `rows`
---@return table
function M.program(session, s, param, cache, transforms, reading)
  session.host = transforms or session.transforms or true
  session.reading = reading
  return M.run(session, s, param, cache)
end

require("flatql.routine").savepoints = { enter = enter_body, leave = leave_body }

-- DROP FOREIGN TABLE drops a table's triggers as DROP TABLE does (med.lua).
med.drop_triggers = drop_triggers_of
med.create_table = function(session, s)
  run_create_table(session, s, no_param)
end

---Commit what the transaction changed (db:transaction's end); on a failure undo back to
---mark and read the files again.
function M.commit(session, mark)
  local ok, err = pcall(on_commit_actions, session)
  if ok then
    ok, err = pcall(fkey.check, session, false, true)
  end
  if ok then
    ok, err = pcall(check_deferrable, session, true)
  end
  if ok then
    ok, err = pcall(assertion.due, session, true)
  end
  session.fk_deferred, session.defer_fks, session.constraint_modes = nil, nil, nil
  session.uq_pending, session.uq_later, session.assertions_due = nil, nil, nil
  session.fk_periods = nil
  if ok then
    ok, err = pcall(med.pre_commit, session)
  end
  if ok then
    ok, err = pcall(session.dbs.commit, session.dbs)
  end
  if not ok then
    constraint.name(session, err)
    session.fk_counted = nil
    session.journal:rollback(mark)
    med.aborted(session)
    pcall(session.dbs.invalidate, session.dbs)
    error(err, 0)
  end
  session.fk_counted = nil
  med.committed(session)
end

return M
