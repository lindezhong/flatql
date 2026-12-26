-- The syntax of user-defined types (9075-2 11.51; PostgreSQL's CREATE TYPE t AS (...)), for
-- parser.lua, whose helpers it gets as p: CREATE TYPE, NEW t(...) and x.method(...). Made at the
-- first use (parser.lua later_parsers).
--
-- A method's call is a call node with method, its name, whose first argument is the value
-- (args[1]); its own name is no function's (".street"), so that nothing takes it for one. NEW
-- t(...) is one named ".new", type the type's name, tytok where it is; TREAT and IS OF are calls
-- with subtype, the function of structured.lua that compiles them.
local M = {}

function M.new(p)
  local is_kw, is_word, is_op = p.is_kw, p.is_word, p.is_op
  local accept_kw, accept_word, accept_op = p.accept_kw, p.accept_word, p.accept_op
  local expect_kw, expect_word, expect_op = p.expect_kw, p.expect_word, p.expect_op
  local peek, advance, name, syntax, fail_at = p.peek, p.advance, p.name, p.syntax, p.fail_at

  local P = {}

  -- (name type [DEFAULT x] [COLLATE c], ...), after AS (11.52): { { name, type, default?,
  -- default_sql?, collate? }... }
  local function attributes()
    local out, seen = {}, {}
    expect_op("(")
    repeat
      local n, _, t = name(true)
      if seen[n:lower()] then
        fail_at(t, "ERROR", 'attribute "%s" specified more than once', n)
      end
      seen[n:lower()] = true
      local a = { name = n, type = p.type_name() or syntax() }
      while true do
        t = peek()
        if accept_kw("DEFAULT") then
          if a.default_sql or is_op("(") then -- (a literal or a value function: 11.5)
            syntax(a.default_sql and t or nil)
          end
          a.default, a.default_sql = p.default_value()
        elseif accept_kw("COLLATE") then
          if a.collate then
            syntax(t)
          end
          a.collate = p.collation_name()
        else
          break
        end
      end
      out[#out + 1] = a
    until not accept_op(",")
    expect_op(")")
    return out
  end

  -- CAST (from AS to) WITH name, at the word CAST: which of the two of a distinct type, or of a
  -- reference, and its name.
  local function cast_option()
    advance(1)
    expect_op("(")
    local way
    if accept_word("SOURCE") then
      expect_kw("AS")
      way = accept_word("DISTINCT") and "to_distinct" or accept_word("REF") and "to_ref"
    elseif accept_word("DISTINCT") then
      expect_kw("AS")
      way = accept_word("SOURCE") and "to_source"
    elseif accept_word("REF") then
      expect_kw("AS")
      way = accept_word("SOURCE") and "to_type"
    end
    if not way then
      syntax()
    end
    expect_op(")")
    expect_kw("WITH")
    return way, (name(true))
  end

  local function type_ends()
    return is_word("FINAL")
      or is_word("INSTANTIABLE")
      or is_word("REF")
      or is_kw("CAST")
      or is_kw("NOT")
  end

  ---[db.]t [UNDER s] [AS type | (attributes)] options, after CREATE TYPE. The options come in any
  ---order, each once (S028).
  ---@return table s
  function P.create()
    local s = { kind = "create_type" }
    s.schema, s.name = p.qualified()
    if accept_word("UNDER") then
      local t = peek()
      s.under = {}
      s.under.schema, s.under.name = p.qualified()
      s.under.tok = t
    end
    if accept_kw("AS") then
      local t = peek()
      if is_op("(") then
        s.attributes = attributes()
      elseif is_word("ENUM") or is_word("RANGE") then
        p.unsupported(t, "the type " .. t.value:upper())
      else
        s.type = p.type_name(type_ends) or syntax(t)
        s.tytok = { pos = t.pos, stop = peek(-1).stop, quoted = t.quoted }
        if s.under then
          fail_at(t, "SYNTAX", "a distinct type has no supertype")
        end
      end
    end
    s.attributes = s.attributes or not s.type and {} or nil
    local seen = {}
    local function once(what, t)
      if seen[what] then
        syntax(t)
      end
      seen[what] = true
    end
    while true do
      local t = peek()
      local no = is_kw("NOT") and 1 or 0
      if is_word("FINAL", no) then
        once("final", t)
        s.final = no == 0
        if s.type and not s.final then
          fail_at(t, "SYNTAX", "a distinct type is FINAL")
        end
        advance(no + 1)
      elseif is_word("INSTANTIABLE", no) then
        once("instantiable", t)
        if s.type then
          fail_at(t, "SYNTAX", "a distinct type is not declared INSTANTIABLE")
        end
        s.instantiable = no == 0
        advance(no + 1)
      elseif is_word("REF") then
        p.unsupported(t, "the representation of references")
      elseif is_kw("CAST") and is_op("(", 1) then
        local way, n = cast_option()
        once(way, t)
        if (way == "to_ref" or way == "to_type") ~= (s.type == nil) then
          fail_at(
            t,
            "SYNTAX",
            "this CAST is not one of a %s type",
            s.type and "distinct" or "structured"
          )
        elseif not s.type then
          p.unsupported(t, "the representation of references")
        end
        s[way] = n
      else
        break
      end
    end
    if s.final and s.instantiable == false then
      fail_at(peek(-1), "ERROR", "a FINAL type cannot be NOT INSTANTIABLE")
    end
    if s.attributes and s.final == nil then
      p.nonstd("CREATE TYPE without FINAL or NOT FINAL")
    end
    for k, words in pairs({ INSTANCE = 1, STATIC = 1, CONSTRUCTOR = 1, OVERRIDING = 2, METHOD = 0 }) do
      if is_word(k) and (words == 0 or is_word("METHOD", 1) or words == 2) then
        p.unsupported(peek(), "a method")
      end
    end
    return s
  end

  ---Whether NEW t( or NEW db.t( is next.
  ---@return boolean
  function P.new_next()
    return p.is_name(1, false)
      and (is_op("(", 2) or is_op(".", 2) and p.is_name(3, true) and is_op("(", 4))
  end

  -- The arguments after "(".
  local function arguments()
    local list = is_op(")") and {} or p.expr_list(")")
    expect_op(")")
    return list
  end
  P.arguments = arguments

  ---NEW [db.]t(arguments) (9075-2 6.19).
  ---@return table node
  function P.new_value()
    local t = peek()
    expect_word("NEW")
    local first = peek()
    local schema, n = p.qualified()
    local tytok = { pos = first.pos, stop = peek(-1).stop, quoted = first.quoted }
    expect_op("(")
    local e = { kind = "call", name = ".new", type = (schema and schema .. "." or "") .. n }
    e.tytok, e.args, e.new = tytok, arguments(), true
    e.distinct, e.star, e.line, e.col = false, false, t.line, t.col
    return e
  end

  ---Whether what is in the parentheses at the cursor is x AS t: TREAT's, no function's arguments.
  ---@return boolean
  function P.treat_next()
    local depth, k = 0, 0
    repeat
      if depth == 1 and is_kw("AS", k) then
        return true
      end
      depth = depth + ((is_op("(", k) or is_op("[", k)) and 1 or 0)
      depth = depth - ((is_op(")", k) or is_op("]", k)) and 1 or 0)
      k = k + 1
    until depth == 0 or peek(k).type == "eof"
    return false
  end

  -- [db.]t, a user-defined type's name, into node as a CAST's.
  local function type_into(node)
    local t = peek()
    local schema, n = p.qualified()
    node.type = (schema and schema .. "." or "") .. n
    node.tytok = { pos = t.pos, stop = peek(-1).stop, quoted = t.quoted }
    return node
  end

  ---TREAT(x AS t) (9075-2 6.16), at its parenthesis.
  ---@param t table the token errors are at
  ---@return table node
  function P.treat(t)
    expect_op("(")
    local node = { kind = "call", name = ".treat", subtype = "treat", args = { p.parse_expr(0) } }
    node.distinct, node.star, node.line, node.col = false, false, t.line, t.col
    expect_kw("AS")
    type_into(node)
    expect_op(")")
    return node
  end

  ---x IS [NOT] OF ([ONLY] t, ...) (9075-2 8.19), at the word OF.
  ---@param x table
  ---@param negated boolean
  ---@return table node
  function P.is_of(x, negated)
    local t = peek()
    advance(1)
    expect_op("(")
    local types = {}
    repeat
      local only = is_word("ONLY") and p.is_name(1, false) and accept_word("ONLY")
      types[#types + 1] = type_into({ only = only or nil })
    until not accept_op(",")
    expect_op(")")
    local node = { kind = "call", name = ".is_of", subtype = "is_of", types = types, args = { x } }
    node.distinct, node.star, node.line, node.col = false, false, t.line, t.col
    return negated and { kind = "unary", op = "NOT", expr = node } or node
  end

  ---The method n of the value e, its arguments after the "(" at the cursor (6.17).
  ---@param e table
  ---@param n string
  ---@param t table the token errors are at
  ---@return table node
  function P.method(e, n, t)
    expect_op("(")
    return M.call(e, n, arguments(), t)
  end

  return P
end

---The node of a method's call.
---@param e table the value
---@param n string the method's name
---@param args table[]
---@param t table? a token or a node: the place
---@return table node
function M.call(e, n, args, t)
  local list = { e }
  for k, a in ipairs(args) do
    list[k + 1] = a
  end
  local node = { kind = "call", name = "." .. n, method = n, args = list }
  node.distinct, node.star = false, false
  node.line, node.col = t and t.line, t and t.col
  return node
end

return M
