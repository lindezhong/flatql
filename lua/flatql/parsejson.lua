-- The syntax of SQL/JSON (ISO/IEC 9075-2:2023; PostgreSQL gram.y's json_* rules), for
-- parser.lua, whose helpers it gets as p: call nodes with std and opts, as sqljson.lua
-- describes them. Made at the first use (parser.lua later_parsers).
local T = require("flatql.types")
local jsonpath = require("flatql.jsonpath")
local jsonvalue = require("flatql.jsonvalue")

local M = {}

-- The simplified accessor (t.j.a[1].integer()) -----------------------------------------

-- The type of an item method's result, as JSON_VALUE returns it; the others give JSON.
local RESULTS = {
  abs = "DECIMAL",
  bigint = "BIGINT",
  boolean = "BOOLEAN",
  ceiling = "DECIMAL",
  date = "DATE",
  decimal = "DECIMAL",
  double = "DOUBLE PRECISION",
  floor = "DECIMAL",
  integer = "INTEGER",
  number = "DECIMAL",
  size = "INTEGER",
  string = "TEXT",
  time = "TIME",
  time_tz = "TIMETZ",
  timestamp = "TIMESTAMP",
  timestamp_tz = "TIMESTAMPTZ",
  type = "TEXT",
}

---A member's step of a path: ."name", the name as written.
---@param name string
---@return string
function M.member(name)
  return "." .. jsonvalue.encode({ t = "s", v = name })
end

---The call an accessor stands for: JSON_QUERY(base, 'lax $steps' WITH CONDITIONAL WRAPPER),
---or JSON_VALUE returning the type of the item method it ends with; NULL ON EMPTY and ON
---ERROR.
---@param base table the column's node
---@param steps string the path after $
---@param method string? the method of the last step
---@return table node
function M.accessor(base, steps, method)
  local returning = RESULTS[method]
  return {
    kind = "call",
    name = returning and "json_value" or "json_query",
    std = returning and "json_value" or "json_query",
    args = { base, { kind = "literal", value = "lax $" .. steps } },
    opts = { returning = returning or "JSON", wrapper = not returning and "conditional" or nil },
    distinct = false,
    star = false,
  }
end

-- The words that end a type's name in SQL/JSON's clauses (RETURNING text KEEP QUOTES).
local AFTER_TYPE = {}
for w in ("FORMAT PATH WITHOUT KEEP OMIT ERROR EMPTY TRUE FALSE UNKNOWN EXISTS"):gmatch("%S+") do
  AFTER_TYPE[w] = true
end

function M.new(p)
  local is_kw, is_word, is_op = p.is_kw, p.is_word, p.is_op
  local accept_word, accept_op = p.accept_word, p.accept_op
  local expect_kw, expect_op, expect_word = p.expect_kw, p.expect_op, p.expect_word
  local advance, peek, parse_expr = p.advance, p.peek, p.parse_expr

  local P = {}

  local function type_ends()
    local t = peek()
    if t.quoted then
      return false
    end
    local w = t.value:upper()
    return AFTER_TYPE[w] or (w == "WITH" and not is_word("TIME", 1)) or false
  end

  -- RETURNING, if it is next: the standard's, unlike a statement's (flagging.lua).
  local function accept_returning()
    peek().named = is_word("RETURNING") or peek().named
    return accept_word("RETURNING")
  end

  -- A type's name, and where it is (domain.lua: a domain's).
  local function type_name()
    local first = peek()
    local ty = p.type_name(type_ends)
    if not ty then
      p.syntax()
    end
    return ty, { pos = first.pos, stop = peek(-1).stop, quoted = first.quoted }
  end

  -- [FORMAT JSON [ENCODING UTF8]]: whether it is there.
  local function format_json()
    if not (is_word("FORMAT") and is_word("JSON", 1)) then
      return false
    end
    advance(2)
    if accept_word("ENCODING") then
      local t = peek()
      if not accept_word("UTF8") then
        p.fail_at(t, "UNSUPPORTED", "only the encoding UTF8 is supported")
      end
    end
    return true
  end

  -- An expression [FORMAT JSON], appended to args.
  local function value_arg(args, o)
    args[#args + 1] = parse_expr()
    if format_json() then
      o.fmt = o.fmt or {}
      o.fmt[#args] = true
    end
  end

  -- [{NULL | ABSENT} ON NULL]: true for ABSENT, false for NULL, nil when not there.
  local function null_clause()
    local absent = is_word("ABSENT")
    if (absent or is_kw("NULL")) and is_kw("ON", 1) then
      advance(2)
      expect_kw("NULL")
      return absent
    end
    return nil
  end

  -- [{WITH | WITHOUT} UNIQUE [KEYS]]: true, false, or nil when not there.
  local function unique_clause()
    local with = is_kw("WITH")
    if (with or is_kw("WITHOUT")) and is_kw("UNIQUE", 1) then
      advance(2)
      accept_word("KEYS")
      return with
    end
    return nil
  end

  -- [RETURNING type [FORMAT JSON]] of what makes JSON: a type for its text, or JSON; nil when
  -- not there.
  local function returning_text()
    if not accept_returning() then
      return nil
    end
    local t = peek()
    local ty, tytok = type_name()
    local aff = T.affinity(ty)
    if not (aff == "TEXT" or aff == "JSON" or aff == "BLOB" or aff == "NUMERIC") then
      p.fail_at(t, "ERROR", "cannot cast type json to %s", ty:lower())
    end
    format_json()
    return ty, tytok
  end

  local function node(fname, args, std, o, t)
    return {
      kind = "call",
      name = fname,
      args = args,
      distinct = false,
      star = false,
      std = std,
      opts = o,
      syntax = true,
      line = t.line,
      col = t.col,
    }
  end

  -- The node, of the type RETURNING says.
  local function returned(e, ty, tytok)
    if not ty or T.affinity(ty) == "JSON" then
      return e
    end
    local c = { kind = "cast", expr = e, type = ty, tytok = tytok, assign = true }
    c.line, c.col = e.line, e.col
    return c
  end

  -- [KEY] k VALUE v | k : v; false (nothing read for good) when it is neither.
  local function key_value(args, o)
    if is_word("KEY") and not peek().quoted then
      local n = peek(1)
      if
        (n.type ~= "op" or n.value == "(") and (not is_word("VALUE", 1) or is_word("VALUE", 2))
      then
        advance(1)
      end
    end
    args[#args + 1] = parse_expr()
    if not accept_word("VALUE") and not p.accept_colon() then
      return false
    end
    value_arg(args, o)
    return true
  end

  local parse = {}

  -- JSON_OBJECT(k VALUE v, ... clauses), or nil: json_object(k, v, ...), SQLite's.
  function parse.json_object(fname, t)
    local args, o = {}, {}
    local start = p.save()
    if
      not (is_op(")") or is_kw("NULL") and is_kw("ON", 1) or is_word("ABSENT") and is_kw("ON", 1))
      and not is_word("RETURNING")
      and not ((is_kw("WITH") or is_kw("WITHOUT")) and is_kw("UNIQUE", 1))
    then
      if not key_value(args, o) then
        p.restore(start)
        return nil
      end
      while accept_op(",") do
        if not key_value(args, o) then
          p.syntax()
        end
      end
    end
    o.absent = null_clause() or nil
    o.unique = unique_clause() or nil
    local ty, tytok = returning_text()
    expect_op(")")
    return returned(node(fname, args, "json_object", o, t), ty, tytok)
  end

  -- JSON_ARRAY(v, ... clauses | query clauses).
  function parse.json_array(fname, t)
    if p.query_start() then
      -- (JSON_ARRAY's own definition, 6.34: the JSON_ARRAYAGG of the query's column, in the
      -- query's order; [] when it gives no rows)
      local select = p.parse_select()
      local o = { absent = true }
      if format_json() then
        o.fmt = { true }
      end
      if null_clause() == false then
        o.absent = nil
      end
      local ty, tytok = returning_text()
      expect_op(")")
      local agg = node(
        "json_arrayagg",
        { { kind = "column", name = "a", line = t.line, col = t.col } },
        nil,
        o,
        t
      )
      local sub = { kind = "select", distinct = false, columns = { { expr = agg, text = fname } } }
      sub.from = { { select = select, alias = "q", columns = { "a" }, one_column = true } }
      local empty = { kind = "cast", expr = { kind = "literal", value = "[]" }, type = "JSON" }
      local whole = { { kind = "subquery", select = sub, line = t.line, col = t.col }, empty }
      return returned(node("coalesce", whole, nil, nil, t), ty, tytok)
    end
    local args, o = {}, {}
    if not is_op(")") and not is_word("RETURNING") then
      repeat
        value_arg(args, o)
      until not accept_op(",")
    end
    local absent = null_clause()
    local ty, tytok = returning_text()
    expect_op(")")
    if absent == nil and not o.fmt then
      return returned(node(fname, args, nil, nil, t), ty, tytok)
    end
    o.absent = absent ~= false or nil
    return returned(node(fname, args, "json_array", o, t), ty, tytok)
  end

  function parse.json_objectagg(fname, t)
    local args, o = {}, {}
    if not key_value(args, o) then
      p.syntax()
    end
    o.absent = null_clause() or nil
    o.unique = unique_clause() or nil
    local ty, tytok = returning_text()
    expect_op(")")
    return node(fname, args, nil, o, t), ty or true, tytok
  end

  function parse.json_arrayagg(fname, t)
    local args, o = {}, {}
    value_arg(args, o)
    local order
    if is_kw("ORDER") then
      advance(1)
      expect_kw("BY")
      order = p.order_terms()
    end
    o.absent = null_clause() ~= false or nil
    local ty, tytok = returning_text()
    expect_op(")")
    local e = node(fname, args, nil, o, t)
    e.order_by = order
    return e, ty or true, tytok
  end

  -- JSON(x [FORMAT JSON] [WITH | WITHOUT UNIQUE KEYS] [RETURNING JSON]), or nil for json(x).
  function parse.json(fname, t)
    if is_op(")") then
      return nil
    end
    local start = p.save()
    local args, o = {}, {}
    value_arg(args, o)
    local unique = unique_clause()
    if is_op(",") or (unique == nil and not o.fmt and not is_word("RETURNING")) then
      p.restore(start)
      return nil
    end
    o.unique, o.fmt = unique or nil, nil
    local ty, tytok = returning_text()
    expect_op(")")
    return returned(node(fname, args, "json", o, t), ty, tytok)
  end

  function parse.json_scalar(fname, t)
    local args = { parse_expr() }
    local ty, tytok = returning_text()
    expect_op(")")
    return returned(node(fname, args, "json_scalar", {}, t), ty, tytok)
  end

  function parse.json_serialize(fname, t)
    local args = {}
    value_arg(args, {})
    local at = peek(1)
    local ty, tytok = returning_text()
    if ty and T.affinity(ty) == "JSON" then
      p.fail_at(at, "ERROR", "JSON_SERIALIZE returns a character or binary string, not JSON")
    end
    expect_op(")")
    local e = node(fname, args, "json_serialize", {}, t)
    return ty and returned(e, ty, tytok) or e
  end

  -- What a query function says for no item or an error: { kind, arg? (DEFAULT's) }, from
  -- kinds, before ON EMPTY or ON ERROR.
  local function behavior(args)
    local b
    if is_kw("DEFAULT") then
      advance(1)
      args[#args + 1] = parse_expr()
      b = { kind = "default", arg = #args }
    elseif is_kw("NULL") then
      advance(1)
      b = { kind = "null" }
    elseif accept_word("EMPTY") then
      b = { kind = accept_word("OBJECT") and "empty object" or "empty" }
      if b.kind == "empty" then
        accept_word("ARRAY")
      end
    else
      for _, w in ipairs({ "ERROR", "TRUE", "FALSE", "UNKNOWN" }) do
        if is_word(w) then
          advance(1)
          b = { kind = w:lower() }
          break
        end
      end
    end
    return b
  end

  local KINDS = {
    exists = { ["true"] = true, ["false"] = true, unknown = true, error = true },
    value = { null = true, error = true, default = true },
    query = { null = true, error = true, default = true, empty = true, ["empty object"] = true },
  }

  -- [b ON EMPTY] [b ON ERROR] into o.
  local function behaviors(args, o, kinds)
    while not (o.on_error or is_op(")") or is_op(",")) do
      local t = peek()
      local b = behavior(args)
      if not b then
        p.syntax(t)
      end
      expect_kw("ON")
      local on = peek()
      local clause = accept_word("EMPTY") and "on_empty" or "on_error"
      if clause == "on_error" then
        expect_word("ERROR")
      end
      if not KINDS[kinds][b.kind] or (kinds == "exists" or o.on_empty) and clause == "on_empty" then
        p.syntax(KINDS[kinds][b.kind] and on or t)
      end
      o[clause] = b
    end
  end
  P.behaviors = behaviors

  -- [PASSING v [FORMAT JSON] AS name, ...] into args and o.names.
  local function passing(args, o)
    if not accept_word("PASSING") then
      return
    end
    o.names = {}
    repeat
      value_arg(args, o)
      if o.fmt and o.fmt[#args] then
        args[#args] = { kind = "cast", expr = args[#args], type = "JSON" }
        o.fmt = nil
      end
      expect_kw("AS")
      local n, quoted = p.name()
      o.names[#o.names + 1] = { name = n, quoted = quoted and true or nil }
    until not accept_op(",")
  end
  P.passing = passing

  -- [WITHOUT [ARRAY] WRAPPER | WITH [CONDITIONAL | UNCONDITIONAL] [ARRAY] WRAPPER]
  -- [{KEEP | OMIT} QUOTES [ON SCALAR STRING]] into o.
  local function wrapper(o)
    if is_kw("WITHOUT") then
      advance(1)
      accept_word("ARRAY")
      expect_word("WRAPPER")
    elseif is_kw("WITH") then
      advance(1)
      o.wrapper = accept_word("CONDITIONAL") and "conditional" or "with"
      if o.wrapper == "with" then
        accept_word("UNCONDITIONAL")
      end
      accept_word("ARRAY")
      expect_word("WRAPPER")
    end
    local t = peek()
    if is_word("KEEP") or is_word("OMIT") then
      o.omit_quotes = is_word("OMIT") or nil
      advance(1)
      expect_word("QUOTES")
      if is_kw("ON") and is_word("SCALAR", 1) then
        advance(2)
        expect_word("STRING")
      end
      if o.omit_quotes and o.wrapper then
        p.fail_at(t, "ERROR", "OMIT QUOTES must not be specified when WITH WRAPPER is used")
      end
    end
  end
  P.wrapper = wrapper

  local function query_function(kinds, returns)
    return function(fname, t)
      local args, o = {}, {}
      value_arg(args, o)
      o.fmt = nil -- (its text is JSON in any case)
      expect_op(",")
      args[2] = parse_expr()
      passing(args, o)
      o.returning = returns
      if returns and accept_returning() then
        o.returning, o.returning_tok = type_name()
        if kinds == "query" then
          format_json()
        end
      end
      if kinds == "query" then
        wrapper(o)
      end
      behaviors(args, o, kinds)
      expect_op(")")
      return node(fname, args, "json_" .. kinds, o, t)
    end
  end
  parse.json_exists = query_function("exists", nil)
  parse.json_value = query_function("value", "TEXT")
  parse.json_query = query_function("query", "JSON")

  -- An item method's arguments after its "(", as the path language writes them.
  local function method_args()
    local out = {}
    while not is_op(")") do
      if #out > 0 then
        expect_op(",")
      end
      local sign = (accept_op("-") and "-") or (accept_op("+") and "+") or ""
      local t = peek()
      if t.type == "integer" then
        out[#out + 1] = sign .. p.source(t)
      elseif t.type == "string" and sign == "" then
        out[#out + 1] = jsonvalue.encode({ t = "s", v = t.value })
      else
        p.syntax()
      end
      advance(1)
    end
    advance(1)
    return "(" .. table.concat(out, ", ") .. ")"
  end

  ---What follows a column's name: .member, .'member', .*, [subscripts], .method(), as an
  ---accessor's call (M.accessor). Of a.b.c the column is b of the table a, unless there is a
  ---column c of a table b in a schema a: accessor.schema has what that one needs
  ---(planner.lua).
  ---@param c table the column's node, of two names or three
  ---@return table node
  function P.accessor(c)
    local first, base, steps, member = peek(), c, {}, nil
    if c.schema then
      base = { kind = "column", table = c.schema, name = c.table, tok = c.ttok, ttok = c.stok }
      base.quoted = c.ttok.quoted
      steps[1], member = M.member(c.name), c.name
    end
    local own = #steps
    -- The same steps one by one, for a column that is a row (sqlrow.lua walk).
    local path = own == 1 and { { name = c.name, text = steps[1] } } or {}
    local has_field = false
    local method, last, failed ---@type string?, table?, any
    local element = c ---@type table? t.c[1][2] of an array: its element (planner.lua accessor)
    repeat
      local t = peek()
      method, last = nil, nil
      if p.subscript() then
        t.accessor, last = true, t -- (not flagged)
        steps[#steps + 1] = "[" .. t.value .. "]"
        local index = element and p.subscript(t)
        local at = element and index or p.subscript(t)
        element = index and { kind = "element", expr = element, index = index }
        path[#path + 1] = { index = at or nil, text = steps[#steps] }
        advance(1)
      else
        expect_op(".")
        element = nil
        if accept_op("*") then
          steps[#steps + 1] = ".*"
          path[#path + 1] = { text = ".*" }
        else
          local n, quoted = p.name(true)
          if is_op("(") then
            -- The arguments of a method of a structured type (parsetype.lua), and, as the path
            -- language writes them, of an item method.
            advance(1)
            local at = p.save()
            local args = p.arguments()
            local after = p.save()
            p.restore(at)
            local ok, text = pcall(quoted and p.syntax or method_args)
            p.restore(after)
            method = n:lower()
            failed = failed or not ok and text or nil
            steps[#steps + 1] = "." .. method .. (ok and text or "()")
            path[#path + 1] = { method = n, args = args, text = steps[#steps] }
            has_field = true
          else
            member = n
            steps[#steps + 1] = M.member(n)
            path[#path + 1], has_field = { name = n, text = steps[#steps] }, true
          end
        end
      end
    until not (is_op(".") or p.subscript())
    local text = table.concat(steps)
    local ok, err = pcall(jsonpath.parse, "lax $" .. text)
    if not ok and not failed then
      local message = type(err) == "table" and err.message or tostring(err)
      failed = select(2, pcall(p.fail_at, first, "ERROR", "%s", message))
    end
    local called = false
    for _, step in ipairs(path) do
      called = called or step.method ~= nil
    end
    if failed and not called then
      error(failed, 0)
    end
    local made = M.accessor(base, failed and "" or text, method)
    for _, step in ipairs(failed and path or {}) do -- (nodes that are walked: the call's own)
      for k, a in ipairs(step.args or {}) do
        made.args[#made.args + 1] = a
        step.first, step.count = step.first or #made.args, k
      end
    end
    made.line, made.col = first.line, first.col
    made.accessor = { name = member, element = element, path = path, has_field = has_field }
    made.accessor.failed = failed
    if c.schema then
      made.accessor.schema = { name = c.name, tok = c.tok, steps = table.concat(steps, "", 2) }
      made.accessor.column_node = c
    end
    if last and #steps == own + 1 then
      last.subscript = made -- t.c [1] may be an alias (parser.lua result_columns)
      made.accessor.column = c
    end
    return made
  end

  ---Of an accessor made that ends with .*, what is before that: t.a of t.a.*, whose fields it
  ---gives when it is a row (sqlrow.lua spread).
  ---@param made table
  ---@return table? node
  function P.before_star(made)
    local a = made.accessor
    local n = #a.path
    if a.path[n].text ~= ".*" then
      return nil
    elseif n == 1 then
      return made.args[1]
    elseif n == 2 and a.schema and a.path[1].name then
      return a.column_node
    end
    local out, path = {}, {}
    for k, v in pairs(made) do
      out[k] = v
    end
    for k = 1, n - 1 do
      path[k] = a.path[k]
    end
    out.accessor = { name = a.path[n - 1].name, path = path, has_field = true, schema = a.schema }
    return out
  end

  ---The expression e without its last subscripts: with the column of the accessor made, or what
  ---the element made is of, in its place, the nodes around it copied.
  function P.without(e, made)
    if e == made then
      return made.kind == "element" and made.expr or made.accessor.column
    end
    for k, v in pairs(e) do
      if type(v) == "table" and v.kind then
        local w = P.without(v, made)
        if w ~= v then
          local out = {}
          for k2, v2 in pairs(e) do
            out[k2] = v2
          end
          out[k] = w
          return out
        end
      end
    end
    return e
  end

  ---A call of the function fname after its "(": its node, or nil (the cursor where it was)
  ---when it has the ordinary syntax of a call. For an aggregate also what RETURNING says (a
  ---type, or true), applied by returned when its FILTER and OVER are read.
  function P.call(fname, t)
    local l = fname:lower()
    if (is_op("*") or is_kw("DISTINCT") or is_kw("ALL")) and not l:find("agg$") then
      return nil
    end
    return parse[l](fname, t)
  end

  P.returned = returned

  -- JSON_TABLE ----------------------------------------------------------------------------

  -- 'path' [AS name], where a literal is wanted.
  local function path_literal()
    local t = peek()
    if t.type ~= "string" then
      p.fail_at(t, "ERROR", "a path of JSON_TABLE must be a string literal")
    end
    advance(1)
    return t.value
  end

  -- '$."name"', a column's path when it has none.
  local function member(name)
    return '$."' .. name:gsub('[\\"]', "\\%0") .. '"'
  end

  -- A specific plan: name [{OUTER | INNER} primary] | primary {UNION | CROSS} primary ...;
  -- as { name, child?, outer } or { left, right, cross }, each with the token t it is at.
  local plan
  local function plan_primary()
    if accept_op("(") then
      local x = plan()
      expect_op(")")
      return x
    end
    local t = peek()
    return { name = p.name(), t = t }
  end
  function plan()
    local t = peek()
    local bare = not is_op("(")
    local x = plan_primary()
    if is_kw("OUTER") or is_kw("INNER") then
      if not bare then
        p.syntax()
      end
      x.outer = is_kw("OUTER")
      advance(1)
      x.child = plan_primary()
      return x
    end
    local op = is_kw("UNION") and "UNION" or is_kw("CROSS") and "CROSS"
    while op and is_kw(op) do
      advance(1)
      x = { left = x, right = plan_primary(), cross = op == "CROSS", t = t }
    end
    return x
  end

  -- PLAN DEFAULT ({OUTER | INNER} [, {UNION | CROSS}] | ...): { outer, cross }.
  local function default_plan()
    local d = { outer = true, cross = false }
    local seen = {}
    expect_op("(")
    repeat
      local what
      if is_kw("OUTER") or is_kw("INNER") then
        what, d.outer = "outer", is_kw("OUTER")
      elseif is_kw("UNION") or is_kw("CROSS") then
        what, d.cross = "cross", is_kw("CROSS")
      end
      if not what or seen[what] then
        p.syntax()
      end
      seen[what] = true
      advance(1)
    until not accept_op(",")
    expect_op(")")
    return d
  end

  ---JSON_TABLE after its "(" (gram.y json_table): its arguments (the document, the path,
  ---PASSING's values, the DEFAULTs) and what sqljson.lua json_table takes: { names, throw,
  ---plan, columns = { { name, type?, ... }, ... } }.
  function P.json_table()
    local args, s = {}, { columns = {} }
    local names = {} -- of the columns and the paths, one namespace
    local function named(name, t)
      if names[name:lower()] then
        p.fail_at(t, "ERROR", "duplicate JSON_TABLE column or path name: %s", name)
      end
      names[name:lower()] = true
    end

    local columns
    -- A scan: its path, [AS name] and, from COLUMNS on, its columns, nested the scans in it.
    local function scan()
      local t = peek()
      local x = { path = path_literal(), columns = {}, nested = {}, t = t }
      if is_kw("AS") then
        advance(1)
        t = peek()
        x.name = p.name()
        named(x.name, t)
      end
      return x
    end

    local function column(x)
      local t = peek()
      if is_word("NESTED") and (is_word("PATH", 1) or peek(1).type == "string") then
        advance(1)
        accept_word("PATH")
        local n = scan()
        columns(n)
        x.nested[#x.nested + 1] = n
        return
      end
      local c = { name = p.name(true) }
      named(c.name, t)
      x.columns[#x.columns + 1] = c
      if is_kw("FOR") then
        advance(1)
        expect_word("ORDINALITY")
        if x.ordinality then
          p.fail_at(t, "ERROR", "only one FOR ORDINALITY column is allowed")
        end
        x.ordinality, c.type = true, "INTEGER"
        return
      end
      local o = { names = s.names, column = c.name }
      c.opts = o
      c.type, c.tytok = type_name()
      if is_kw("EXISTS") then
        advance(1)
        c.exists = true
      elseif format_json() then
        c.query = true
      end
      c.path = accept_word("PATH") and path_literal() or member(c.name)
      if not c.exists then
        local w = peek()
        P.wrapper(o)
        c.query = c.query or w ~= peek() or nil
      end
      local query = c.query or T.affinity(c.type) == "JSON"
      P.behaviors(args, o, c.exists and "exists" or query and "query" or "value")
    end

    function columns(x)
      expect_word("COLUMNS")
      expect_op("(")
      repeat
        column(x)
      until not accept_op(",")
      expect_op(")")
    end

    value_arg(args, {})
    expect_op(",")
    local root = scan()
    args[2] = { kind = "literal", value = root.path }
    P.passing(args, s)
    columns(root)
    -- Their order: a path's own columns, then those of the paths nested in it (PostgreSQL).
    local function number(x)
      for _, c in ipairs(x.columns) do
        c.index = #s.columns + 1
        s.columns[c.index] = c
      end
      for _, n in ipairs(x.nested) do
        number(n)
      end
    end
    number(root)

    -- The plan: which scans are in which, and how joined.
    local function arrange(x, spec, default)
      if default then
        x.outer = default.outer
        for _, n in ipairs(x.nested) do
          arrange(n, nil, default)
          x.child = x.child and { left = x.child, right = n, cross = default.cross } or n
        end
        return x
      end
      if spec.name ~= x.name then
        local want = x.name and ('the path "%s" expected'):format(x.name)
          or "a path without a name (AS)"
        p.fail_at(spec.t, "ERROR", "invalid JSON_TABLE plan: %s", want)
      end
      x.outer = spec.outer
      local covered = {}
      local function nest(q)
        if q.left then
          return { left = nest(q.left), right = nest(q.right), cross = q.cross }
        end
        for _, n in ipairs(x.nested) do
          if n.name == q.name and not covered[n] then
            covered[n] = true
            return arrange(n, q)
          end
        end
        p.fail_at(q.t, "ERROR", 'invalid JSON_TABLE plan: no nested path "%s" here', q.name)
      end
      x.child = spec.child and nest(spec.child) or nil
      for _, n in ipairs(x.nested) do
        if not covered[n] then
          local what = n.name and ('the nested path "%s"'):format(n.name)
            or "a nested path without a name (AS)"
          p.fail_at(n.t, "ERROR", "invalid JSON_TABLE plan: %s is not in it", what)
        end
      end
      return x
    end
    local default, specific = { outer = true, cross = false }, nil
    if is_word("PLAN") then
      advance(1)
      if is_kw("DEFAULT") then
        advance(1)
        default = default_plan()
      else
        expect_op("(")
        default, specific = nil, plan()
        expect_op(")")
      end
    end
    s.plan = arrange(root, specific, default)
    if is_word("ERROR") or is_word("EMPTY") then
      s.throw = is_word("ERROR")
      advance(1)
      if not s.throw then
        accept_word("ARRAY")
      end
      expect_kw("ON")
      expect_word("ERROR")
    end
    expect_op(")")
    return args, s
  end

  local TYPES = { VALUE = "value", OBJECT = "object", ARRAY = "array", SCALAR = "scalar" }

  ---left IS [NOT] JSON [type] [WITH | WITHOUT UNIQUE [KEYS]], the cursor at JSON.
  function P.is_json(left, negated)
    local t = peek()
    expect_word("JSON")
    local o = { negated = negated or nil }
    local n = peek()
    local ty = not n.quoted and (n.type == "id" or n.type == "keyword") and TYPES[n.value:upper()]
    if ty then
      advance(1)
      o.type = ty ~= "value" and ty or nil
    end
    o.unique = unique_clause() or nil
    return node("is json", { left }, "is_json", o, t)
  end

  return P
end

return M
