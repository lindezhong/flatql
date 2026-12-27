-- The syntax of user-defined types (9075-2 11.51; PostgreSQL's CREATE TYPE t AS (...)), for
-- parser.lua, whose helpers it gets as p: CREATE TYPE and its methods' specifications, what names
-- a method in other statements, NEW t(...), x.method(...), (x AS t).method(...), t::method(...).
-- Made at the first use (parser.lua later_parsers).
--
-- A method's call is a call node with method, its name, whose first argument is the value
-- (args[1]); its own name is no function's (".street"), so that nothing takes it for one. NEW
-- t(...) is one named ".new", type the type's name, tytok where it is; t::m(...) one named "::m",
-- with static, m; TREAT and IS OF are calls with subtype, the function of structured.lua that
-- compiles them. (x AS t).m(...) and f(x AS t) have a CAST node with general for x.
local T = require("flatql.types")
local M = {}

function M.new(p)
  local is_kw, is_word, is_op = p.is_kw, p.is_word, p.is_op
  local accept_kw, accept_word, accept_op = p.accept_kw, p.accept_word, p.accept_op
  local expect_kw, expect_word, expect_op = p.expect_kw, p.expect_word, p.expect_op
  local peek, advance, name, syntax, fail_at = p.peek, p.advance, p.name, p.syntax, p.fail_at

  local P = {}

  ---SCOPE [db.]t (6.1 <scope clause>), if it is next: { schema or false, name }.
  ---@return string[]?
  function P.scope()
    if not (is_word("SCOPE") and p.is_name(1)) then
      return nil
    end
    advance(1)
    local schema, n = p.qualified()
    return { schema or false, n }
  end

  ---REF ([db.]t) [SCOPE [db.]s] (6.1 <reference type>), at the word REF: its name.
  ---@return string
  function P.ref_type()
    advance(1)
    expect_op("(")
    local schema, n = p.qualified()
    expect_op(")")
    return T.make_ref_type((schema and schema .. "." or "") .. n, P.scope())
  end

  -- What comes after an attribute's name (11.52), into a: type [DEFAULT x] [COLLATE c].
  local function attribute(a, stop)
    a.type = p.type_name(stop) or syntax()
    while true do
      local t = peek()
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
        return a
      end
    end
  end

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
      out[#out + 1] = attribute({ name = n })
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
      or is_word("METHOD")
      or is_kw("CAST")
      or is_kw("NOT")
  end

  -- REF USING type | REF FROM (a, ...) | REF IS SYSTEM GENERATED (11.51 <reference type
  -- specification>), at the word REF: { using? , from? }.
  local function representation(s, t)
    advance(1)
    if s.type or s.under then
      local what = s.type and "a distinct type has no references"
        or "the references to a subtype are its supertype's"
      fail_at(t, "SYNTAX", what)
    elseif accept_kw("USING") then
      return { using = p.type_name(type_ends) or syntax() }
    elseif accept_kw("FROM") then
      local from, seen = {}, {}
      expect_op("(")
      repeat
        local n, _, at = name(true)
        if seen[n:lower()] then
          fail_at(at, "ERROR", 'attribute "%s" specified more than once', n)
        end
        seen[n:lower()], from[#from + 1] = true, n
      until not accept_op(",")
      expect_op(")")
      return { from = from }
    end
    expect_kw("IS")
    expect_word("SYSTEM")
    expect_kw("GENERATED")
    return {}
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
        once("reference", t)
        s.reference = representation(s, t)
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
        end
        s[way] = n
      else
        break
      end
    end
    if (s.to_ref or s.to_type) and not s.under and not (s.reference and s.reference.using) then
      fail_at(peek(-1), "SYNTAX", "this CAST is one of a type with REF USING")
    end
    if s.final and s.instantiable == false then
      fail_at(peek(-1), "ERROR", "a FINAL type cannot be NOT INSTANTIABLE")
    end
    if s.attributes and s.final == nil then
      p.nonstd("CREATE TYPE without FINAL or NOT FINAL")
    end
    if P.method_next() then
      if s.type then
        p.unsupported(peek(), "a method of a distinct type")
      end
      s.methods = {}
      repeat
        s.methods[#s.methods + 1] = P.method_specification()
      until not accept_op(",")
    end
    return s
  end

  -- Methods -------------------------------------------------------------------------------

  ---Whether a method's specification is next.
  ---@return boolean
  function P.method_next()
    return is_word("METHOD")
      or (is_word("INSTANCE") or is_word("STATIC") or is_word("CONSTRUCTOR")) and is_word(
        "METHOD",
        1
      )
      or is_word("OVERRIDING")
  end

  ---[INSTANCE | STATIC | CONSTRUCTOR] METHOD: which, instance without one.
  ---@return string
  function P.method_kind()
    local kind = "instance"
    if not is_word("METHOD") then
      kind = peek().value:lower()
      advance(1)
    end
    expect_word("METHOD")
    return kind
  end

  -- name (parameters) [RETURNS type], after METHOD, into s.
  local function signature(s)
    local t = peek()
    s.name, s.method_tok = name(true), t
    s.params = {}
    p.routine().parameters(s)
    for _, x in ipairs(s.params) do
      if x.name:lower() == "self" then
        fail_at(t, "ERROR", 'parameter name "%s" used more than once', x.name)
      end
    end
    if accept_word("RETURNS") then
      s.returns, s.returns_tok = p.routine().result_type(true)
    end
    return s
  end

  ---[OVERRIDING] [kind] METHOD name (parameters) RETURNS type [SPECIFIC name] [SELF AS RESULT]
  ---[characteristics] (9075-2 11.51 <method specification>).
  ---@return table m { kind, name, params, returns, specific?, overriding?, result?, deterministic?,
  ---data_access?, null_call? }
  function P.method_specification()
    local t = peek()
    local m = { routine = "method", overriding = accept_word("OVERRIDING") or nil }
    m.method_kind = P.method_kind()
    signature(m)
    if not m.returns then
      syntax()
    elseif accept_word("SPECIFIC") then
      m.specific_schema, m.specific = p.qualified()
    end
    while is_word("SELF") do
      advance(1)
      expect_kw("AS")
      if is_word("LOCATOR") then
        p.unsupported(peek(), "AS LOCATOR")
      end
      expect_word("RESULT")
      m.result = true
    end
    local specific = m.specific
    p.routine().characteristics(m)
    if specific and m.specific ~= specific then
      syntax()
    end
    local original = m.result
      or m.deterministic ~= nil
      or m.null_call ~= nil
      or m.data_access ~= nil
    if m.overriding and (original or m.method_kind ~= "instance") then
      fail_at(
        t,
        "SYNTAX",
        "an overriding method is an instance method, its characteristics those of the one it overrides"
      )
    elseif m.result and m.method_kind == "static" then
      fail_at(t, "SYNTAX", "a static method has no SELF")
    end
    m.line, m.col = t.line, t.col
    return m
  end

  local function behavior_next()
    return is_kw("CASCADE") or is_kw("RESTRICT")
  end

  -- [RESTRICT | CASCADE] after a change of an attribute: PostgreSQL's CASCADE is for typed tables.
  local function behavior(a)
    a.cascade = behavior_next() and p.drop_behavior() or nil
    return a
  end

  -- One of ALTER TYPE's actions but RENAME.
  local function alter_action()
    if accept_kw("ADD") then
      if P.method_next() then
        return { action = "add_method", method = P.method_specification() }
      end
      expect_word("ATTRIBUTE")
      local a = attribute({ name = (name(true)) }, behavior_next)
      return behavior({ action = "add_attribute", attribute = a })
    elseif accept_kw("DROP") then
      if accept_word("ATTRIBUTE") then
        local s = { action = "drop_attribute" }
        if accept_kw("IF") then
          expect_kw("EXISTS")
          s.if_exists = true
        end
        s.name = name(true)
        return behavior(s)
      end
      local s = { action = "drop_method", specific_method = accept_word("SPECIFIC") or nil }
      if not P.method_next() or is_word("OVERRIDING") then
        syntax()
      end
      s.method_kind = P.method_kind()
      s.name = name(true)
      s.types = not s.specific_method and p.routine().signature() or nil
      accept_kw("RESTRICT")
      return s
    end
    expect_kw("ALTER")
    expect_word("ATTRIBUTE")
    p.nonstd("ALTER ATTRIBUTE")
    local n = name(true)
    if accept_kw("SET") then
      expect_word("DATA")
    end
    expect_word("TYPE")
    local a = { name = n, type = p.type_name(behavior_next) or syntax() }
    a.collate = accept_kw("COLLATE") and p.collation_name() or nil
    return behavior({ action = "alter_attribute", attribute = a })
  end

  ---[db.]t action, ... after ALTER TYPE (9075-2 11.53): ADD ATTRIBUTE, DROP ATTRIBUTE, ADD and DROP
  ---of a method's specification; PostgreSQL's ALTER ATTRIBUTE, RENAME ATTRIBUTE a TO b, RENAME TO.
  ---@return table s { kind, schema?, name, actions = { { action, attribute?, name?, new? }... } }
  function P.alter()
    local s = { kind = "alter_type", actions = {} }
    s.schema, s.name = p.qualified()
    if accept_kw("RENAME") then
      p.nonstd("ALTER TYPE ... RENAME")
      local a = { action = "rename" }
      if not is_kw("TO") then
        expect_word("ATTRIBUTE")
        a.action, a.name = "rename_attribute", name(true)
      end
      expect_kw("TO")
      a.new = name(true)
      s.actions[1] = a.name and behavior(a) or a
      return s
    end
    s.actions[1] = alter_action()
    while accept_op(",") do
      p.nonstd("ALTER TYPE with several actions")
      s.actions[#s.actions + 1] = alter_action()
    end
    return s
  end

  -- [db.]t, a user-defined type's name, into node as a CAST's; with ref also REF(t).
  local function type_into(node, ref)
    local t = peek()
    if ref and is_word("REF") and is_op("(", 1) then
      node.type = P.ref_type()
      node.tytok = { pos = t.pos, stop = peek(-1).stop }
      return node
    end
    local schema, n = p.qualified()
    node.type = (schema and schema .. "." or "") .. n
    node.tytok = { pos = t.pos, stop = peek(-1).stop, quoted = t.quoted }
    return node
  end

  ---[db.]t or ONLY ([db.]t) (9075-2 7.6, 15.x; S111), PostgreSQL's ONLY t too, at the word ONLY,
  ---which may be a table's name.
  ---@return string? schema
  ---@return string name
  ---@return table ntok
  ---@return table? stok
  ---@return boolean? only
  function P.only()
    if peek(1).type == "eof" then
      return p.qualified()
    end
    local named = is_op("(", 1)
      and p.is_name(2)
      and (is_op(")", 3) or is_op(".", 3) and is_op(")", 5))
    if named then
      advance(2)
      local schema, n, ntok, stok = p.qualified()
      expect_op(")")
      return schema, n, ntok, stok, true
    elseif p.is_name(1) and not p.join_word(1) then
      p.nonstd("ONLY without parentheses")
      advance(1)
      local schema, n, ntok, stok = p.qualified()
      return schema, n, ntok, stok, true
    end
    return p.qualified()
  end

  ---OF [db.]t [UNDER [db.]table], after CREATE TABLE's name (11.3 <typed table clause>).
  ---@return table { type, tytok, under? }
  function P.of_type()
    advance(1)
    local of = type_into({})
    if accept_word("UNDER") then
      local schema, n = p.qualified()
      of.under = { schema = schema, name = n }
    end
    return of
  end

  ---REF IS name [SYSTEM GENERATED | USER GENERATED | DERIVED] (11.3 <self-referencing column
  ---specification>), if it is next, into s.ref.
  ---@param s table
  ---@return boolean
  function P.ref_is(s)
    if not (is_word("REF") and is_kw("IS", 1)) then
      return false
    end
    local t = peek()
    advance(2)
    if s.ref then
      fail_at(t, "SYNTAX", 'table "%s" has two self-referencing columns', s.name)
    end
    s.ref = { name = (name(true)) }
    if accept_word("DERIVED") then
      s.ref.generation = "DERIVED"
    elseif is_word("SYSTEM") or is_word("USER") then
      s.ref.generation = accept_word("SYSTEM") and "SYSTEM GENERATED"
        or accept_word("USER") and "USER GENERATED"
      expect_kw("GENERATED")
    end
    return true
  end

  ---OF [db.]t [UNDER [db.]view] [(REF IS ..., column WITH OPTIONS SCOPE [db.]t, ...)], after CREATE
  ---VIEW's name (11.32 <referenceable view specification>), into s: of, ref, options.
  ---@param s table
  function P.view_of(s)
    s.of = P.of_type()
    if not accept_op("(") then
      return
    end
    s.options = {}
    repeat
      if not P.ref_is(s) then
        local o = { name = (name(true)) }
        expect_kw("WITH")
        expect_word("OPTIONS")
        o.scope = P.scope() or syntax()
        s.options[#s.options + 1] = o
      end
    until not accept_op(",")
    expect_op(")")
  end

  ---FOR [db.]t.
  ---@return table { type, tytok }
  function P.method_of()
    expect_kw("FOR")
    return type_into({})
  end

  -- The function of an ordering or a transform (10.6 <specific routine designator>).
  local function designator()
    local f = { specific = accept_word("SPECIFIC") or nil }
    local method = p.method_at(peek(), peek(1))
    f.method_kind = method and P.method_kind() or nil
    f.kind = method and "method" or accept_word("FUNCTION") and "function"
    f.kind = f.kind or accept_word("ROUTINE") and "routine" or syntax()
    f.schema, f.name = p.qualified()
    f.types = not f.specific and p.routine().signature() or nil
    f.of = method and not f.specific and P.method_of() or nil
    return f
  end

  -- (TO SQL [WITH f], FROM SQL [WITH f]), each once, after "(" to ")" (11.67, 11.69, 11.70).
  local function transform_elements(with)
    local list, seen = {}, {}
    repeat
      local t = peek()
      local way = accept_kw("FROM") and "from_sql" or expect_kw("TO") or "to_sql"
      expect_word("SQL")
      if seen[way] then
        syntax(t)
      end
      seen[way] = true
      if with then
        expect_kw("WITH")
      end
      list[#list + 1] = { way = way, routine = with and designator() or nil }
    until not accept_op(",")
    return list
  end

  ---CREATE TRANSFORM FOR t g (elements) ... (9075-2 11.67), ALTER TRANSFORM FOR t g (ADD
  ---(elements), DROP (kinds RESTRICT | CASCADE)) ... (11.68), DROP TRANSFORM ALL | g FOR t
  ---RESTRICT | CASCADE (11.71).
  ---@param what string create, alter or drop
  ---@return table s
  function P.transform(what)
    advance(2)
    local s = { kind = what .. "_transform" }
    if what == "drop" then
      if not accept_kw("ALL") then
        s.group = (name(true))
      end
      expect_kw("FOR")
      type_into(s)
      s.cascade = p.drop_behavior()
      return s
    end
    expect_kw("FOR")
    type_into(s)
    s.groups = {}
    repeat
      if is_word("LANGUAGE") and not is_op("(", 1) then
        fail_at(peek(), "UNSUPPORTED", "transforms for a procedural language are not supported")
      end
      local g = { name = (name(true)) }
      expect_op("(")
      if what == "create" then
        g.elements = transform_elements(true)
      else
        g.actions = {}
        repeat
          local a = { add = accept_kw("ADD") and true or false }
          if not a.add then
            expect_kw("DROP")
          end
          expect_op("(")
          a.elements = transform_elements(a.add)
          a.cascade = not a.add and p.drop_behavior() or nil
          expect_op(")")
          g.actions[#g.actions + 1] = a
        until not accept_op(",")
      end
      expect_op(")")
      s.groups[#s.groups + 1] = g
    until not p.is_name(0, true)
    return s
  end

  ---SET DEFAULT TRANSFORM GROUP v, SET TRANSFORM GROUP FOR TYPE t v (19.9), if one is next.
  ---@return table? s
  function P.set_transform()
    local default = is_kw("DEFAULT") and is_word("TRANSFORM", 1)
    if not default and not (is_word("TRANSFORM") and is_kw("GROUP", 1)) then
      return nil
    end
    advance(default and 2 or 1)
    expect_kw("GROUP")
    local s = { kind = "set_session", what = "transform group" }
    if not default then
      expect_kw("FOR")
      expect_word("TYPE")
      type_into(s)
    end
    s.value = p.parse_expr()
    return s
  end

  ---CURRENT_TRANSFORM_GROUP_FOR_TYPE t (6.4), after its first word, t.
  ---@param t table
  ---@return table node
  function P.transform_group(t)
    local node =
      { kind = "call", name = ".transform_group", subtype = "transform_group", args = {} }
    node.distinct, node.star, node.line, node.col = false, false, t.line, t.col
    return type_into(node)
  end

  ---CREATE ORDERING FOR t EQUALS ONLY BY | ORDER FULL BY (RELATIVE | MAP) WITH a routine | STATE
  ---[name] (9075-2 11.65), and DROP ORDERING FOR t RESTRICT | CASCADE (11.66).
  ---@param what string create or drop
  ---@return table s
  function P.ordering(what)
    advance(2)
    expect_kw("FOR")
    local s = type_into({ kind = what .. "_ordering" })
    if what == "drop" then
      s.cascade = p.drop_behavior()
      return s
    end
    if accept_word("EQUALS") then
      expect_word("ONLY")
      s.equals = true
    else
      expect_kw("ORDER")
      expect_word("FULL")
      s.equals = false
    end
    expect_kw("BY")
    local t = peek()
    if accept_word("STATE") then
      s.by = "STATE"
      if not s.equals then
        fail_at(t, "SYNTAX", "an ordering by STATE is EQUALS ONLY")
      elseif p.is_name(0, true) then
        s.specific_schema, s.specific = p.qualified()
      end
      return s
    end
    s.by = accept_word("MAP") and "MAP" or accept_word("RELATIVE") and "RELATIVE" or syntax()
    expect_kw("WITH")
    s.routine = designator()
    return s
  end

  ---What names the method in CREATE METHOD (9075-2 11.60 <method specification designator>), into
  ---s: specific_method, or method_kind, name, params, returns?, of (its type).
  ---@param s table
  function P.method_named(s)
    if accept_word("SPECIFIC") then
      expect_word("METHOD")
      s.schema, s.name = p.qualified()
      s.specific_method = true
      return
    end
    s.method_kind = P.method_kind()
    signature(s)
    s.of = P.method_of()
  end

  ---x AS t, t at the word AS: x as a value of its supertype t (9075-2 6.17, 10.4 <generalized
  ---expression>), a CAST that keeps the value (general).
  ---@param x table
  ---@param t table the token errors are at
  ---@return table node
  function P.as_type(x, t)
    expect_kw("AS")
    local node = { kind = "cast", expr = x, general = true, line = t.line, col = t.col }
    return type_into(node)
  end

  ---t::m [(arguments)], a static method of the type t (9075-2 6.18), at the "::".
  ---@param typename string
  ---@param first table the token t starts at
  ---@param t table the token errors are at
  ---@return table node
  function P.static(typename, first, t)
    local tytok = { pos = first.pos, stop = peek(-1).stop, quoted = first.quoted }
    expect_op("::")
    local n = name(true)
    local node = { kind = "call", name = "::" .. n, static = n, type = typename, tytok = tytok }
    node.args = accept_op("(") and P.arguments() or {}
    node.distinct, node.star, node.line, node.col = false, false, t.line, t.col
    return node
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

  ---TREAT(x AS t) (9075-2 6.16), at its parenthesis.
  ---@param t table the token errors are at
  ---@return table node
  function P.treat(t)
    expect_op("(")
    local node = { kind = "call", name = ".treat", subtype = "treat", args = { p.parse_expr(0) } }
    node.distinct, node.star, node.line, node.col = false, false, t.line, t.col
    expect_kw("AS")
    type_into(node, true)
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
