-- Row values in expressions (the standard's T051; 9075-2 6.15, 7.1): ROW(x, ...) and a subquery of
-- more than one column as a value, the reference to a field, SET a.x = v, and a row's fields for
-- a comparison, compiled for planner.lua; their types for overload.lua. The values and what is
-- computed with them: rowvalue.lua.
--
-- A compiled expression that gives rows has aff "row" and t, the designator of its type.
local M = {}

local E = require("flatql.error")
local T = require("flatql.types")
local overload = require("flatql.overload")
local rows = require("flatql.rowvalue")
local distinct = require("flatql.distinct")

local NULL = T.NULL
local unpack = rawget(_G, "unpack") or rawget(table, "unpack")

local planner_module
local function planner()
  planner_module = planner_module or require("flatql.planner")
  return planner_module
end

---The row type of a compiled expression, of its declared type when it has one (whose fields have
---lengths, a designator's have none).
---@param x table
---@param session table?
---@return table? ty types.row_type's
function M.type(x, session)
  if x.distinct then
    return T.row_type(x.distinct.base)
  elseif session and overload.distinct_in(x.t) then
    return T.row_type(overload.plain(session, x.t))
  end
  return T.row_type(x.type) or T.row_type(x.t)
end

---The type of a field node: that of the field, known once it is compiled.
---@param e table
---@param cx table
---@return string?
function M.type_of(e, cx)
  if not e.t then
    planner().compile(e, cx)
  end
  return e.t or nil
end

-- What a field of the type ty at i is to the planner, its value given by f; own: the designator of
-- the rows' type, read, whose fields may be of distinct types.
local function described(f, ty, i, session, own)
  local type, realm = ty.types[i], session and session.realm
  local aff = type ~= "ANY" and planner().AFFINITY[T.affinity(type)] or nil
  local t = own and own.types[i] ~= "ANY" and own.types[i]
    or type ~= "ANY" and (overload.designator(session, type) or type)
    or nil
  local dom = overload.distinct_in(t) and overload.typed(t --[[@as string]]) or nil
  return {
    f = f,
    aff = aff,
    coll = ty.colls and ty.colls[i] or ty.pad[i] and realm and realm:collation("type:char") or nil,
    name = ty.names[i],
    type = dom and dom.name or type ~= "ANY" and type or nil,
    t = t,
    distinct = dom,
  }
end

---The field of a compiled expression's rows by its name (9075-2 6.15): NULL of a NULL row. nil when
---it gives no rows.
---@param x table
---@param name string
---@param session table
---@param at integer? its place, when another has the name too
---@param cx table? where it is read: a method without arguments may have the name (6.17), which
---the node e notes
---@param e table?
---@return table?
function M.field(x, name, session, at, cx, e)
  local ty = (x.aff == "row" or x.aff == "object") and M.type(x, session)
  if not ty then
    return nil
  end
  local i = at or rows.place(ty, name)
  if not i and ty.object and name:lower() == "specifictype" then
    return require("flatql.structured").specific_type(x, session)
  elseif not i and ty.object and cx then
    local r = require("flatql.structured").member(x, name, cx, e)
    if r then
      return r
    end
  end
  if not i then
    E.raise("ERROR", 'column "%s" not found in data type %s', name, overload.name(ty.name))
  end
  ---@cast i integer
  local f = x.f
  local r = described(function(row)
    local v = f(row)
    if v == NULL then
      return NULL
    end
    return v[i] -- (which may be false)
  end, ty, i, session, ty.own or T.row_type(x.t))
  r.const, r.param = x.const, x.param
  return r
end

---(expr).x compiled.
---@param e table { kind = "field", expr, name }
---@param cx table
---@return table
function M.compile(e, cx)
  local x = planner().compile(e.expr, cx)
  x.t = x.t or overload.type_of(e.expr, cx)
  local r = M.field(x, e.name, cx.session, e.at, cx, e)
  if not r then
    local t = overload.type_of(e.expr, cx)
    E.raise("ERROR", "type %s has no fields: it is no row", overload.name(t))
  end
  ---@cast r table
  e.t = r.t or false
  return r
end

-- The row type of an expression that may give none, or that no column is there for; nil then.
local function row_type_of(e, cx)
  local ok, t = pcall(function()
    if e.kind == "subquery" or e.accessor then
      planner().compile(e, cx) -- (its columns, its field noted)
    end
    return overload.type_of(e, cx)
  end)
  local ty = ok and T.row_type(overload.distinct_in(t) and overload.plain(cx.session, t) or t)
    or nil
  if not ty and e.kind == "call" and not e.accessor then -- a routine's
    local found, x = pcall(planner().compile, e, cx)
    ty = found and (x.aff == "row" or x.aff == "object") and M.type(x, cx.session) or nil
  end
  return ty
end

---The columns that a result column of all the fields of a row stands for (9075-2 7.12 SR 8, 9):
---(e).*, t.a.* and a.*, a table's t.* aside, which is meant first. nil when c is none of these or
---the row is JSON.
---@param c table the parser's: { star, table, schema } or { expr, all, names }
---@param cx table
---@param named fun(c: table): boolean whether FROM has the table of a star
---@return table[]? cols { ast, alias }
function M.spread(c, cx, named)
  local e = c.all
  if c.star then
    if not c.table or named(c) then
      return nil
    end
    e = { kind = "column", table = c.schema, name = c.table, tok = c.ttok, ttok = c.stok }
  elseif not e then
    return nil
  end
  local ty = row_type_of(e, cx)
  if not ty then
    if c.star or e ~= c.expr and not c.names then
      return nil -- (a table's name that FROM has not; the members of JSON)
    end
    planner().compile(e, cx) -- its own error, if it has one
    E.raise("ERROR", "type %s has no fields: it is no row", overload.name(overload.type_of(e, cx)))
  end
  ---@cast ty table
  M.check_names(c.names, ty.n)
  local cols, seen = {}, {}
  for i = 1, ty.n do
    local l = ty.names[i]:lower()
    local ast = { kind = "field", expr = e, name = ty.names[i], at = seen[l] and i or nil }
    seen[l] = true
    cols[i] = { ast = ast, alias = c.names and c.names[i] or ty.names[i] }
  end
  c.spread = cols
  return cols
end

---x.* AS (name, ...) has as many names as x.* has columns (9075-2 7.12 SR 9 a).
---@param names string[]?
---@param n integer
function M.check_names(names, n)
  if names and #names ~= n then
    E.raise("ERROR", "the names after .* are %d, its columns %d", #names, n)
  end
end

---The fields of a compiled expression's rows, each an expression: those of one row, that the first
---reads. ty: read as rows of this type (a parameter, a text).
---@param x table
---@param cx table
---@param ty table?
---@return table[]
function M.split(x, cx, ty)
  local own = ty == nil
  local of = ty or M.type(x, cx.session) --[[@as table]]
  local f, cur = x.f, NULL ---@type function, any
  local xs = {}
  for i = 1, of.n do
    xs[i] = described(function(row)
      if i == 1 then
        cur = f(row)
        if not own and cur ~= NULL then
          cur = rows.cast(cur, of.name)
        end
      end
      if cur == NULL then
        return NULL
      end
      return cur[i]
    end, of, i, cx.session, own and T.row_type(x.t) or nil)
    xs[i].const = x.const
  end
  return xs
end

---What makes the rows a compiled expression gives, of the types its fields' expressions have, rows
---of the type t.
---@param xs table[] the fields
---@param t string?
---@param session table
---@return table
function M.value(xs, t, session)
  T.rows = true
  local ty = T.row_type(overload.plain(session, t)) --[[@as table]]
  local n, const = #xs, true
  for i = 1, n do
    const = const and xs[i].const or false
  end
  return {
    f = function(row)
      local items = {}
      for i = 1, n do
        items[i] = xs[i].f(row)
      end
      return rows.new(items, ty)
    end,
    aff = "row",
    t = t,
    const = const or nil,
  }
end

---SET a.x = v, a.y.z = w (for rows PostgreSQL's; the standard has it for structured types only,
---14.15): the row a with these fields.
---@param e table { kind = "assign_field", of, sets = { { path = { name... }, expr }... } }
---@param cx table
---@return table
function M.assign(e, cx)
  local compile, session = planner().compile, cx.session
  local base = compile(e.of, cx)
  local ty = (base.aff == "row" or base.aff == "object") and M.type(base, session)
  if not ty then
    local t = overload.type_of(e.of, cx)
    local name = t and overload.name(t) or "unknown"
    E.raise("ERROR", 'cannot assign to field "%s": type %s is no row', e.sets[1].path[1], name)
  end
  ---@cast ty table
  if session and session.flagging and not ty.object then
    require("flatql.flagging").warn(session, "SET column.field")
  end
  local fs = {}
  for i, set in ipairs(e.sets) do
    local at = base
    for _, name in ipairs(set.path) do
      local inner = M.field(at, name, session)
      if not inner then
        E.raise("ERROR", "type %s has no fields: it is no row", overload.name(at.t))
      end
      at = inner --[[@as table]]
    end
    local x = compile(set.expr, cx).f
    local conv = distinct.any(session) and distinct.field(e, set.expr, at.t, cx)
    fs[i] = conv and function(row)
      return conv(x(row))
    end or x
  end
  local f, sets = base.f, e.sets
  return {
    f = function(row)
      local v = f(row)
      for i, set in ipairs(sets) do
        v = rows.assign(v, ty, set.path, fs[i](row))
      end
      return v
    end,
    aff = base.aff,
    type = base.type,
    distinct = base.distinct,
    t = base.t,
  }
end

---What t.a.x[1].y (parsejson.lua accessor) is of the row or array column x: each step a field, an
---element, or, from a JSON value on, the accessor of that. from: the first step.
---@param e table the accessor's node
---@param x table
---@param from integer
---@param cx table
---@return table
function M.walk(e, x, from, cx)
  local compile = planner().compile
  local path = e.accessor.path
  for k = from, #path do
    local step = path[k]
    local text = e.accessor.failed
    if text and (x.json or x.aff == "json") then
      error(text, 0) -- (not what SQL/JSON's path language has)
    end
    if x.json or x.aff == "json" then
      local json, texts = require("flatql.parsejson"), {}
      for j = k, #path do
        texts[#texts + 1] = path[j].text
      end
      local node =
        json.accessor({ kind = "compiled", x = x }, table.concat(texts), path[#path].method)
      local r = compile(node, cx)
      r.t = overload.type_of(node, cx)
      x = r
      break
    elseif step.index and x.aff == "array" then
      local node = { kind = "element", expr = { kind = "compiled", x = x }, index = step.index }
      local r = compile(node, cx)
      r.t = overload.type_of(node, cx)
      x = r
    elseif step.method and x.aff == "object" then
      local args = step.args
      if step.first then -- (the accessor's own arguments: parsejson.lua)
        args = { unpack(e.args, step.first, step.first + step.count - 1) }
      end
      local of = { kind = "compiled", x = x }
      local node = require("flatql.parsetype").call(of, step.method, args, e)
      local r = compile(node, cx)
      r.t = overload.type_of(node, cx)
      overload.note(step, overload.noted(node))
      x = r
    else
      local r = step.name and M.field(x, step.name, cx.session, nil, cx, step)
      if not r then
        local what = step.index and "cannot subscript type %s: it is no array"
          or "type %s has no fields: it is no row"
        E.raise("ERROR", what, x.t and overload.name(x.t) or "unknown")
      end
      x = r --[[@as table]]
    end
  end
  e.accessor.field = x
  return x
end

---The function f with the names of the type t for the fields of the rows it gives.
---@param f function
---@param t string
---@return function
function M.naming(f, t)
  local ty = T.row_type(t) --[[@as table]]
  return function(row)
    return rows.named(f(row), ty)
  end
end

---The rows of a set operation's query or of VALUES, with the names their columns' types in common
---have for the fields of rows.
---@param run function
---@param metas table[] the columns, for overload.of_column
---@param session table
---@return function run
function M.named_columns(run, metas, session)
  local types, any = {}, false
  for i, m in ipairs(metas) do
    types[i] = m.aff == "row" and T.row_type(overload.of_column(session, m)) or false
    any = any or types[i] ~= false
  end
  if not any then
    return run
  end
  return function(...)
    local out = {}
    for k, r in ipairs(run(...)) do
      out[k] = r
      for i, ty in ipairs(types) do
        local v = ty and rows.named(r[i], ty)
        if ty and v ~= r[i] then
          if out[k] == r then -- (it may be a table's own)
            out[k] = {}
            for j = 1, #types do
              out[k][j] = r[j]
            end
          end
          out[k][i] = v
        end
      end
    end
    return out
  end
end

---Whether the rows two compiled expressions give are equal when their keys are: of the same
---types, field by field, no text beside a number.
---@param l table
---@param r table
---@param session table
---@return boolean
function M.alike(l, r, session)
  local a, b = M.type(l, session), M.type(r, session)
  if not a or not b or a.n ~= b.n then
    return false
  end
  for i = 1, a.n do
    if a.types[i] == "ANY" or a.types[i] ~= b.types[i] then
      return false
    end
  end
  return true
end

---The DEFAULT of a column of a row type is NULL, if it has one (9075-2 11.5 SR 4).
---@param type string? the column's
---@param default table? parsed
function M.only_null(type, default)
  if default and T.row_type(type) and not (default.kind == "literal" and default.value == NULL) then
    E.raise("ERROR", "the default of a column of a row type can only be NULL")
  end
end

return M
