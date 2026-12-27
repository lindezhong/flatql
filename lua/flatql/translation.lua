-- Transliterations (the standard's F695, F696; 9075-2 4.2.7, 6.30, 11.45, 11.46): CREATE
-- TRANSLATION t FOR c1 TO c2 FROM FUNCTION f names a function of a text as what makes the texts of
-- a character set those of another, for TRANSLATE(x USING t).
--
-- One is a row of flatql.translations, which keeps the specific name of the function, of its own
-- database; one made FROM another has the other's function, and does not depend on it (11.45 GR
-- 2). Its names are looked for as a character set's are (usercharset.lua). CONVERT(x USING c), a
-- transcoding, is a CAST to a built-in character set (parsecharset.lua).
local E = require("flatql.error")
local T = require("flatql.types")
local catalog = require("flatql.catalog")
local charset = require("flatql.charset")
local usercharset = require("flatql.usercharset")
local NULL, lower = T.NULL, catalog.lower

local M = {}

-- The columns of flatql.translations.
local C = { schema = 1, name = 2, source = 3, target = 4, routine = 5 }

---The transliteration a name written in a statement, or in an object of the database home, means.
---@param session table
---@param written string
---@param home string?
---@return table? { d, sc, row, schema }
function M.find(session, written, home)
  return usercharset.find(session, written, home, "translations")
end

local function need(session, written, home)
  local x = M.find(session, written, home) or home and M.find(session, written)
  if not x then
    local at, name = charset.parts(written)
    E.raise("ERROR", 'translation "%s" does not exist', at and at .. "." .. name or name)
  end
  ---@cast x table
  return x
end

-- The function of a transliteration, as routine.find gives one.
local function function_of(session, x)
  local routine, name = require("flatql.routine"), lower(tostring(x.row[C.routine]))
  for _, row in ipairs(x.d.catalog.rows.routines) do
    if row[1] == x.row[C.schema] and lower(routine.specific(row)) == name then
      return { schema = session.dbs:name_of(x.d, row[1]), d = x.d, sc = row[1], row = row }
    end
  end
  E.raise("ERROR", "function %s does not exist", tostring(x.row[C.routine]))
end

-- The type of the texts of a character set that a transliteration names.
local function type_of(session, x, written)
  if not charset.known(written) then
    local row = usercharset.within(x.d.catalog, x.sc, written)
    if row then
      local at = session.dbs:name_of(x.d, row[1])
      written = catalog.quote_name(at) .. "." .. catalog.quote_name(row[2])
    end
  end
  return "text CHARACTER SET " .. written
end

---The type of what TRANSLATE(x USING t) gives.
---@param session table
---@param e table the call
---@param home string?
---@return string
function M.type_of(session, e, home)
  local x = need(session, e.opts.using.name, e.home or home)
  return type_of(session, x, tostring(x.row[C.target]))
end

---TRANSLATE(x USING t) (6.30), compiled: x of the one character set, given to the function; its
---result of the other. NULL is not given to it (GR 8 a).
---@param e table
---@param cx table
---@param compile function the planner's
---@return table
function M.compile(e, cx, compile)
  local session = cx.session
  local x = need(session, e.opts.using.name, e.home or cx.home)
  local r = function_of(session, x)
  local source = type_of(session, x, tostring(x.row[C.source]))
  local arg = compile({ kind = "cast", type = source, expr = e.args[1] }, cx).f
  local held ---@type any
  local given = {
    f = function()
      return held
    end,
  }
  local call = { kind = "call", name = r.row[2], args = { { kind = "compiled", x = given } } }
  local f = require("flatql.routine").call(call, cx, r, compile).f
  local made = {
    f = function(row)
      local v = arg(row)
      if v == NULL then
        return NULL
      end
      held = v
      return f(nil)
    end,
  }
  local target = type_of(session, x, tostring(x.row[C.target]))
  return compile({ kind = "cast", type = target, expr = { kind = "compiled", x = made } }, cx)
end

-- What depends on them --------------------------------------------------------------------------

-- fn(x) for each transliteration of a catalog whose function a routine is.
local function each_of(d, row, fn)
  local name = lower(require("flatql.routine").specific(row))
  for _, t in ipairs(d.catalog.rows.translations) do
    if t[C.schema] == row[1] and lower(tostring(t[C.routine])) == name then
      fn(t)
    end
  end
end

---What M.drop of callers.lua drops a transliteration by.
---@param row table
---@return string label
---@return table drop
function M.object(row)
  return "translation " .. row[C.name], { kind = "drop_translation", name = row[C.name] }
end

