-- What uses what a DROP takes away (PostgreSQL's pg_depend). Of a routine, what calls it
-- (9075-2 11.62 SR 4; M.of): the views, triggers,
-- routines, assertions, tables' CHECKs, DEFAULTs, generated columns and indexes, and domains
-- whose text names it. DROP FUNCTION and DROP PROCEDURE refuse to break them (RESTRICT), or
-- drop them too (CASCADE). Of a table, a view, a column or a period, what plans before the drop
-- and not after it (M.watch); of a sequence, what has its name in a call (M.of_sequence).
local E = require("flatql.error")
local T = require("flatql.types")

local NULL = T.NULL
local lower = string.lower
local unpack = rawget(_G, "unpack") or rawget(table, "unpack")
local M = {}

-- What a node of a parsed text calls, as routine.fitting takes it, and its kind; nil when it
-- calls nothing.
---@return table? e
---@return string kind
local function call_of(node)
  if node.kind == "call" and type(node.name) == "string" and not node.std then
    return node, node.syntax == "CALL" and "procedure" or "function"
  elseif node.args and type(node.name) == "string" and node.kind == nil then -- (FROM's)
    return node, "function"
  end
  return nil, "function"
end

-- Whether a call may be of several routines.
local function several(session, node, home)
  local e, kind = call_of(node)
  return e ~= nil and #require("flatql.routine").fitting(session, e, e.home or home, kind) > 1
end

---The routines a node of a parsed text calls, routine.find's each: one, but a call of
---several overloaded ones that has not been planned (overload.lua noted) may be of any.
---@param session table
---@param node table
---@param home string? the database the names in the text are of
---@return table[]
function M.called(session, node, home)
  local routine = require("flatql.routine")
  local methods = require("flatql.method").called(session, node)
  if methods[1] then
    return methods
  elseif node.kind == "allocate_cursor" then
    local x = { schema = node.schema or home, name = node.procedure }
    x.types, x.specific = node.types, node.specific
    local ok, r = pcall(routine.designated, session, x, "procedure")
    return { ok and r or nil }
  elseif node.component then
    local ok, r = pcall(require("flatql.sqlptf").component, session, node, home)
    return { ok and r or nil }
  end
  local e, kind = call_of(node)
  if not e then
    return {}
  end
  local list, all = routine.fitting(session, e, e.home or home, kind)
  if #list == 0 then
    return { all[1] } -- (its number of arguments is wrong)
  end
  local noted = #list > 1 and require("flatql.overload").noted(e)
  local out = {}
  for k, c in ipairs(list) do
    if not noted or noted.row == c.r.row then
      out[k > 1 and #out + 1 or 1] = c.r
    end
  end
  return out
end

-- fn(node) for each node of a parsed text.
local function each_node(tree, fn)
  local seen = {}
  local function walk(node)
    if seen[node] then
      return
    end
    seen[node] = true
    fn(node)
    for _, v in pairs(node) do
      if type(v) == "table" and getmetatable(v) == nil then
        walk(v)
      end
    end
  end
  walk(tree)
end

M.each_node = each_node

-- The parsed text of an object (texts), planned when a call in it may be of several routines
-- (so that called knows which); whether that failed. Nil when it does not parse. kept: trees by
-- text, of an earlier call for the same statement; a tree that was planned is not put there.
local function parsed(session, x, schema, always, kept)
  local text = x.whole and x.text or "SELECT " .. x.text
  local s = kept and kept[text]
  if not s then
    local ok, list = pcall(require("flatql.parser").parse, text)
    if not ok then
      return nil
    end
    s = list
  end
  local home, unsure = schema ~= "temp" and schema or nil, always or false
  each_node(s[1], function(node)
    unsure = unsure or several(session, node, home)
  end)
  if kept then
    kept[text] = not unsure and s or nil
  end
  if not unsure then
    return s[1], true
  end
  return s[1], require("flatql.alter").plan_object(session, x, s[1])
end

-- The functions that take a sequence's name (M.sequence_of).
local SEQUENCE_CALLS = { nextval = true, currval = true, setval = true }

-- Every text of a unit that may call one, in the order CASCADE drops them: { text, whole (a
-- statement's, else an expression's), schema, row, label, drop (how) }.
local function texts(d)
  local out = {}
  local cat = d.catalog
  local rows = cat.rows
  local function add(text, row, label, drop, kind, whole)
    if text ~= nil and text ~= NULL then
      out[#out + 1] = {
        text = tostring(text),
        row = row,
        schema = row[1],
        label = label,
        drop = drop,
        whole = whole,
        d = d,
        kind = kind,
      }
    end
  end
  for _, row in ipairs(rows.tables) do
    local kind = row[3]
    if kind == "view" or kind == "matview" then
      local what = kind == "view" and "view " or "materialized view "
      local drop = { kind = "drop_" .. kind, name = row[2], names = { { name = row[2] } } }
      add(row[6], row, what .. row[2], drop, "view", true)
    elseif kind == "trigger" then
      local drop = { kind = "drop_trigger", name = row[2] }
      add(row[6], row, "trigger " .. row[2], drop, "trigger", true)
    end
  end
  for _, row in ipairs(rows.routines) do
    local name = require("flatql.routine").specific(row)
    local drop = { kind = "drop_routine", routine = row[3] }
    drop.names = { { name = name, specific = true } }
    add(row[9], row, row[3] .. " " .. row[2] .. "()", drop, "routine", true)
  end
  for _, row in ipairs(rows.assertions) do
    add(row[3], row, "assertion " .. row[2], { rows = "assertions" }, "assertion")
  end
  local seen = {}
  local function index(row, name, text, kind)
    if text ~= nil and text ~= NULL and not seen[row[1] .. "\0" .. lower(name)] then
      add(text, row, "index " .. name, { kind = "drop_index", name = name }, kind)
      return out[#out]
    end
  end
  for _, row in ipairs(rows.indexes) do
    index(row, row[4], row[9], "where")
  end
  for _, row in ipairs(rows.index_columns) do
    index(row, row[3], row[9], "expr")
  end
  local catalog = require("flatql.catalog")
  for _, row in ipairs(rows.constraints) do
    local def = row[4] == "c" and cat:def(row[1], row[2])
    for _, c in ipairs(def and catalog.constraints_of(def) or {}) do
      if def and c.check and c.check.row == row then
        add(
          row[5],
          row,
          ("constraint %s on table %s"):format(c.name, def.name),
          { kind = "alter_table", action = "drop_constraint", table = def.name, name = c.name },
          "check"
        )
      end
    end
  end
  for _, row in ipairs(rows.columns) do
    local of = (" %s of table %s"):format(row[4], row[2])
    local alter = { kind = "alter_table", table = row[2], column = row[4] }
    alter.action = "drop_default"
    add(row[7], row, "default value for column" .. of, alter, "default")
    alter = { kind = "alter_table", action = "drop_column", table = row[2], column = row[4] }
    add(row[13], row, "column" .. of, alter, "generated")
  end
  for _, row in ipairs(rows.domain_constraints) do
    add(row[5], row, "constraint " .. tostring(row[3]), { rows = "domain_constraints" }, "domain")
  end
  for _, row in ipairs(rows.domains) do
    local alter = { kind = "alter_domain", action = "drop_default", name = row[2] }
    add(row[5], row, "default value for type " .. row[2], alter, "default")
  end
  return out
end

-- A name as a text may have it: found by its letters, but for one with a quote in it.
local function word_of(name)
  name = lower(tostring(name))
  return name:find("[\"']") and "" or name
end

-- Whether a text (in lower case) has a word, no part of a longer one.
local function has_word(text, word)
  local from, to = text:find(word, 1, true)
  while from do
    if
      word == ""
      or not text:sub(from - 1, from - 1):find("^[%w_]") and not text:find("^[%w_]", to + 1)
    then
      return true
    end
    from, to = text:find(word, from + 1, true)
  end
  return false
end

-- fn(x) for each text of the session's databases (texts), with its unit and schema (the session's
-- name; sc: its unit's), but for those being dropped.
local function each_text(session, fn)
  local dbs = session.dbs
  local units = { dbs }
  for _, a in ipairs(dbs.attached) do
    units[#units + 1] = a.dbs ~= dbs and a.dbs.catalog and a.dbs or nil
  end
  for _, d in ipairs(units) do
    for _, x in ipairs(texts(d)) do
      if not (session.dropping or {})[x.row] then
        x.unit, x.sc, x.schema = d, x.schema, dbs:name_of(d, x.schema)
        fn(x)
      end
    end
  end
end
M.each_text = each_text

---A text of each_text's parsed and planned (alter.lua plan_object), for what planning it says.
---@param session table
---@param x table
---@param before fun(tree: table) called with its tree first
function M.plan(session, x, before)
  local ok, list = pcall(require("flatql.parser").parse, x.whole and x.text or "SELECT " .. x.text)
  if ok then
    before(list[1])
    require("flatql.alter").plan_object(session, x, list[1])
  end
end

-- fn(x, tree, planned, steps) for each object whose text has a routine's name, or a word of a
-- list: x of texts, with its unit and schema (the session's name); its parsed text, planned if a
-- call may be of several routines, or always; steps: which of a routine's statements do. only: the
-- kinds to look at; kept: as parsed has it.
local function each_object(session, name, fn, always, only, kept)
  local words, whole = {}, type(name) == "table"
  for i, w in ipairs(whole and name or { name }) do
    words[i] = word_of(w)
  end
  local function has(text)
    text = lower(text)
    for _, w in ipairs(words) do
      if text:find(w, 1, true) and (not whole or has_word(text, w)) then
        return true
      end
    end
    return text:find('u&"', 1, true) ~= nil -- (a name in escapes)
  end
  each_text(session, function(x)
    if (not only or only[x.kind]) and has(x.text) then
      local tree, planned, steps = parsed(session, x, x.schema, always, kept)
      if tree then
        fn(x, tree, planned, steps)
      end
    end
  end)
end

M.each_object = each_object

---What calls a routine or converts by it (usercast.lua, translation.lua), but for those being
---dropped (session.dropping, a set of rows): each
---{ unit, schema (the session's name), row, label, drop } for M.drop. A call that may be of
---several, in a text that does not plan, is of each.
---@param session table
---@param row table its row of flatql.routines
---@return table[]
function M.of(session, row)
  local out = {}
  local names = row[2]
  local specific = require("flatql.routine").specific(row)
  if row[3] == "procedure" and lower(specific) ~= lower(names) then
    names = { names, specific } -- (FULFILL WITH SPECIFIC PROCEDURE)
  end
  each_object(session, names, function(x, tree)
    local home, found = x.schema ~= "temp" and x.schema or nil, false
    each_node(tree, function(node)
      for _, r in ipairs(M.called(session, node, home)) do
        found = found or r.row == row
      end
    end)
    out[#out + 1] = found and x or nil
  end, row[3] == "method")
  for _, x in ipairs(require("flatql.usercast").of_routine(session, row)) do
    out[#out + 1] = x
  end
  for _, x in ipairs(require("flatql.ordering").of_routine(session, row)) do
    out[#out + 1] = x
  end
  for _, x in ipairs(require("flatql.transform").of_routine(session, row)) do
    out[#out + 1] = x
  end
  for _, x in ipairs(require("flatql.translation").of_routine(session, row)) do
    out[#out + 1] = x
  end
  return out
end

-- What a body does: what a DROP of a table, a view, a column or a period looks for with M.watch,
-- beside the views and conditions it finds itself.
M.BODIES = { routine = true, trigger = true }

---The objects that plan now; a function that gives the first that does not any more, for M.drop,
---whatever it is: a view, a routine, a trigger, a condition, a DEFAULT; and the error. A routine
---does not when a statement of its body that did does not, but for those from its first CREATE,
---ALTER or DROP on, which see what that made. only: the kinds to look at; names: of
---what goes, all objects without them. What uses it by another object that goes too is that one's.
---@param session table
---@param only table<string, boolean>?
---@param names string[]?
---@return fun(): table?, any
function M.watch(session, only, names)
  names = names or { "" }
  local before = {}
  local function place(o) -- (a row whose text changes is another)
    local list = o.drop.names
    return table.concat({ o.schema, o.kind, o.label, list and list[1].name or "" }, "\0")
  end
  each_object(session, names, function(o, _, planned, steps)
    before[place(o)] = { planned = planned, steps = steps or {} }
  end, true, only)
  return function()
    if not next(before) then
      return nil
    end
    local found, err
    each_object(session, names, function(o, _, planned, steps)
      local was = not found and before[place(o)]
      if was and steps then
        for k = 1, steps.fixed or 0 do
          if not found and steps[k] == false and was.steps[k] then
            found, err = o, steps.errs[k]
          end
        end
        if was.planned and not planned and not (found or next(steps.errs)) then
          found, err = o, steps.err -- (no routine, or one whose parameters fail)
        end
      end
    end, true, only)
    return found, err
  end
end

---The names by which a text may use a table's column that goes: the column's, the table's and those
---of the views over it, which may have the column by a *.
---@param session table
---@param column string?
---@param tname string
---@return string[]
function M.names_over(session, column, tname)
  local out, seen = { tname, column }, {}
  local views, found = {}, true
  for _, a in ipairs({ { dbs = session.dbs }, unpack(session.dbs.attached) }) do
    for _, row in ipairs(a.dbs.catalog and a.dbs.catalog.rows.tables or {}) do
      if row[3] == "view" or row[3] == "matview" then
        views[#views + 1] = row
      end
    end
  end
  while found do
    found = false
    for _, row in ipairs(views) do
      local text = not seen[row] and lower(tostring(row[6]))
      for k = 1, text and #out or 0 do
        if not seen[row] and has_word(text, word_of(out[k])) then
          seen[row], found = true, true
          out[#out + 1] = tostring(row[2])
        end
      end
    end
  end
  return out
end

---After a DROP: what broke by it (M.watch's broken) goes too with cascade, with a notice of each;
---without, refuse(x, err) raises.
---@param session table
---@param broken fun(): table?, any
---@param cascade boolean?
---@param refuse fun(x: table, err: any)
---@param run fun(s: table)
function M.follow(session, broken, cascade, refuse, run)
  M.drop(session, function()
    local x, err = broken()
    if x and not cascade then
      refuse(x, err)
    elseif x then
      require("flatql.declare").notify(session, "notice", "drop cascades to %s", x.label)
    end
    return x
  end, run)
end

---The name a node of a parsed text calls a sequence by, nextval('s') and NEXT VALUE FOR s; nil
---when it does not.
---@param node table
---@return string?
function M.sequence_of(node)
  local arg = node.kind == "call" and node.args and node.args[1]
  local text = arg and SEQUENCE_CALLS[lower(tostring(node.name))] and arg.value
  return type(text) == "string" and text or nil
end

---What calls a sequence by its name, as M.of: views, routines, triggers, DEFAULTs, conditions.
---@param session table
---@param seq table { schema (the session's name), name }, there or dropped already
---@return table[]
function M.of_sequence(session, seq)
  local sequence = require("flatql.sequence")
  local out = {}
  each_object(session, seq.name, function(x, tree)
    local found = false
    each_node(tree, function(node)
      local text = not found and M.sequence_of(node)
      if text then
        local db, name = sequence.name_in(text)
        local home = x.schema ~= "temp" and x.schema or session.dbs.current
        if lower(name) ~= lower(seq.name) then
          found = false
        elseif db then
          found = lower(db) == lower(seq.schema)
        elseif seq.schema == "temp" then
          found = not sequence.exists(session, home, name) -- (else that one takes its place)
        elseif x.kind == "default" or not sequence.exists(session, "temp", name) then
          found = lower(home) == lower(seq.schema)
        end
      end
    end)
    out[#out + 1] = found and x or nil
  end)
  return out
end

---The calls of a name in every object (M.changed): { x, at = { [place in its text] = the
---routine called } }, those whose routine is known.
---@param session table
---@param name string
---@param kept table<string, table>? the trees of the texts, for the next call of the statement
---@return table[]
function M.calls(session, name, kept)
  local out = {}
  each_object(session, name, function(x, tree, planned)
    local at, home = {}, x.schema ~= "temp" and x.schema or nil
    each_node(tree, function(node)
      local tok = node.tok or node.ntok
      if tok and type(node.name) == "string" and lower(node.name) == lower(name) then
        local list = M.called(session, node, home)
        at[tok.pos] = #list == 1 and list[1] or planned and false or nil
        x.component = x.component or node.component
      end
    end)
    if next(at) then
      out[#out + 1] = { x = x, at = at }
    end
  end, nil, nil, kept)
  return out
end

---The first object that calls another routine of a name than before (or none any longer),
---and the one it called.
---@param before table[] M.calls'
---@param after table[]
---@return table? x
---@return table? r
function M.changed(before, after)
  local now = {}
  for _, o in ipairs(after) do
    now[o.x.row] = now[o.x.row] or {}
    now[o.x.row][o.x.label] = o.at
  end
  for _, o in ipairs(before) do
    local at = (now[o.x.row] or {})[o.x.label] or {}
    for pos, r in pairs(o.at) do
      if r and not (at[pos] and at[pos].row == r.row) then
        o.x.component = r.row[3] == "procedure" and o.x.component -- (not a call in a DEFAULT)
        return o.x, r
      end
    end
  end
  return nil
end

---Drop them (CASCADE), each as its own statement would, by run(statement): what depends on
---one goes with it, so that they are looked for again after each.
---@param session table
---@param first fun(): table? the next of M.of's
---@param run fun(s: table)
function M.drop(session, first, run)
  local last
  while true do
    local x = first()
    if not x then
      return
    end
    assert(x.row ~= last, x.label) -- (each is gone after its drop)
    last = x.row
    local s = x.drop
    if s.rows then
      session.journal:push(x.unit.catalog:edit({ s.rows }, function(_, r)
        if r == x.row then
          return false
        end
        return nil
      end))
    else
      s.schema, s.cascade = x.schema, true
      if s.names then
        s.names[1].schema = x.schema
      end
      run(s)
    end
  end
end

---DROP DATABASE and DROP SCHEMA: what other databases' objects call of its routines, and name
---of its domains, distinct types, collations, XML schemas, character sets and transliterations;
---a column of a collation is of none. Refused, or with cascade dropped.
---@param session table
---@param schema string
---@param cascade boolean?
---@param run fun(s: table)?
function M.drop_schema(session, schema, cascade, run)
  local d, sc = session.dbs:unit_of(schema)
  if not d.catalog then
    return
  end
  local outer = session.dropping
  session.dropping = setmetatable({}, { __index = outer })
  -- The first object of another database that calls one of its routines or names a type.
  local function first()
    for _, row in ipairs(d.catalog.rows.routines) do
      if row[1] == sc then
        for _, x in ipairs(M.of(session, row)) do
          if x.schema ~= schema then
            return x
          end
        end
      end
    end
    local of_kind = { domains = "flatql.domain", types = "flatql.distinct" }
    of_kind.collations, of_kind.xmlschemas = "flatql.collation", "flatql.xmlschema"
    of_kind.character_sets, of_kind.translations = "flatql.usercharset", "flatql.translation"
    for t, module in pairs(of_kind) do
      local uses = require(module).uses
      for _, row in ipairs(d.catalog.rows[t]) do
        local of = { d = d, sc = sc, row = row }
        for _, x in ipairs(row[1] == sc and uses(session, of) or {}) do
          if x.schema ~= schema then
            return x
          end
        end
      end
    end
    return nil
  end
  local ok, err = pcall(function()
    local x = first()
    if x and cascade and run then
      M.drop(session, first, run)
      x = nil
    end
    if x or require("flatql.usercharset").release(session, d, sc, cascade) then
      E.raise("ERROR", "cannot drop schema %s because other objects depend on it", schema)
    end
    for _, row in ipairs(d.catalog.rows.collations) do
      if row[1] == sc then
        require("flatql.collation").release(session, d, row, sc)
      end
    end
  end)
  session.dropping = outer
  if not ok then
    error(err, 0)
  end
end

return M
