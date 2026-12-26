-- The types of a prepared text's parameters (PREPARE; 9075-2 20.6 GR 5): each ? is of the type
-- its place asks for: the other side of a comparison, the column it is stored in, a routine's
-- parameter. PostgreSQL finds them so too, and takes what nothing tells for a text, as here.
--
-- While a text is prepared (dynamic.lua), session.typing has the types found, by the
-- parameters' numbers, and planner.lua calls note for each expression compiled. The type then
-- stays with the node (ptype): overload.lua type_of knows it, and EXECUTE converts to it.
local E = require("flatql.error")
local T = require("flatql.types")
local overload = require("flatql.overload")

local NULL = T.NULL
local lower = string.lower
local M = {}

-- { type = a type's name, key = its designator (overload.lua) }; ANY: a place that takes
-- values of any type, which stay as they are.
local ANY = { type = "text" }
local TEXT = { type = "text", key = "CLOB" }
M.ANY, M.TEXT = ANY, TEXT

local function of_name(session, name, home)
  return { type = name, key = overload.designator(session, name, nil, nil, home), home = home }
end

local INTERVALS = {
  ["INTERVAL DAY"] = "interval day to second",
  ["INTERVAL YEAR"] = "interval year to month",
}

-- A type by its designator alone.
local function of_key(key)
  if not key then
    return ANY
  end
  local of, kind = overload.element_type(key)
  if of then
    return { type = of_key(of).type .. " " .. kind, key = key }
  end
  -- A literal's length is not its other side's.
  return (key == "CHAR" or key == "TEXT") and TEXT
    or { type = INTERVALS[key] or overload.name(key), key = key }
end

---The name of a type for a value to be converted to, without a length.
---@param key string its designator
---@return string
function M.named(key)
  return (key == "CHAR" or key == "VARCHAR") and "text"
    or INTERVALS[key] and "interval" -- (of any field)
    or of_key(key).type
end

local function param(e)
  return type(e) == "table" and e.kind == "param" and e or nil
end

-- The type of the k-th field of a row type, nil for another type; with the lengths of its name when
-- it has one.
local function field_of(session, t, k)
  local own = t and t.key and T.row_type(t.key) or nil
  local key = own and own.types[k]
  if not key or key == "ANY" then
    return key and ANY or nil
  end
  local named = t.type and T.row_type(t.type)
  return named and named.types[k] and of_name(session, named.types[k], t.home) or of_key(key)
end

-- e is of type t, unless its type is known. The elements of a row written there are of its fields'
-- types (20.6 SR 4: the subfields of a declared type).
local function set(session, e, t)
  local x = param(e)
  local typing = session.typing
  if x and not typing[x.index] then
    typing[x.index] = t
  elseif type(e) == "table" and e.kind == "vector" then
    for k, item in ipairs(e.list) do
      local of = field_of(session, t, k)
      if of then
        set(session, item, of)
      end
    end
  end
end
M.set = set

---The type of an expression that is compiled: its declared type's name where it has one.
---@param e table
---@param cx table
---@return table? nil: a parameter without one yet, or NULL
local function type_of(e, cx)
  if e.kind == "param" then
    return cx.session.typing[e.index]
  elseif e.kind == "typed" then -- (alike's)
    return e.t
  elseif e.kind == "literal" and e.value == NULL then
    return nil
  end
  local key = overload.type_of(e, cx)
  if e.kind == "column" or e.kind == "colref" then
    local ok, x = pcall(require("flatql.planner").compile, e, cx)
    if ok and x.type and key then
      return { type = x.type, key = key, home = cx.home }
    end
  end
  return of_key(key)
end
M.type_of = type_of

-- The parameters of a list are of the type of the others (9.5), and those in its rows of the types
-- of the others' fields. cxs: the contexts of the list's expressions, when they are not all cx.
local function alike(list, cx, cxs)
  local width = 0
  for _, e in ipairs(list) do
    width = e.kind == "vector" and math.max(width, #e.list) or width
  end
  for k = 1, width do
    local items, own = {}, {}
    for i, e in ipairs(list) do
      local at = cxs and cxs[i] or cx
      local x = e.kind == "vector" and e.list[k] or nil
      if not x and e.kind ~= "vector" and not param(e) then
        local t = field_of(cx.session, type_of(e, at), k)
        x = t and { kind = "typed", t = t } or nil
      end
      if x then
        items[#items + 1], own[#own + 1] = x, at
      end
    end
    alike(items, cx, own)
  end
  local first, any, keys, n = nil, false, {}, 0
  local names ---@type string[]? a declared row type's, which a row written there has not
  local rest = {}
  for i, e in ipairs(list) do
    if param(e) and not cx.session.typing[e.index] then
      rest[#rest + 1] = e
    else
      local t = type_of(e, cxs and cxs[i] or cx)
      if t then
        first = first or t
        local row = e.kind ~= "vector" and t.key and T.row_type(t.key) or nil
        names = names or row and row.names or nil
        any = any or not t.key
        n = n + 1
        keys[n] = t.key
      end
    end
  end
  if #rest == 0 or not first then
    return
  end
  local t = any and ANY or n == 1 and first or nil
  if not t then
    local key = overload.common(keys, n)
    local row = names and T.row_type(key)
    if names and row and row.n == #names then
      key = T.make_row_type(names, row.types).name
    end
    t = key == first.key and first or of_key(key)
  end
  for _, e in ipairs(rest) do
    set(cx.session, e, t)
  end
end

local INTEGER = { type = "integer", key = "INTEGER" }
local BIGINT = { type = "bigint", key = "BIGINT" }
local BOOLEAN = { type = "boolean", key = "BOOLEAN" }
local DECIMAL = { type = "numeric", key = "DECIMAL" }
local DOUBLE = { type = "double precision", key = "DOUBLE" }
local TIMESTAMPTZ = { type = "timestamp with time zone", key = "TIMESTAMPTZ" }
local INTERVAL = { type = "interval", key = "INTERVAL" }
M.BIGINT, M.BOOLEAN = BIGINT, BOOLEAN

-- The arguments of the functions of flatql, the last of a list for the rest too; "=": all
-- alike. A function that is not here takes any value.
local ARGS = {}
local function takes(names, list)
  for name in names:gmatch("%S+") do
    ARGS[name] = list
  end
end
takes(
  [[upper lower trim ltrim rtrim btrim length char_length character_length octet_length
    instr position initcap reverse normalize translate replace unicode ascii]],
  { TEXT }
)
takes("substr substring left right repeat split_part", { TEXT, INTEGER })
takes("lpad rpad", { TEXT, INTEGER, TEXT })
takes("overlay", { TEXT, TEXT, INTEGER })
takes("like_regex occurrences_regex position_regex substring_regex translate_regex", { TEXT })
takes("abs ceil ceiling floor sign trunc round", { DECIMAL, INTEGER })
takes("sum avg", { DECIMAL })
takes(
  [[sqrt exp ln log log10 log2 power pow sin cos tan cot asin acos atan atan2 sinh cosh tanh
    degrees radians]],
  { DOUBLE }
)
takes("ntile", { INTEGER })
takes("nth_value", { ANY, INTEGER })
takes("coalesce ifnull nullif greatest least mod", "=")
takes("trim_array", { ANY, INTEGER })
ARGS.split_part = { TEXT, TEXT, INTEGER }

local NOTE = {}

local BINARY = { BINARY = true, VARBINARY = true, BLOB = true }

local TRUTH = { AND = true, OR = true }
local BITS = { ["&"] = true, ["|"] = true, ["<<"] = true, [">>"] = true }

local function row_items(e)
  return e.kind == "vector" and e.list or nil
end

-- What two sides of a comparison are to each other.
local function compared(a, b, cx)
  local xs, ys = row_items(a), row_items(b)
  if xs and ys then
    for k, x in ipairs(xs) do
      if ys[k] then
        compared(x, ys[k], cx)
      end
    end
  elseif xs and (b.kind == "subquery" or b.kind == "select") then
    for k, m in ipairs(overload.columns(b) or {}) do
      if xs[k] then
        set(cx.session, xs[k], of_key(overload.of_column(cx.session, m)))
      end
    end
  elseif not (xs or ys) or not (a.kind == "subquery" or b.kind == "subquery") then
    alike({ a, b }, cx)
  end
end

NOTE["binary"] = function(e, cx)
  local session, op, a, b = cx.session, e.op, e.left, e.right
  if TRUTH[op] then
    set(session, a, BOOLEAN)
    set(session, b, BOOLEAN)
  elseif BITS[op] then
    set(session, a, BIGINT)
    set(session, b, BIGINT)
  elseif op == "->" or op == "->>" then
    set(session, b, ANY)
  elseif op == "||" then
    alike({ a, b }, cx)
    local t = type_of(a, cx) or type_of(b, cx)
    for _, x in ipairs({ a, b }) do -- 1 || ?: a text
      if param(x) and t and not (t.key and (overload.element_type(t.key) or t.key:find("B"))) then
        if session.typing[x.index] == t then
          session.typing[x.index] = TEXT
        end
      end
    end
  elseif op == "+" or op == "-" or op == "*" or op == "/" then
    local x = param(a) and b or a
    local p = param(a) or param(b)
    local t = p and not param(x) and type_of(x, cx) or nil
    local key = t and t.key or ""
    if p and key:find("^INTERVAL") and (op == "*" or op == "/") then
      set(session, p, DECIMAL)
    elseif p and (key:find("^DATE") or key:find("^TIME")) and (p == b or op == "+") then
      set(session, p, INTERVAL)
    else
      alike({ a, b }, cx)
    end
  else
    compared(a, b, cx)
  end
end

NOTE["unary"] = function(e, cx)
  set(cx.session, e.expr, e.op:upper() == "NOT" and BOOLEAN or DECIMAL)
end

NOTE["is"] = function(e, cx)
  if e.left and e.right then
    compared(e.left, e.right, cx)
  end
end

NOTE["between"] = function(e, cx)
  alike({ e.expr, e.low, e.high }, cx)
end

NOTE["inlist"] = function(e, cx)
  if e.list then
    local xs = row_items(e.expr)
    if xs then
      for _, y in ipairs(e.list) do
        compared(e.expr, y, cx)
      end
      return
    end
    local all = { e.expr }
    for _, x in ipairs(e.list) do
      all[#all + 1] = x
    end
    alike(all, cx)
  else
    local cols = overload.columns(e.select or e) or {}
    for k, x in ipairs(row_items(e.expr) or { e.expr }) do
      if cols[k] then
        set(cx.session, x, of_key(overload.of_column(cx.session, cols[k])))
      end
    end
  end
end

NOTE["quantified"] = function(e, cx)
  local cols = overload.columns(e.select or e) or {}
  for k, x in ipairs(row_items(e.left) or { e.left }) do
    if cols[k] then
      set(cx.session, x, of_key(overload.of_column(cx.session, cols[k])))
    end
  end
end

NOTE["like"] = function(e, cx)
  local binary
  for _, x in ipairs({ e.expr, e.pattern, e.escape }) do
    local t = type_of(x, cx)
    binary = binary or t and t.key and BINARY[t.key] and t
  end
  for _, k in ipairs({ "expr", "pattern", "escape" }) do
    set(cx.session, e[k], binary or TEXT)
  end
end

NOTE["case"] = function(e, cx)
  local whens, results = { e.base }, {}
  for _, w in ipairs(e.whens) do
    if e.base then
      whens[#whens + 1] = w.when
    else
      set(cx.session, w.when, BOOLEAN)
    end
    results[#results + 1] = w["then"]
  end
  results[#results + 1] = e["else"]
  alike(whens, cx)
  alike(results, cx)
end

NOTE["cast"] = function(e, cx)
  if param(e.expr) or e.expr.kind == "vector" then
    set(cx.session, e.expr, of_name(cx.session, e.type, e.home or cx.home))
  end
end

NOTE["array"] = function(e, cx)
  alike(e.list or {}, cx)
end

NOTE["period"] = function(e, cx)
  e = require("flatql.period").expand(e, cx)
  alike(e.args, cx)
  for _, a in ipairs(e.args) do
    set(cx.session, a, TIMESTAMPTZ)
  end
end

NOTE["element"] = function(e, cx)
  set(cx.session, e.index, INTEGER)
end

NOTE["assign_field"] = function(e, cx)
  local function fields(t) -- a row's, or a structured type's attributes
    local dom = overload.distinct(t)
    return T.row_type(t) or dom and dom.ty or nil
  end
  local ty = fields(overload.type_of(e.of, cx))
  for _, assigned in ipairs(e.sets) do
    local at, t = ty, nil ---@type table?, string?
    for _, name in ipairs(assigned.path) do
      local k = at and require("flatql.rowvalue").place(at, name)
      t = at and k and (at.own or at).types[k] or nil
      at = fields(t)
    end
    set(cx.session, assigned.expr, t and of_key(t) or nil)
  end
end

NOTE["assign_element"] = function(e, cx)
  local t = overload.type_of(e.of, cx)
  set(cx.session, e.index, INTEGER)
  set(cx.session, e.expr, of_key(overload.element_type(overload.collection(cx.session, t))))
end

-- An offset of a RANGE frame: a number for numbers, an interval for dates and times.
local function range_type(w, cx)
  local o = w.order_by and w.order_by[1]
  local t = o and type_of(o.expr, cx)
  local key = t and t.key or ""
  return (key:find("^DATE") or key:find("^TIME")) and INTERVAL or t or ANY
end

NOTE["call"] = function(e, cx)
  if (e.method or e.static or e.new) and overload.noted(e) then
    return -- (routine.lua typing)
  elseif e.method then -- (a mutator's value is of its attribute's type)
    local dom = overload.distinct(overload.type_of(e.args[1], cx))
    local k = dom and dom.ty and require("flatql.rowvalue").place(dom.ty, e.method)
    set(cx.session, e.args[2], dom and k and of_key(dom.ty.own.types[k]) or nil)
    return
  end
  local name, args = lower(e.name or ""), e.args or {}
  local session = cx.session
  set(session, e.filter, BOOLEAN)
  local fr = type(e.over) == "table" and e.over.frame
  if fr then
    for _, b in ipairs({ fr.start, fr.finish }) do
      set(session, b.expr, fr.type:upper() == "RANGE" and range_type(e.over, cx) or BIGINT)
    end
  end
  if overload.noted(e) or e.accessor then
    return -- (a routine's: its arguments are casts; routine.lua choose)
  end
  if name == "overlaps" then
    alike({ args[1], args[3] }, cx)
    set(session, args[1], TIMESTAMPTZ)
    set(session, args[3], TIMESTAMPTZ)
    set(session, args[2], ANY) -- the end, or how long
    set(session, args[4], ANY)
  elseif name == "lag" or name == "lead" then
    set(session, args[2], INTEGER)
    alike({ args[1], args[3] }, cx)
  elseif name == "iif" or name == "if" then
    local results = {}
    for k, a in ipairs(args) do
      if k % 2 == 1 and k < #args then
        set(session, a, BOOLEAN)
      else
        results[#results + 1] = a
      end
    end
    alike(results, cx)
  elseif ARGS[name] == "=" then
    alike(args, cx)
  else
    local list = ARGS[name]
    for k, a in ipairs(args) do
      set(session, a, list and (list[k] or list[#list]) or ANY)
    end
  end
end

---An expression just compiled while a text is prepared: the types it gives the parameters in
---it.
---@param e table
---@param cx table
function M.note(e, cx)
  local fn = NOTE[e.kind]
  if fn then
    fn(e, cx)
  end
end

---The columns of a query planned: a parameter of VALUES or of a UNION's part is of the
---column's type.
---@param session table
---@param cols table[]? its plan's last
function M.columns(session, cols)
  for _, m in ipairs(cols or {}) do
    local list, cxs = {}, {}
    local function add(x)
      if x.rows then
        for _, row in ipairs(x.rows) do
          list[#list + 1], cxs[#cxs + 1] = row[x.at], x.cx
        end
      elseif x.parts then
        for _, p in ipairs(x.parts) do
          add(p)
        end
      elseif x.ast then
        list[#list + 1], cxs[#cxs + 1] = x.ast, x.cx
      end
    end
    add(m)
    local rows = false
    for _, e in ipairs(list) do
      rows = rows or e.kind == "vector"
    end
    if #list > 1 and rows then
      alike(list, cxs[1], cxs)
    elseif #list > 1 then
      local t
      for k, e in ipairs(list) do
        if not param(e) then
          t = t or type_of(e, cxs[k])
        end
      end
      for _, e in ipairs(t and list or {}) do
        set(session, e, t)
      end
    end
  end
end

---A value stored in a column or given to a routine's parameter of a type: a parameter marker
---there is of that type. One number for two types is an error, PostgreSQL's.
---@param session table
---@param e table
---@param typename string? nil: a column without a type, which takes any value
---@param home string?
function M.stored(session, e, typename, home)
  local x = param(e)
  local row = not x and e.kind == "vector" and T.row_type(typename)
  if row then
    for k, item in ipairs(e.list) do
      M.stored(session, item, row.types[k], home)
    end
  end
  if not x then
    return
  end
  local t = typename and typename ~= "" and of_name(session, typename, home) or ANY
  local had = session.typing[x.index]
  if had and had.key and t.key and had.key ~= t.key and x.name ~= "?" then
    E.raise(
      "ERROR",
      "inconsistent types deduced for parameter %s: %s and %s",
      x.name,
      overload.name(had.key),
      overload.name(t.key)
    )
  end
  set(session, x, t)
end

---The conditions and limits of a text's queries: what no expression around them tells; and what
---is cast to a distinct type.
---@param session table
---@param tree table
function M.clauses(session, tree)
  require("flatql.callers").each_node(tree, function(node)
    if node.kind == "cast" and param(node.expr) then
      local t = of_name(session, node.type)
      if overload.distinct(t.key) then
        set(session, node.expr, t) -- (compiled, it is a CAST to the source type)
      end
    end
    set(session, node.where, BOOLEAN)
    set(session, node.having, BOOLEAN)
    set(session, node.on, BOOLEAN)
    set(session, node.limit, node.limit_percent and DECIMAL or BIGINT)
    set(session, node.offset, BIGINT)
  end)
end

return M
