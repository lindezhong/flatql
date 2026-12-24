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

local NULL = T.NULL

local planner_module
local function planner()
  planner_module = planner_module or require("flatql.planner")
  return planner_module
end

---The row type of a compiled expression, of its declared type when it has one (whose fields have
---lengths, a designator's have none).
---@param x table
---@return table? ty types.row_type's
function M.type(x)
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

-- What a field of the type ty at i is to the planner, its value given by f.
local function described(f, ty, i, session)
  local type, realm = ty.types[i], session and session.realm
  local aff = type ~= "ANY" and planner().AFFINITY[T.affinity(type)] or nil
  return {
    f = f,
    aff = aff,
    coll = ty.pad[i] and realm and realm:collation("type:char") or nil,
    name = ty.names[i],
    type = type ~= "ANY" and type or nil,
    t = type ~= "ANY" and (overload.designator(session, type) or type) or nil,
  }
end

---The field of a compiled expression's rows by its name (9075-2 6.15): NULL of a NULL row. nil when
---it gives no rows.
---@param x table
---@param name string
---@param session table
---@return table?
function M.field(x, name, session)
  local ty = x.aff == "row" and M.type(x)
  if not ty then
    return nil
  end
  local i = rows.place(ty, name)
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
  end, ty, i, session)
  r.const, r.param = x.const, x.param
  return r
end

---(expr).x compiled.
---@param e table { kind = "field", expr, name }
---@param cx table
---@return table
function M.compile(e, cx)
  local x = planner().compile(e.expr, cx)
  local r = M.field(x, e.name, cx.session)
  if not r then
    local t = overload.type_of(e.expr, cx)
    E.raise("ERROR", "type %s has no fields: it is no row", overload.name(t))
  end
  ---@cast r table
  e.t = r.t or false
  return r
end

---The fields of a compiled expression's rows, each an expression: those of one row, that the first
---reads. ty: read as rows of this type (a parameter, a text).
---@param x table
---@param cx table
---@param ty table?
---@return table[]
function M.split(x, cx, ty)
  local own = ty == nil
  local of = ty or M.type(x) --[[@as table]]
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
    end, of, i, cx.session)
    xs[i].const = x.const
  end
  return xs
end

---What makes the rows a compiled expression gives, of the types its fields' expressions have, rows
---of the type t.
---@param xs table[] the fields
---@param t string?
---@return table
function M.value(xs, t)
  T.rows = true
  local ty = T.row_type(t) --[[@as table]]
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

---SET a.x = v, a.y.z = w (PostgreSQL's; the standard has it for structured types only, 14.15): the
---row a with these fields.
---@param e table { kind = "assign_field", of, sets = { { path = { name... }, expr }... } }
---@param cx table
---@return table
function M.assign(e, cx)
  local compile, session = planner().compile, cx.session
  local base = compile(e.of, cx)
  local ty = base.aff == "row" and M.type(base)
  if not ty then
    local t = overload.type_of(e.of, cx)
    local name = t and overload.name(t) or "unknown"
    E.raise("ERROR", 'cannot assign to field "%s": type %s is no row', e.sets[1].path[1], name)
  end
  if session and session.flagging then
    require("flatql.flagging").warn(session, "SET column.field")
  end
  ---@cast ty table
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
    fs[i] = compile(set.expr, cx).f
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
    aff = "row",
    type = base.type,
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
    else
      local r = step.name and M.field(x, step.name, cx.session)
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

---Whether the rows two compiled expressions give are equal when their keys are: of the same
---types, field by field, no text beside a number.
---@param l table
---@param r table
---@return boolean
function M.alike(l, r)
  local a, b = M.type(l), M.type(r)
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