---The transliterations a routine is the function of, for callers.drop.
---@param session table
---@param row table of flatql.routines
---@return table[]
function M.of_routine(session, row)
  local out = {}
  for _, d in ipairs(require("flatql.distinct").units(session)) do
    local has = false
    for _, r in ipairs(d.catalog.rows.routines) do
      has = has or r == row
    end
    if has then
      each_of(d, row, function(t)
        local label, drop = M.object(t)
        local schema = session.dbs:name_of(d, t[C.schema])
        out[#out + 1] = { unit = d, row = t, schema = schema, label = label, drop = drop }
      end)
    end
  end
  return out
end

---The objects whose text names a transliteration (callers.drop's).
---@param session table
---@param x table { d, sc, row }
---@return table[]
function M.uses(session, x)
  local out, seen, callers = {}, {}, require("flatql.callers")
  callers.each_object(session, tostring(x.row[C.name]), function(o, tree)
    local home, found = o.schema ~= "temp" and o.schema or nil, false
    callers.each_node(tree, function(node)
      if node.kind == "call" and node.std == "translate" then
        local y = M.find(session, node.opts.using.name, node.home or home)
        found = found or y ~= nil and y.row == x.row
      end
    end)
    seen[o.row] = seen[o.row] or {} -- (a row may have two texts)
    if found and not seen[o.row][o.label] then
      seen[o.row][o.label], out[#out + 1] = true, o
    end
  end)
  return out
end

-- CREATE TRANSLATION, DROP TRANSLATION ------------------------------------------------------------

-- What the function of a transliteration must be (11.45 SR 6 b): of one text, whose character set
-- is the source, giving one of the target; one that names no character set is Unicode's, for any.
local function check_function(session, r, source, target)
  local overload = require("flatql.overload")
  local s, name = require("flatql.routine").definition(r.row, r.schema), r.row[2]
  local types = overload.signature(session, r, s.params)
  local function is_text(t)
    return t and not overload.distinct_in(t) and T.affinity(t) == "TEXT" and not T.row_type(t)
  end
  if #types ~= 1 or not is_text(types[1]) then
    E.raise("ERROR", "translation function %s must have one parameter, a character string", name)
  elseif s.returns_table or not is_text(overload.designator(session, s.returns, r.d, r.sc)) then
    E.raise("ERROR", "translation function %s must return a character string", name)
  end
  for _, x in ipairs({ { s.params[1].type, source, "take" }, { s.returns, target, "return" } }) do
    local set = charset.of_name(session, x[1], r.schema)
    if set and set ~= x[2] then
      local what = "translation function %s must %s character set %s, not %s"
      E.raise("ERROR", what, name, x[3], x[2].name, set.name)
    end
  end
end

---After CREATE OR REPLACE FUNCTION: a transliteration's function is still one.
---@param session table
---@param r table routine.lua's
function M.replaced(session, r)
  each_of(r.d, r.row, function(t)
    local sets = {}
    for k, at in ipairs({ C.source, C.target }) do
      local row = usercharset.within(r.d.catalog, t[C.schema], t[at])
      sets[k] = charset.known(t[at]) or row and charset.named(row[3])
    end
    check_function(session, r, sets[1], sets[2])
  end)
end

---CREATE TRANSLATION [db.]t FOR source TO target FROM other | [SPECIFIC] FUNCTION f [(type)]
---(11.45).
---@param session table
---@param s table
---@return integer
function M.create(session, s)
  local dbs = session.dbs
  local schema = s.schema and dbs:need_database(s.schema) or dbs.current
  dbs:holds(schema, "translation")
  local d, sc = dbs:unit_of(schema)
  if not d.catalog then
    E.raise("ERROR", "cannot create a translation in database %s", schema)
  end
  usercharset.writable(session, schema)
  if usercharset.row_of(d.catalog, sc, s.name, "translations") then
    E.raise("ERROR", 'translation "%s" already exists', s.name)
  end
  local names, sets = {}, {}
  for k, written in ipairs({ s.source, s.target }) do
    sets[k] = usercharset.resolve(session, written, schema)
    local own = usercharset.find(session, written, schema)
    local at = not own and usercharset.bound(session, written, schema)
    names[k] = at and catalog.quote_name(at) .. "." .. written or written
    usercharset.known(session, "text CHARACTER SET " .. names[k], schema)
  end
  local r ---@type table?
  if s.from then
    local x = need(session, s.from, schema)
    r = function_of(session, x)
    for k, at in ipairs({ C.source, C.target }) do
      local row = usercharset.within(x.d.catalog, x.sc, x.row[at])
      local set = charset.known(x.row[at]) or row and charset.named(row[3])
      if set and set ~= sets[k] then
        local what = "translation %s is %s character set %s, not %s"
        E.raise("ERROR", what, x.row[C.name], k == 1 and "for" or "to", set.name, sets[k].name)
      end
    end
  else
    local f = s.routine
    local at = f.schema and dbs:need_database(f.schema) or schema
    local x = { schema = at, name = f.name, types = f.types, specific = f.specific }
    local shown
    r, shown = require("flatql.routine").designated(session, x, "function")
    if not r then
      E.raise("ERROR", "function %s does not exist", shown)
    end
  end
  ---@cast r table
  if r.d ~= d or r.sc ~= sc then
    E.raise("ERROR", "a translation is by a function of its database")
  end
  check_function(session, r, sets[1], sets[2])
  T.charsets = true
  local row = { sc, s.name, names[1], names[2], require("flatql.routine").specific(r.row) }
  session.journal:push(d.catalog:insert_rows({ { "translations", row } }))
  return 0
end

---DROP TRANSLATION [IF EXISTS] [db.]t (11.46): never one in use; what goes with it is dropped where
---that is what a CASCADE of another object drops (callers.lua).
---@param session table
---@param s table
---@param run fun(s: table)
---@return integer
function M.drop(session, s, run)
  local at = s.schema and session.dbs:need_database(s.schema)
  local written = (at and catalog.quote_name(at) .. "." or "") .. catalog.quote_name(s.name)
  local x = M.find(session, written)
  if not x and s.if_exists then
    local what = 'translation "%s" does not exist, skipping'
    require("flatql.declare").notify(session, "notice", what, s.name)
    return 0
  end
  x = x or need(session, written)
  usercharset.writable(session, x.schema)
  local function first()
    return M.uses(session, x)[1]
  end
  if s.cascade then
    require("flatql.callers").drop(session, first, run)
  elseif first() then
    local what = "cannot drop translation %s because other objects depend on it"
    E.raise("ERROR", what, x.row[C.name])
  end
  session.journal:push(x.d.catalog:edit({ "translations" }, function(_, r)
    if r == x.row then
      return false
    end
    return nil
  end))
  return 0
end

return M
