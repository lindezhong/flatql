-- System-versioned tables (the standard's T180; 9075-2 4.15.2.2, 11.3, 15.7, 15.13): a table with
-- PERIOD FOR SYSTEM_TIME (s, e), whose columns GENERATED ALWAYS AS ROW START | ROW END say when
-- each row was current. WITH SYSTEM VERSIONING it keeps the rows an UPDATE or a DELETE takes away,
-- each ending at the transaction's time.
--
-- def.sysperiod (catalog.lua) = { from, to (cids), mark }: mark is the cid of the hidden column
-- `_flatql_history` of a versioned table, FALSE in a current row and TRUE in an old version, both
-- in the table's own file. In memory they are apart: st.rows has the current rows, st.history the
-- old versions (split, below), so that only FOR SYSTEM_TIME looks at the latter.
local M = {}

local E = require("flatql.error")
local T = require("flatql.types")

local NULL = T.NULL

---What names of hidden columns start with: reserved.
M.PREFIX = "_flatql_"
---The column of a versioned table that says whether a row is an old version.
M.MARK = "_flatql_history"

---Refuse a new column of a reserved name.
---@param name string
function M.check_name(name)
  if name:sub(1, #M.PREFIX):lower() == M.PREFIX then
    E.raise("ERROR", "column name reserved for internal use: %s", name)
  end
end

local TIMES = { DATE = true, TIMESTAMP = true, TIMESTAMPTZ = true }

-- The digits of a second a column keeps.
local function digits(col)
  return tonumber((col.type or ""):match("%((%d+)%)")) or 6
end

---A column definition of the mark, as the parser's.
---@return table
function M.mark_column()
  return {
    name = M.MARK,
    type = "BOOLEAN",
    notnull = true,
    autoincrement = false,
    hidden = true,
  }
end

---Check what a CREATE TABLE or an ALTER TABLE says of the system's period (11.3 SR 2, 11.4 SR 6):
---its columns, and that each such column is the period's.
---@param s table { name, temp?, foreign?, columns, periods?, versioning? }
---@return table? period the parser's PERIOD FOR SYSTEM_TIME
function M.check(s)
  local per
  for _, p in ipairs(s.periods or {}) do
    if p.system then
      if per then
        E.raise("ERROR", 'table "%s" has more than one SYSTEM_TIME period', s.name)
      end
      per = p
    end
  end
  if s.versioning and not per then
    E.raise("ERROR", "WITH SYSTEM VERSIONING needs a PERIOD FOR SYSTEM_TIME")
  elseif per and (s.temp or s.foreign) then
    E.raise("ERROR", "a %s table has no periods", s.temp and "temporary" or "foreign")
  end
  local by_name = {}
  for _, c in ipairs(s.columns) do
    by_name[c.name:lower()] = c
    if c.system and (c.default or c.default_sql or c.generated or c.identity) then
      E.raise("ERROR", 'column "%s" has two ways to get its value', c.name)
    elseif c.system then
      local want = per and (c.system == "start" and per.from or per.to)
      if not want or want:lower() ~= c.name:lower() then
        E.raise(
          "ERROR",
          'column "%s" is GENERATED ALWAYS AS ROW %s but not of a PERIOD FOR SYSTEM_TIME',
          c.name,
          c.system:upper()
        )
      end
    end
  end
  if not per then
    return nil
  end
  if by_name.system_time then
    E.raise("ERROR", 'the period "SYSTEM_TIME" has the name of a column')
  end
  local cols = {}
  for i, n in ipairs({ per.from, per.to }) do
    local c = by_name[n:lower()]
    local kind = i == 1 and "start" or "end"
    if not c then
      E.raise("ERROR", "no such column: %s", n)
    elseif c.system ~= kind then
      E.raise(
        "ERROR",
        'column "%s" of period SYSTEM_TIME must be GENERATED ALWAYS AS ROW %s',
        c.name,
        kind:upper()
      )
    elseif not TIMES[T.affinity(c.type)] then
      E.raise(
        "ERROR",
        'column "%s" of period "SYSTEM_TIME" is a date or a timestamp, not %s',
        c.name,
        c.type or "without a type"
      )
    end
    cols[i] = c
  end
  local one, two = cols[1], cols[2]
  if T.affinity(one.type) ~= T.affinity(two.type) or digits(one) ~= digits(two) then
    E.raise("ERROR", 'the columns of period "SYSTEM_TIME" are of two types')
  end
  return per
end

---Refuse a key or a CHECK over the period's columns (11.7 SR 8 b, 11.8 SR 10, 11.9 SR 3).
---@param def table
function M.check_table(def)
  local per = def.sysperiod
  if not per then
    return
  end
  local own = { [per.from] = true, [per.to] = true }
  if per.mark then
    own[per.mark] = true
  end
  local function refuse(cid, what)
    if own[cid] then
      local name = def.columns[cid].name
      E.raise("ERROR", 'column "%s" of period SYSTEM_TIME cannot be in %s', name, what)
    end
  end
  for _, ix in ipairs(def.indexes) do
    for _, cid in ipairs(ix.origin ~= "c" and not ix.entire and ix.cols or {}) do
      refuse(cid, ix.origin == "pk" and "a PRIMARY KEY" or "a UNIQUE constraint")
    end
  end
  for _, fk in ipairs(def.fkeys or {}) do
    for _, name in ipairs(fk.names) do
      refuse(def.by_name[name:lower()], "a FOREIGN KEY")
    end
  end
  -- The first of the system's columns a CHECK names. In a subquery a bare name may be a column of
  -- another table: one with the table's name counts there.
  local found
  local function walk(e, inner)
    inner = inner or e.kind == "select"
    if e.kind == "column" and type(e.name) == "string" then
      local cid = def.by_name[e.name:lower()]
      local mine = e.table and e.table:lower() == def.name:lower() or not e.table and not inner
      if own[cid] and mine then
        found = math.min(found or cid, cid)
      end
    elseif e.kind == "period_name" and e.name:lower() == "system_time" then
      E.raise("ERROR", "period SYSTEM_TIME cannot be in a CHECK")
    end
    for k, v in pairs(e) do
      if type(v) == "table" and k ~= "ttok" and k ~= "stok" then
        walk(v, inner)
      end
    end
  end
  for _, c in ipairs(def.checks or {}) do
    if not c.period then
      walk(require("flatql.parser").parse("SELECT " .. c.sql)[1].columns[1].expr)
      refuse(found, "a CHECK")
    end
  end
end

-- Times ------------------------------------------------------------------------------------

-- A date or a timestamp as a column of the period holds it (its CAST).
local function cast(at, col)
  local datetime = require("flatql.datetime")
  return datetime.round(datetime.cast(at, col.affinity:lower()), digits(col))
end

---The end of a current row: the highest value (4.15.2.2), here the year 9999's last.
---@param col table
---@return any
function M.forever(col)
  local v = col.forever
  if not v then
    local datetime = require("flatql.datetime")
    if col.affinity == "DATE" then
      v = datetime.parse("date", "9999-12-31")
    else
      local d = digits(col)
      local text = "9999-12-31 23:59:59" .. (d > 0 and "." .. ("9"):rep(d) or "")
      local tz = col.affinity == "TIMESTAMPTZ"
      v = datetime.parse(tz and "timestamptz" or "timestamp", text .. (tz and "+00" or ""))
    end
    col.forever = v
  end
  return v
end

-- The latest time a store's versions have, looked for once and then kept (M.stamp).
local function latest(st, per)
  if st.sys_latest == nil then
    local max = false
    for _, list in ipairs({ st.rows, st.history or {} }) do
      for _, row in ipairs(list) do
        local v = row[per.from]
        if v ~= NULL and (not max or T.compare(v, max) > 0) then
          max = v
        end
      end
    end
    for _, row in ipairs(st.history or {}) do
      local v = row[per.to]
      if v ~= NULL and (not max or T.compare(v, max) > 0) then
        max = v
      end
    end
    st.sys_latest = max
  end
  return st.sys_latest
end

---The time of the session's transaction: read once, at its first write of such a table. When
---another transaction had the same tick of the clock, a microsecond after it, so that no version
---is lost.
---@param session table
---@param def table
---@param st table
---@return any a TIMESTAMP WITH TIME ZONE
function M.time(session, def, st)
  local at = session.sys_time
  if at then
    return at
  end
  local datetime = require("flatql.datetime")
  local ms = (session.clock or require("flatql.date").clock)()
  local now = T.in_utc(datetime.local_now, ms, "timestamp")
  at = datetime.timestamptz(now.d, now.us)
  local per = def.sysperiod
  local col = def.columns[per.from]
  local last = col.affinity == "TIMESTAMPTZ" and digits(col) == 6 and latest(st, per)
  local mine = session.dbs.sys_latest -- of this connection's last transaction
  if mine and (not last or T.compare(mine, last) > 0) then
    last = mine
  end
  if last and T.compare(last, at) >= 0 then
    local ahead = (last.d - at.d) * 86400000000 + last.us - at.us
    if ahead < 1000000 then
      local us, d = last.us + 1, last.d
      if us >= 86400000000 then
        us, d = us - 86400000000, d + 1
      end
      at = datetime.timestamptz(d, us)
    end
  end
  session.sys_time, session.dbs.sys_latest = at, at
  return at
end

---What gives a row being written its period (15.10 GR 2 b, c): from the transaction's time on.
---@param session table
---@param def table
---@param st table
---@return fun(row: table)
function M.stamp(session, def, st)
  local per = def.sysperiod
  local from, to, mark = per.from, per.to, per.mark
  local forever = M.forever(def.columns[to])
  return function(row)
    local v = cast(M.time(session, def, st), def.columns[from])
    row[from], row[to] = v, forever
    if mark then
      row[mark] = false
    end
    if st.sys_latest ~= nil and (not st.sys_latest or T.compare(v, st.sys_latest) > 0) then
      st.sys_latest = v
    end
  end
end

---The period of rows that get one by ALTER TABLE: the columns' values by their c.system.
---@param session table
---@param cols table[] the two, as they will be
---@return table
function M.values(session, cols)
  local out = {}
  for _, c in ipairs(cols) do
    local col = { affinity = T.affinity(c.type), type = c.type }
    if c.system == "end" then
      out["end"] = M.forever(col)
    else
      local time = { columns = { col }, sysperiod = { from = 1 } }
      out.start = cast(M.time(session, time, { rows = {} }), col)
    end
  end
  return out
end

---A row an UPDATE or a DELETE takes away kept as an old version (15.7, 15.13 GR 9), ended now; not
---one this transaction wrote.
---@param session table
---@param def table
---@param st table
---@param row table as it was
function M.keep(session, def, st, row)
  local per = def.sysperiod
  local at = cast(M.time(session, def, st), def.columns[per.from])
  local order = T.compare(at, row[per.from])
  if order < 0 then
    E.raise(
      "ERROR",
      "invalid row version: a row of %s starts at %s, after this transaction's time",
      def.name,
      T.totext(row[per.from])
    )
  elseif order == 0 or not per.mark then
    return
  end
  local old = {}
  for i = 1, #row do
    old[i] = row[i]
  end
  old[per.to], old[per.mark] = at, true
  local list = st.history or {}
  st.history = list
  list[#list + 1] = old
  session.journal:push(function()
    list[#list] = nil
  end)
end

-- Queries ----------------------------------------------------------------------------------

---What gives the rows of FOR SYSTEM_TIME (7.6 GR 1 c ii): the table's current rows and old versions
---that were current at a time (AS OF), or at one of a stretch of time, whose end is in it (BETWEEN)
---or not (FROM). A NULL gives none.
---@param session table
---@param v table the parser's: { op, from, to, symmetric }
---@param def table
---@param st table
---@param compile fun(e: table): table
---@return fun(): table[]
function M.query(session, v, def, st, compile)
  local per = def.sysperiod
  local from, to = per.from, per.to
  local col = def.columns[from]
  local none = {}
  local datetime = require("flatql.datetime")
  local function point(e)
    local x = compile(e)
    return function()
      local at = x.f(none)
      if type(at) == "string" then
        at = datetime.parse("timestamptz", at)
      end
      local kind = T.typeof(at)
      if at ~= NULL and kind ~= "date" and kind ~= "timestamp" and kind ~= "timestamptz" then
        local got = T.type_name(at)
        E.raise("ERROR", "FOR SYSTEM_TIME takes dates or timestamps, not type %s", got)
      end
      return at
    end
  end
  local first, second = point(v.from), v.to and point(v.to)
  local at, rows
  return function()
    if rows and at == session.runs then
      return rows
    end
    local a, b = first(), second and second()
    local out = {}
    rows, at = out, session.runs
    if a == NULL or b == NULL then
      return out
    end
    if v.symmetric then
      local one, two = datetime.cast(a, "timestamptz"), datetime.cast(b, "timestamptz")
      if T.compare(one, two) > 0 then
        a, b = b, a
      end
    end
    a, b = cast(a, col), b and cast(b, col)
    local order = b and T.compare(a, b) or 0
    if order > 0 or order == 0 and v.op == "from" then
      return out
    end
    local last = v.op == "from" and -1 or 0 -- a start at the end of BETWEEN's is in it
    local compare = T.compare
    for _, list in ipairs({ st.rows, st.history or none }) do
      for _, row in ipairs(list) do
        if compare(row[to], a) > 0 and compare(row[from], b or a) <= last then
          out[#out + 1] = row
        end
      end
    end
    return out
  end
end

-- Files ------------------------------------------------------------------------------------

---A row read from a file: its mark, when it has none, is what its end says (a file written by
---hand); one that disagrees is an error.
---@param def table
---@param row table
---@param given boolean whether the file has the mark
---@param fail fun(fmt: string, ...)
function M.read_mark(def, row, given, fail)
  local per = def.sysperiod
  local to = row[per.to]
  if to == NULL or row[per.from] == NULL then
    local cid = to == NULL and per.to or per.from
    fail("column %s: NULL in the period SYSTEM_TIME", def.columns[cid].name)
  end
  local old = T.compare(to, M.forever(def.columns[per.to])) < 0
  if not given or row[per.mark] == NULL then
    row[per.mark] = old
  elseif row[per.mark] ~= old then
    fail(
      "%s is %s but column %s says %s",
      M.MARK,
      old and "false" or "true",
      def.columns[per.to].name,
      T.totext(to)
    )
  end
end

---A versioned table's rows as its file has them put apart: store.rows the current ones, in
---store.history the old versions.
---@param store table
function M.split(store)
  local per = store.def and store.def.sysperiod
  if not (per and per.mark) then
    return
  end
  local rows, old = {}, {}
  for _, row in ipairs(store.rows) do
    if row[per.mark] == true then
      old[#old + 1] = row
    else
      rows[#rows + 1] = row
    end
  end
  store.rows, store.history = rows, old
end

---Every row of a table and of its versions put as it is in a new, empty table of the same
---definition (.save).
---@param session table
---@param def table
---@param st table
---@param tdef table the new one's
---@param tst table
function M.copy(session, def, st, tdef, tst)
  local databases = require("flatql.databases")
  local function copied(row)
    local r = {}
    for cid, c in ipairs(def.columns) do
      r[assert(tdef.by_name[c.name:lower()])] = row[cid]
    end
    return r
  end
  session.dbs:touch(tst)
  for i, row in ipairs(st.rows) do
    tst.rows[i] = copied(row)
    databases.add_keys(tst, tst.rows[i])
  end
  tst.history = {}
  for i, row in ipairs(st.history or {}) do
    tst.history[i] = copied(row)
  end
  tst.maxid = nil
end

---A store's rows, the current ones and the old versions, as its file has them.
---@param store table
---@return table[]
function M.all(store)
  local old = store.history
  if not old or not old[1] then
    return store.rows
  end
  local out = {}
  for i, row in ipairs(store.rows) do
    out[i] = row
  end
  for _, row in ipairs(old) do
    out[#out + 1] = row
  end
  return out
end

return M
