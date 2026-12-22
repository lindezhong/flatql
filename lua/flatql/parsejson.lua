-- The syntax of SQL/JSON (ISO/IEC 9075-2:2023; PostgreSQL gram.y's json_* rules), for
-- parser.lua, whose helpers it gets as p: call nodes with std and opts, as sqljson.lua
-- describes them. Made at the first use (parser.lua later_parsers).
local T = require("flatql.types")

local M = {}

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

  local function type_name()
    local ty = p.type_name(type_ends)
    if not ty then
      p.syntax()
    end
    return ty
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
    if not accept_word("RETURNING") then
      return nil
    end
    local t = peek()
    local ty = type_name()
    local aff = T.affinity(ty)
    local w = ty:upper():match("^%a+")
    if
      not (aff == "TEXT" or aff == "JSON" or aff == "BLOB" or aff == "NUMERIC")
      or w == "NUMERIC"
      or w == "DECIMAL"
      or w == "DEC"
    then
      p.fail_at(t, "ERROR", "cannot cast type json to %s", ty:lower())
    end
    format_json()
    return ty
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
  local function returned(e, ty)
    if not ty or T.affinity(ty) == "JSON" then
      return e
    end
    return { kind = "cast", expr = e, type = ty, line = e.line, col = e.col }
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
    local ty = returning_text()
    expect_op(")")
    return returned(node(fname, args, "json_object", o, t), ty)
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
      local ty = returning_text()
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
      return returned(node("coalesce", whole, nil, nil, t), ty)
    end
    local args, o = {}, {}
    if not is_op(")") and not is_word("RETURNING") then
      repeat
        value_arg(args, o)
      until not accept_op(",")
    end
    local absent = null_clause()
    local ty = returning_text()
    expect_op(")")
    if absent == nil and not o.fmt then
      return returned(node(fname, args, nil, nil, t), ty)
    end
    o.absent = absent ~= false or nil
    return returned(node(fname, args, "json_array", o, t), ty)
  end

  function parse.json_objectagg(fname, t)
    local args, o = {}, {}
    if not key_value(args, o) then
      p.syntax()
    end
    o.absent = null_clause() or nil
    o.unique = unique_clause() or nil
    local ty = returning_text()
    expect_op(")")
    return node(fname, args, nil, o, t), ty or true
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
    local ty = returning_text()
    expect_op(")")
    local e = node(fname, args, nil, o, t)
    e.order_by = order
    return e, ty or true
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
    local ty = returning_text()
    expect_op(")")
    return returned(node(fname, args, "json", o, t), ty)
  end

  function parse.json_scalar(fname, t)
    local args = { parse_expr() }
    local ty = returning_text()
    expect_op(")")
    return returned(node(fname, args, "json_scalar", {}, t), ty)
  end

  function parse.json_serialize(fname, t)
    local args = {}
    value_arg(args, {})
    local ty = returning_text()
    expect_op(")")
    local e = node(fname, args, "json_serialize", {}, t)
    return ty and { kind = "cast", expr = e, type = ty, line = t.line, col = t.col } or e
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
