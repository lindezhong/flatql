-- Sequences (PostgreSQL's sequence.c): CREATE / ALTER / DROP SEQUENCE and nextval,
-- currval, setval, lastval; NEXT VALUE FOR (next_in_row: one value for a row).
--
-- A sequence's definition is a row of flatql.sequences (pg_sequence), changed by its
-- statements in their transaction. Its value is not: as PostgreSQL's, a value nextval
-- hands out is never handed out again, ROLLBACK or not. The values of a unit's sequences
-- are its .flatql/sequence_values.json, { seqid, last_value, is_called } each, and every
-- change of one commits that file alone (commit.commit, inside the session's transaction:
-- the lock it holds is kept), checked against the text it was read as and done again when
-- another process changed it meanwhile. CACHE n takes n values a commit, the session
-- handing them out (a crash or a closed handle skips what it did not hand out). TEMP's and
-- a memory database's are in memory.
--
-- The entry a definition uses is its seqvalue (the file's seqid), not its seqid (its
-- identity, currval's key). ALTER SEQUENCE with options other than OWNED BY gives it a new
-- one, written at once with the value it restarts at or the one it had, as PostgreSQL's
-- new relfilenode for the sequence (sequence.c AlterSequence): the change, RESTART
-- included, is then the transaction's, and so is what nextval and setval did to the new
-- entry before a ROLLBACK, which goes back to the old one. An entry no definition names
-- (dropped, rolled back) stays in the file.
local M = {}

local E = require("flatql.error")
local T = require("flatql.types")
local J = require("flatql.jsonvalue")
local catalog = require("flatql.catalog")
local commit = require("flatql.commit")
local declare = require("flatql.declare")

local NULL = T.NULL
local lower = catalog.lower
local MAXINT = T.MAXINT

-- The integer types a sequence may be (sequence.c init_params). bigint's range is
-- flatql's integers', ±(2^53 - 1), not PostgreSQL's 64 bits.
local TYPES = {
  smallint = { min = -32768, max = 32767 },
  integer = { min = -2147483648, max = 2147483647 },
  bigint = { min = -MAXINT, max = MAXINT },
}
local ALIASES = { int2 = "smallint", int4 = "integer", int = "integer", int8 = "bigint" }
-- PostgreSQL's SERIAL types: the integer type each is (parse_utilcmd.c).
M.SERIALS = {
  serial = "integer",
  serial4 = "integer",
  bigserial = "bigint",
  serial8 = "bigint",
  smallserial = "smallint",
  serial2 = "smallint",
}

-- Columns of flatql.sequences' rows.
local C = {
  schema = 1,
  name = 2,
  seqid = 3,
  type = 4,
  start = 5,
  increment = 6,
  max = 7,
  min = 8,
  cache = 9,
  cycle = 10,
  owned_table = 11,
  owned_column = 12,
  seqvalue = 13,
  identity = 14,
}
M.C = C

local function sql_names(text)
  -- 'db.s' or 's', a part in double quotes as written (regclass's input, simplified)
  local parts = {}
  local k, n = 1, #text
  while k <= n do
    local c = text:sub(k, k)
    if c == '"' then
      local stop = k + 1
      local buf = {}
      while stop <= n do
        local ch = text:sub(stop, stop)
        if ch == '"' then
          if text:sub(stop + 1, stop + 1) == '"' then
            buf[#buf + 1] = '"'
            stop = stop + 2
          else
            break
          end
        else
          buf[#buf + 1] = ch
          stop = stop + 1
        end
      end
      parts[#parts + 1] = table.concat(buf)
      k = stop + 1
    else
      local stop = text:find(".", k, true) or (n + 1)
      parts[#parts + 1] = text:sub(k, stop - 1)
      k = stop
    end
    if text:sub(k, k) == "." then
      k = k + 1
    end
  end
  if #parts == 3 and lower(parts[1]) == "flatql" then
    table.remove(parts, 1) -- the catalog's name
  end
  return parts
end
M.names = sql_names

-- The schemas a name without one is looked for in: TEMP's, then the current database's
-- (PostgreSQL's search_path has pg_temp first for relations).
local function schemas(session, schema)
  if schema then
    return { session.dbs:need_database(schema) }
  end
  return { "temp", session.dbs.current }
end

local function row_in(d, sc, name)
  local ln = lower(name)
  for _, row in ipairs(d.catalog.rows.sequences) do
    if row[1] == sc and lower(tostring(row[2])) == ln then
      return row
    end
  end
  return nil
end

---Whether a schema has a sequence of that name (a relation's name: tables, views and
---indexes may not take it).
---@param session table
---@param schema string
---@param name string
---@return boolean
function M.exists(session, schema, name)
  local d, sc = session.dbs:unit_of(schema)
  return d.catalog ~= nil and row_in(d, sc, name) ~= nil
end

-- A relation of that name in a schema (any kind), for "already exists".
local function relation_exists(session, schema, name)
  local dbs = session.dbs
  local d, sc = dbs:unit_of(schema)
  return dbs:exists(schema, name)
    or (d.catalog and d.catalog:find_index(sc, name) ~= nil)
    or M.exists(session, schema, name)
end
M.relation_exists = relation_exists

-- A sequence by its name: { schema, d, sc, row }, or nil and whether a relation of
-- another kind has the name.
---@return table?, boolean?
local function lookup(session, schema, name)
  local u = not schema and session.default_unit
  if u and u.d.catalog then
    -- a column's DEFAULT being computed: its table's database first (planner.default_value)
    local row = row_in(u.d, u.sc, name)
    if row then
      return { d = u.d, sc = u.sc, row = row }
    end
  end
  for _, sch in ipairs(schemas(session, schema)) do
    local d, sc = session.dbs:unit_of(sch)
    local row = d.catalog and row_in(d, sc, name)
    if row then
      return { schema = sch, d = d, sc = sc, row = row }
    end
  end
  local ok = pcall(session.dbs.find, session.dbs, schema, name)
  return nil, ok
end

---@return table
local function need(session, schema, name)
  local seq, other = lookup(session, schema, name)
  if not seq then
    if other then
      E.raise("ERROR", '"%s" is not a sequence', name)
    end
    E.raise("ERROR", 'relation "%s" does not exist', name)
  end
  return assert(seq)
end

M.find = need

-- A sequence named by text, as nextval('s') takes it: 's', 'db.s', '"S"'.
---@return table
local function by_text(session, text)
  local parts = sql_names(text)
  if #parts == 2 then
    return need(session, parts[1], parts[2])
  elseif #parts ~= 1 then
    if #parts == 3 then
      E.raise("ERROR", 'cross-database references are not implemented: "%s"', parts[1])
    end
    E.raise("ERROR", "improper relation name (too many dotted names): %s", text)
  end
  return need(session, nil, parts[1])
end

---A sequence's database, when a text says it, and its name: 's', 'db.s', '"S"'.
---@param text string
---@return string? db
---@return string name
function M.name_in(text)
  local ok, parts = pcall(sql_names, text)
  if not ok or not parts[1] then
    return nil, text
  end
  return parts[#parts - 1], parts[#parts]
end

-- Values ---------------------------------------------------------------------------------

local function join(dir, name)
  if dir == "" or dir == "." then
    return name
  end
  return (dir:gsub("[/\\]$", "")) .. "/" .. name
end

local function in_memory(seq)
  return seq.sc == "temp" or seq.d.unit.kind == "memory"
end

local function values_path(d)
  return join(d.unit.meta, "sequence_values.json")
end
M.values_path = values_path

local function num(node)
  return node and node.t == "n" and tonumber(node.v) or nil
end

-- The file's entries: list (in its order) and map by seqid.
local function decode(text, path)
  local list, map = {}, {}
  if not text then
    return list, map
  end
  local tree = J.parse(text)
  if not tree or tree.t ~= "a" then
    E.raise("CORRUPT", "%s: not a JSON array of sequence values", path)
  end
  for _, node in
    ipairs(tree --[[@as table]])
  do
    local m = node.t == "o" and node.map or {}
    local id = m.seqid and m.seqid.t == "s" and m.seqid.v
    local last = num(m.last_value)
    if not id or not last or not (m.is_called and m.is_called.t == "b") then
      E.raise("CORRUPT", "%s: an entry needs its seqid, last_value and is_called", path)
    end
    if not map[id] then
      list[#list + 1] = id
    end
    ---@diagnostic disable-next-line: need-check-nil
    map[id] = { last = last, called = m.is_called.v == true }
  end
  return list, map
end

local function encode(list, map)
  if #list == 0 then
    return "[]\n"
  end
  local out = {}
  for k, id in ipairs(list) do
    local v = map[id]
    out[k] = ('  {"seqid": %s, "last_value": %s, "is_called": %s}'):format(
      J.quote(id),
      T.format_integer(v.last),
      v.called and "true" or "false"
    )
  end
  return "[\n" .. table.concat(out, ",\n") .. "\n]\n"
end

M.encode = encode
M.decode = decode

-- AUTOINCREMENT ---------------------------------------------------------------------------

-- An AUTOINCREMENT table's largest id ever used (SQLite's sqlite_sequence) is an entry of
-- sequence_values.json too, "autoincrement <db>.<table>", its last_value the id. Unlike a
-- sequence's it is the transaction's: the commit writes it (databases.lua plan_of), its
-- text made under the commit's lock from the file's then (commit.lua merge), so a
-- sequence's commit between is kept. It only grows, but for the ops of the transaction:
-- DROP TABLE, TRUNCATE ... RESTART IDENTITY (remove), RENAME (rename).

---The entry's name of a store's key ("db\0table").
---@param key string
---@return string
function M.autoinc_entry(key)
  local sc, name = key:match("^(.-)%z(.*)$")
  return "autoincrement " .. sc .. "." .. name
end

---The largest id a values file records for a table (0: none).
---@param text string|false
---@param path string
---@param key string
---@return integer
function M.autoinc_mark(text, path, key)
  local _, map = decode(text or nil, path)
  local v = map[M.autoinc_entry(key)]
  return v and v.last or 0
end

---A commit's merge of the AUTOINCREMENT entries into the values file's text: the ops in
---order ({ "remove", key } | { "rename", key, new }), then each key's id at least marks'.
---@param path string
---@param ops table[]
---@param marks table<string, integer>
---@return fun(text: string|false): string
function M.autoinc_merge(path, ops, marks)
  return function(text)
    local list, map = decode(text or nil, path)
    local function drop(id)
      if map[id] then
        map[id] = nil
        for k, x in ipairs(list) do
          if x == id then
            table.remove(list, k)
            break
          end
        end
      end
    end
    for _, op in ipairs(ops) do
      local id = M.autoinc_entry(op[2])
      if op[1] == "remove" then
        drop(id)
      else
        local v = map[id]
        drop(id)
        local nid = M.autoinc_entry(op[3])
        drop(nid)
        if v then
          list[#list + 1], map[nid] = nid, v
        end
      end
    end
    local keys = {}
    for key in pairs(marks) do
      keys[#keys + 1] = key
    end
    table.sort(keys)
    for _, key in ipairs(keys) do
      local id = M.autoinc_entry(key)
      local v = map[id]
      if not v then
        list[#list + 1], map[id] = id, { last = marks[key], called = true }
      elseif v.last < marks[key] then
        v.last = marks[key]
      end
    end
    return encode(list, map)
  end
end

-- A sequence's value { last, called } now (nil: never changed: its start, not called).
local function current(seq)
  local d = seq.d
  local id = tostring(seq.row[C.seqvalue])
  if in_memory(seq) then
    return d.seqvals and d.seqvals[id]
  end
  local path = values_path(d)
  local text = d.fs.exists(path) == "file" and d.fs.read(path) or nil
  local _, map = decode(text, path)
  return map[id]
end
M.current = current

-- The directories a file's commit must make (a database whose .flatql/ is not there yet).
local function missing_dirs(fs, path)
  local out = {}
  local d = path:match("^(.*)[/\\][^/\\]+$")
  while d and d ~= "" and d ~= "." and fs.exists(d) ~= "directory" do
    table.insert(out, 1, d)
    d = d:match("^(.*)[/\\][^/\\]+$")
  end
  return out
end

-- Change a sequence's value: fn(value or nil) -> new value, result. On disk, committed
-- now (this file alone), outside the session's transaction. id: the entry (its
-- seqvalue's by default).
local function update(session, seq, fn, id)
  local d = seq.d
  if session.dbs.readonly or (seq.schema and session.dbs:readonly_schema(seq.schema)) then
    E.raise("READONLY", "attempt to write a readonly database")
  end
  id = id or tostring(seq.row[C.seqvalue])
  if in_memory(seq) then
    d.seqvals = d.seqvals or {}
    local new, res = fn(d.seqvals[id])
    d.seqvals[id] = new
    return res
  end
  local fs, path = d.fs, values_path(d)
  for _ = 1, 100 do
    local text = fs.exists(path) == "file" and fs.read(path) or false
    local list, map = decode(text or nil, path)
    local new, res = fn(map[id])
    if not map[id] then
      list[#list + 1] = id
    end
    map[id] = new
    local plan = {
      writes = { { path = path, text = encode(list, map) } },
      removes = {},
      rmdirs = {},
      mkdirs = missing_dirs(fs, path),
      expect = { [path] = text },
    }
    local ok, err = pcall(commit.commit, fs, d.unit, plan, {
      busy_timeout = d.busy_timeout,
      three_phase = d.three_phase,
      held = d.held,
    })
    if ok then
      d.unit.exists = true
      d.unit.meta_exists = true
      return res
    elseif
      not (
        E.is(err) and err --[[@as table]].code == "BUSY_SNAPSHOT"
      )
    then
      error(err, 0)
    end
  end
  E.raise("BUSY", "database is locked")
end

---Give a sequence the value another has (dbcopy.lua).
---@param session table
---@param seq table
---@param value table
function M.put(session, seq, value)
  update(session, seq, function()
    return value
  end)
end

-- The session's: { [seqid] = { last, cached?, entry } } (currval, and the cache: the last
-- value of the block taken from entry, the seqvalue it was taken under), and the
-- sequence nextval last gave a value of.
local function state(session)
  session.sequences = session.sequences or { by_id = {} }
  return session.sequences
end

---nextval(name) (sequence.c nextval_internal): the next value, committed at once.
---@param session table
---@param text string
---@return integer
function M.nextval(session, text)
  return M.next_of(session, by_text(session, text))
end

---NEXT VALUE FOR name: the value it has for the row memo is of, else the next.
---@param session table
---@param memo table<string, integer>
---@param text string
---@return integer
function M.next_in_row(session, memo, text)
  local seq = by_text(session, text)
  local id = tostring(seq.row[C.seqid])
  local v = memo[id] or M.next_of(session, seq)
  memo[id] = v
  return v
end

---nextval of a sequence found: { d, sc, row, schema? }.
---@param session table
---@param seq table
---@return integer
function M.next_of(session, seq)
  local row = seq.row
  local id = tostring(row[C.seqid])
  local ss = state(session)
  local mine = ss.by_id[id]
  local inc = row[C.increment]
  local entry = tostring(row[C.seqvalue])
  ss.last = { id = id, name = tostring(row[C.name]) }
  if mine and mine.cached and mine.entry == entry and mine.last ~= mine.cached then
    mine.last = mine.last + inc -- from the session's cache
    return mine.last
  end
  local min, max = row[C.min], row[C.max]
  local cache, cycle = row[C.cache], row[C.cycle] == true
  local name = tostring(row[C.name])
  local result = update(session, seq, function(v)
    local next_v = v and v.last or row[C.start]
    local res = next_v
    local fetch, got = cache, 0
    if not (v and v.called) then
      got, fetch = 1, fetch - 1
    end
    while fetch > 0 do
      -- Overflow-safe as PostgreSQL's: the bound minus the increment, not the sum.
      if inc > 0 then
        if (max >= 0 and next_v > max - inc) or (max < 0 and next_v + inc > max) then
          if got > 0 then
            break
          elseif not cycle then
            E.raise(
              "ERROR",
              'nextval: reached maximum value of sequence "%s" (%s)',
              name,
              T.format_integer(max)
            )
          end
          next_v = min
        else
          next_v = next_v + inc
        end
      else
        if (min < 0 and next_v < min - inc) or (min >= 0 and next_v + inc < min) then
          if got > 0 then
            break
          elseif not cycle then
            E.raise(
              "ERROR",
              'nextval: reached minimum value of sequence "%s" (%s)',
              name,
              T.format_integer(min)
            )
          end
          next_v = max
        else
          next_v = next_v + inc
        end
      end
      fetch = fetch - 1
      if got == 0 then
        res = next_v
      end
      got = got + 1
    end
    return { last = next_v, called = true }, { res, next_v }
  end)
  ss.by_id[id] = { last = result[1], cached = result[2], entry = entry }
  return result[1]
end

---currval(name): the value nextval last gave this session of it.
function M.currval(session, text)
  local seq = by_text(session, text)
  local mine = state(session).by_id[tostring(seq.row[C.seqid])]
  if not mine then
    E.raise(
      "ERROR",
      'currval of sequence "%s" is not yet defined in this session',
      tostring(seq.row[C.name])
    )
  end
  return mine.last
end

---lastval(): the value nextval last gave this session, of any sequence.
function M.lastval(session)
  local ss = state(session)
  local mine = ss.last and ss.by_id[ss.last.id]
  if not mine then
    E.raise("ERROR", "lastval is not yet defined in this session")
  end
  return mine.last
end

---setval(name, value [, is_called]) (sequence.c do_setval): the value set at once; the
---next nextval gives the one after it (is_called, the default) or it.
function M.setval(session, text, value, called)
  local seq = by_text(session, text)
  local row = seq.row
  if called == nil then
    called = true
  end
  local min, max = row[C.min], row[C.max]
  if value < min or value > max then
    E.raise(
      "ERROR",
      'setval: value %s is out of bounds for sequence "%s" (%s..%s)',
      T.format_integer(value),
      tostring(row[C.name]),
      T.format_integer(min),
      T.format_integer(max)
    )
  end
  update(session, seq, function()
    return { last = value, called = called }
  end)
  local id = tostring(row[C.seqid])
  local ss = state(session)
  if called then
    ss.by_id[id] = { last = value }
  elseif ss.by_id[id] then
    ss.by_id[id].cached = nil -- the cache gone; currval as it was
  end
  return value
end

-- Definitions ------------------------------------------------------------------------------

-- identity: an identity column's type (sequence.c:1400).
local function type_of(name, identity)
  local l = lower(name)
  l = ALIASES[l] or l
  if not TYPES[l] then
    E.raise(
      "ERROR",
      identity and "identity column type must be smallint, integer, or bigint"
        or "sequence type must be smallint, integer, or bigint"
    )
  end
  return l
end
M.type_of = type_of

-- The definition the options give (sequence.c init_params), over old's (ALTER): a row's
-- values { type, start, increment, max, min, cache, cycle }, and the value RESTART sets.
local function params(o, old, identity)
  local init = old == nil
  old = old or {}
  local ty = o.as and type_of(o.as, identity) or old.type or "bigint"
  local bounds = TYPES[ty]
  local reset_max, reset_min = false, false
  if o.as and old.type and ty ~= old.type then
    -- A bound that was its old type's limit becomes the new type's (as PostgreSQL does).
    reset_max = old.max == TYPES[old.type].max or old.max > bounds.max
    reset_min = old.min == TYPES[old.type].min or old.min < bounds.min
  end
  local inc = o.increment or old.increment or 1
  if inc == 0 then
    E.raise("ERROR", "INCREMENT must not be zero")
  end
  local cycle = old.cycle or false
  if o.cycle ~= nil then
    cycle = o.cycle
  end
  local max = old.max
  if type(o.maxvalue) == "number" then
    max = o.maxvalue
  elseif init or o.maxvalue == false or reset_max then
    max = inc > 0 and bounds.max or -1
  end
  local min = old.min
  if type(o.minvalue) == "number" then
    min = o.minvalue
  elseif init or o.minvalue == false or reset_min then
    min = inc > 0 and 1 or bounds.min
  end
  if max < bounds.min or max > bounds.max then
    E.raise(
      "ERROR",
      "MAXVALUE (%s) is out of range for sequence data type %s",
      T.format_integer(max),
      ty
    )
  end
  if min < bounds.min or min > bounds.max then
    E.raise(
      "ERROR",
      "MINVALUE (%s) is out of range for sequence data type %s",
      T.format_integer(min),
      ty
    )
  end
  if min >= max then
    E.raise(
      "ERROR",
      "MINVALUE (%s) must be less than MAXVALUE (%s)",
      T.format_integer(min),
      T.format_integer(max)
    )
  end
  local start = o.start or old.start
  if init and not o.start then
    start = inc > 0 and min or max
  end
  if start < min then
    E.raise(
      "ERROR",
      "START value (%s) cannot be less than MINVALUE (%s)",
      T.format_integer(start),
      T.format_integer(min)
    )
  elseif start > max then
    E.raise(
      "ERROR",
      "START value (%s) cannot be greater than MAXVALUE (%s)",
      T.format_integer(start),
      T.format_integer(max)
    )
  end
  local restart
  if o.restart ~= nil then
    restart = o.restart == true and start or o.restart
    if restart < min then
      E.raise(
        "ERROR",
        "RESTART value (%s) cannot be less than MINVALUE (%s)",
        T.format_integer(restart),
        T.format_integer(min)
      )
    elseif restart > max then
      E.raise(
        "ERROR",
        "RESTART value (%s) cannot be greater than MAXVALUE (%s)",
        T.format_integer(restart),
        T.format_integer(max)
      )
    end
  end
  local cache = o.cache or old.cache or 1
  if cache <= 0 then
    E.raise("ERROR", "CACHE (%s) must be greater than zero", T.format_integer(cache))
  end
  return {
    type = ty,
    start = start,
    increment = inc,
    max = max,
    min = min,
    cache = cache,
    cycle = cycle,
  },
    restart
end

local function old_params(row)
  return {
    type = tostring(row[C.type]),
    start = row[C.start],
    increment = row[C.increment],
    max = row[C.max],
    min = row[C.min],
    cache = row[C.cache],
    cycle = row[C.cycle] == true,
  }
end

-- OWNED BY t.c | NONE (sequence.c process_owned_by): a column of a table of the
-- sequence's database; its table and column names, or NULL, NULL.
local function owned_by(session, schema, list)
  if list == false then
    return NULL, NULL
  end
  if #list == 4 and lower(list[1]) == "flatql" then
    list = { list[2], list[3], list[4] } -- the catalog's name
  end
  if #list < 2 or #list > 3 then
    E.raise("ERROR", "invalid OWNED BY option")
  end
  local tschema = #list == 3 and list[1] or nil
  local tname, cname = list[#list - 1], list[#list]
  local found, def = session.dbs:find(tschema or schema, tname)
  if found ~= schema then
    E.raise("ERROR", "sequence must be in same schema as table it is linked to")
  elseif def.view or def.foreign then
    E.raise("ERROR", 'sequence cannot be owned by relation "%s"', def.name)
  end
  local cid = def.by_name[lower(cname)]
  if not cid then
    E.raise("ERROR", 'column "%s" of relation "%s" does not exist', cname, def.name)
  end
  return def.name, def.columns[cid].name
end

-- A name no other sequence has: the time, the clock, a counter and a table's address.
local counter = 0
local function new_id()
  counter = counter + 1
  local addr = tostring({}):match("0x(%x+)") or tostring(counter)
  return ("%x-%x-%s-%x"):format(os.time(), math.floor(os.clock() * 1e6), addr, counter)
end

local function writable(session, schema)
  if session.dbs.readonly or session.dbs:readonly_schema(schema) then
    E.raise("READONLY", "attempt to write a readonly database")
  end
end

---CREATE [TEMP] SEQUENCE [IF NOT EXISTS] s options (sequence.c DefineSequence).
---@param session table
---@param s table
---@return integer
function M.create(session, s)
  local dbs = session.dbs
  local schema
  if s.temp then
    if s.schema and lower(s.schema) ~= "temp" then
      E.raise("ERROR", "cannot create temporary relation in non-temporary schema")
    end
    schema = "temp"
  else
    schema = s.schema and dbs:need_database(s.schema) or dbs.current
    dbs:holds(schema, "sequence")
  end
  if relation_exists(session, schema, s.name) then
    if s.if_not_exists then
      declare.notify(session, "notice", 'relation "%s" already exists, skipping', s.name)
      return 0
    end
    E.raise("ERROR", 'relation "%s" already exists', s.name)
  end
  writable(session, schema)
  local ot, oc = NULL, NULL
  if s.options.owned ~= nil then
    ot, oc = owned_by(session, schema, s.options.owned)
  end
  M.make(session, schema, s.name, s.options, ot, oc, false)
  return 0
end

---A sequence made: CREATE SEQUENCE's, an identity or a serial column's (owned by ot.oc,
---identity: the identity column's). RESTART in the options sets its value at once.
---@return table row
function M.make(session, schema, name, options, ot, oc, identity)
  local p, restart = params(options, nil, identity)
  local d, sc = session.dbs:unit_of(schema)
  local row = {
    sc,
    name,
    new_id(),
    p.type,
    p.start,
    p.increment,
    p.max,
    p.min,
    p.cache,
    p.cycle,
    ot,
    oc,
    new_id(),
    identity,
  }
  session.journal:push(d.catalog:insert_rows({ { "sequences", row } }))
  if restart ~= nil then
    update(session, { d = d, sc = sc, row = row, schema = schema }, function()
      return { last = restart, called = false }
    end)
  end
  return row
end

---The name of an identity or serial column's sequence (PostgreSQL's ChooseRelationName):
---table_column_seq, else with 1, 2... after it.
function M.choose_name(session, schema, tname, cname)
  local base = tname .. "_" .. cname .. "_seq"
  local name, n = base, 0
  while relation_exists(session, schema, name) do
    n = n + 1
    name = base .. n
  end
  return name
end

---The sequence of a table's identity column: { d, sc, row }, or nil.
function M.identity_of(d, sc, tname, cname)
  for _, row in ipairs(M.owned(d, sc, tname, cname)) do
    if row[C.identity] == true then
      return { d = d, sc = sc, row = row }
    end
  end
  return nil
end

---An identity column's next value (planner.default_value): its sequence's nextval.
---@param session table
---@param st table the table's store (st.owner: its unit)
---@param def table
---@param cid integer
---@return integer
function M.identity_next(session, st, def, cid)
  local d = st and st.owner or session.dbs
  local of = def.under and require("flatql.subtable").root(d.catalog, def) or def
  local seq = M.identity_of(d, def.schema, of.name, def.columns[cid].name)
  if not seq then
    E.raise("CORRUPT", "the identity column %s.%s has no sequence", def.name, def.columns[cid].name)
  end
  return M.next_of(session, assert(seq))
end

---ALTER SEQUENCE [IF EXISTS] s options | RENAME TO name (sequence.c AlterSequence). The
---definition changes with the transaction; RESTART sets the value at once, as nextval.
function M.alter(session, s)
  local seq, other = lookup(session, s.schema, s.name)
  if not seq then
    if other then
      E.raise("ERROR", '"%s" is not a sequence', s.name)
    elseif s.if_exists then
      declare.notify(session, "notice", 'relation "%s" does not exist, skipping', s.name)
      return 0
    end
    E.raise("ERROR", 'relation "%s" does not exist', s.name)
  end
  ---@cast seq table
  writable(session, seq.schema)
  local d, sc, row = seq.d, seq.sc, seq.row
  local old_name = tostring(row[C.name])
  if s.rename then
    if relation_exists(session, seq.schema, s.rename) then
      E.raise("ERROR", 'relation "%s" already exists', s.rename)
    end
    session.journal:push(d.catalog:update(function(t, r)
      if t == "sequences" and r == row then
        local n = {}
        for k = 1, #catalog.SYSTEM.sequences do
          n[k] = r[k]
        end
        n[C.name] = s.rename
        return n
      elseif
        t == "comments"
        and r[1] == sc
        and r[3] == "sequence"
        and lower(tostring(r[2])) == lower(old_name)
      then
        return { r[1], s.rename, r[3], r[4], r[5] }
      end
    end))
    return 0
  end
  if s.options.owned ~= nil and row[C.identity] == true then
    E.raise("ERROR", "cannot change ownership of identity sequence") -- sequence.c:1687
  end
  M.change(session, seq, s.options)
  return 0
end

---A sequence's options changed (ALTER SEQUENCE's; an identity column's ALTER, ALTER
---COLUMN TYPE; TRUNCATE ... RESTART IDENTITY's restart): seq { d, sc, row, schema? }.
function M.change(session, seq, o)
  local d, row = seq.d, seq.row
  local p, restart = params(o, old_params(row), row[C.identity] == true)
  local ot, oc = row[C.owned_table], row[C.owned_column]
  if o.owned ~= nil then
    ot, oc = owned_by(session, seq.schema, o.owned)
  end
  -- Options other than OWNED BY make a new entry (PostgreSQL's need_seq_rewrite): the
  -- value restarted, or the one it had, which must be within the new bounds
  -- (init_params' crosscheck).
  local rewrite = false
  local NOT_REWRITE = { owned = true, at = true, sequence_name = true, generated = true }
  for k in pairs(o) do
    rewrite = rewrite or not NOT_REWRITE[k]
  end
  local entry, v = row[C.seqvalue], nil
  if rewrite then
    entry = new_id()
    v = restart and { last = restart, called = false }
      or current(seq)
      or { last = row[C.start], called = false }
    if v.last < p.min then
      E.raise(
        "ERROR",
        "RESTART value (%s) cannot be less than MINVALUE (%s)",
        T.format_integer(v.last),
        T.format_integer(p.min)
      )
    elseif v.last > p.max then
      E.raise(
        "ERROR",
        "RESTART value (%s) cannot be greater than MAXVALUE (%s)",
        T.format_integer(v.last),
        T.format_integer(p.max)
      )
    end
  end
  session.journal:push(d.catalog:update(function(t, r)
    if t == "sequences" and r == row then
      return {
        r[1],
        r[2],
        r[3],
        p.type,
        p.start,
        p.increment,
        p.max,
        p.min,
        p.cache,
        p.cycle,
        ot,
        oc,
        entry,
        r[C.identity],
      }
    end
  end))
  if v then
    update(session, seq, function()
      return v
    end, entry)
  end
end

-- The rows of a sequence out: its definition and its comment.
local function remove(session, d, sc, row)
  local name = lower(tostring(row[C.name]))
  session.journal:push(d.catalog:remove_rows(function(t, r)
    if t == "sequences" then
      return r ~= row
    elseif t == "comments" then
      return not (r[1] == sc and r[3] == "sequence" and lower(tostring(r[2])) == name)
    end
    return true
  end))
end

---DROP SEQUENCE [IF EXISTS] s, ... [CASCADE | RESTRICT]. Its value stays in
---sequence_values.json under its seqid, which no other sequence takes.
function M.drop(session, s)
  for _, n in ipairs(s.names) do
    local seq, other = lookup(session, n.schema, n.name)
    if not seq then
      if other then
        E.raise("ERROR", '"%s" is not a sequence', n.name)
      elseif not s.if_exists then
        E.raise("ERROR", 'sequence "%s" does not exist', n.name)
      end
      declare.notify(session, "notice", 'sequence "%s" does not exist, skipping', n.name)
    elseif seq.row[C.identity] == true then
      -- An identity column's (dependency.c: an internal dependency, CASCADE or not).
      E.raise(
        "ERROR",
        "cannot drop sequence %s because column %s of table %s requires it",
        tostring(seq.row[C.name]),
        tostring(seq.row[C.owned_column]),
        tostring(seq.row[C.owned_table])
      )
    else
      writable(session, seq.schema)
      M.free(session, { schema = seq.schema, name = tostring(seq.row[C.name]) }, s.cascade)
      remove(session, seq.d, seq.sc, seq.row)
    end
  end
  return 0
end

---What calls a sequence that goes: an error, or with cascade dropped, a column's DEFAULT alone
---(9075-2 11.74 SR 3; PostgreSQL's DROP SEQUENCE).
---@param session table
---@param seq table { schema, name }
---@param cascade boolean?
---@param refuse fun()? raises the error
function M.free(session, seq, cascade, refuse)
  local callers = require("flatql.callers")
  local function broken()
    return callers.of_sequence(session, seq)[1]
  end
  callers.follow(session, broken, cascade, refuse or function()
    E.raise("ERROR", "cannot drop sequence %s because other objects depend on it", seq.name)
  end, function(st)
    require("flatql.executor").cascade(session, st)
  end)
end

---The sequences a table's columns own, before a DROP of it or of one column: a function for after
---it, which frees those that went (M.free; refuse raises the error).
---@param session table
---@param s table { schema?, table }
---@return fun(cascade: boolean?, refuse: fun())
function M.watch_owned(session, s)
  local ok, schema, def = pcall(session.dbs.find, session.dbs, s.schema, s.table)
  if not ok then
    return function() end
  end
  local d, sc = session.dbs:unit_of(schema)
  local rows = M.owned(d, sc, def.name)
  return function(cascade, refuse)
    for _, row in ipairs(rows) do
      local name = tostring(row[C.name])
      if not M.exists(session, schema, name) then
        M.free(session, { schema = schema, name = name }, cascade, refuse)
      end
    end
  end
end

---The sequences OWNED BY a table's columns (column: one of them; nil: any), as rows of
---the unit's catalog: dropped with them (DROP TABLE, DROP COLUMN).
---@param d table
---@param sc string
---@param tname string
---@param column string?
---@return table[]
function M.owned(d, sc, tname, column)
  local out = {}
  local lt, lc = lower(tname), column and lower(column)
  for _, row in ipairs(d.catalog.rows.sequences) do
    if
      row[1] == sc
      and row[C.owned_table] ~= NULL
      and lower(tostring(row[C.owned_table])) == lt
      and (not lc or lower(tostring(row[C.owned_column])) == lc)
    then
      out[#out + 1] = row
    end
  end
  return out
end

---Restart the sequences OWNED BY a table's columns, identity and serial (TRUNCATE ...
---RESTART IDENTITY: ExecuteTruncateGuts' ResetSequence), in the transaction.
function M.restart_owned(session, d, sc, tname)
  for _, row in ipairs(M.owned(d, sc, tname)) do
    M.change(session, { d = d, sc = sc, row = row }, { restart = true })
  end
end

---Remove an identity column's sequence (ALTER COLUMN ... DROP IDENTITY).
function M.remove_identity(session, d, sc, tname, cname)
  local seq = M.identity_of(d, sc, tname, cname)
  if seq then
    remove(session, d, sc, seq.row)
  end
end

---Drop the sequences OWNED BY a table's columns (one column: column), with the table's
---or the column's own change.
function M.drop_owned(session, d, sc, tname, column)
  for _, row in ipairs(M.owned(d, sc, tname, column)) do
    remove(session, d, sc, row)
  end
end

---flatql.sequence_list's rows (PostgreSQL's pg_sequences) of one database: schema shown
---as dbname.
---@param session table
---@param schema string
---@param dbname string
---@return table[]
function M.list(session, schema, dbname)
  local d, sc = session.dbs:unit_of(schema)
  local out = {}
  if not d.catalog then
    return out
  end
  local rows = {}
  for _, row in ipairs(d.catalog.rows.sequences) do
    if row[1] == sc then
      rows[#rows + 1] = row
    end
  end
  table.sort(rows, function(a, b)
    return lower(tostring(a[2])) < lower(tostring(b[2]))
  end)
  for _, row in ipairs(rows) do
    local v = current({ d = d, sc = sc, row = row, schema = schema })
    local owned = row[C.owned_table] ~= NULL
        and (tostring(row[C.owned_table]) .. "." .. tostring(row[C.owned_column]))
      or NULL
    out[#out + 1] = {
      dbname,
      row[C.name],
      row[C.type],
      row[C.start],
      row[C.min],
      row[C.max],
      row[C.increment],
      row[C.cycle] == true,
      row[C.cache],
      v and v.called and v.last or NULL,
      owned,
    }
  end
  return out
end

return M
