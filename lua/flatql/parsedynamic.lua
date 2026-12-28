-- The syntax of cursors and of dynamic SQL (ISO/IEC 9075-2 14.1 to 14.5 and chapter 20;
-- PostgreSQL gram.y's DeclareCursorStmt, FetchStmt, PrepareStmt, ExecuteStmt, DeallocateStmt), for
-- parser.lua, whose helpers it gets as p: the statements cursor.lua and dynamic.lua run. Made at
-- the first use (parser.lua later_parsers).
local M = {}

---$n is the nth parameter of a prepared text, in whatever order they are written (PostgreSQL's).
---@param s table a statement
function M.numbered(s)
  require("flatql.callers").each_node(s, function(node)
    local n = node.kind == "param" and tostring(node.name):match("^%$(%d+)$")
    if n then
      node.index = tonumber(n)
      s.nparams = math.max(s.nparams, node.index)
    end
  end)
end

-- What PostgreSQL's PREPARE ... AS takes (gram.y PreparableStmt).
local PREPARED = { select = true, insert = true, update = true, delete = true, merge = true }

-- Binds tighter than any infix operator: a value alone.
local TIGHT = 1000

---@param p table parser.lua's helpers
---@return table<string, function> by the first word; current_of, updatability
function M.new(p)
  local peek, is_kw, is_word, is_op = p.peek, p.is_kw, p.is_word, p.is_op
  local nonstd, advance = p.nonstd, p.advance

  local function at_end(k)
    return peek(k).type == "eof" or is_op(";", k)
  end

  -- Whether PTF and a value are next, not what is named ptf: a parameter's name goes before
  -- what may follow a name.
  local function ptf_next()
    if not is_word("PTF") then
      return false
    end
    local t = peek(1)
    if t.type == "string" or t.type == "variable" then
      return true
    elseif not p.is_name(1) or is_op("=", 2) or is_op(".", 2) and is_op("=", 4) then
      return false
    end
    return not (
      is_word("VALUE", 1) and not is_kw("TO", 2) and not at_end(2)
      or is_word("WITHOUT", 1) and is_word("NESTING", 2)
    )
  end

  -- A name: an identifier, { name }; or [GLOBAL | LOCAL] and a value, an extended name (5.4),
  -- { value, scope }; or PTF and a value, a name the component procedures of a polymorphic table
  -- function are given (SQL:2016 5.4), { value, scope = "ptf" }, where one may be (ptf).
  local function dynamic_name(ptf)
    local x, t = {}, peek()
    if ptf and ptf_next() then
      advance(1)
      x.value, x.scope = p.parse_expr(TIGHT), "ptf"
      return x
    end
    if (is_word("GLOBAL") or is_word("LOCAL")) and not at_end(1) then
      local u = peek(1)
      local value = u.type == "id" and not is_word("ATTRIBUTES", 1)
      if value or u.type == "string" or u.type == "variable" then
        x.scope = is_word("GLOBAL") and "global" or "local"
        advance(1)
        t = u
      end
    end
    if t.type == "string" or t.type == "variable" or x.scope then
      x.value = p.parse_expr(TIGHT)
      if x.value.kind == "literal" then
        nonstd("a literal as an extended name")
      end
    else
      x.name = p.name()
    end
    return x
  end

  -- A text, or a value of USING: any expression (the standard's are variables).
  local function given(what)
    local e = p.parse_expr()
    if e.kind ~= "param" and e.kind ~= "column" and e.kind ~= "routine_param" then
      nonstd(what)
    end
    return e
  end

  -- PREPARE name [ATTRIBUTES text] FROM text; PostgreSQL's PREPARE name [(type, ...)] AS statement.
  local function prepare()
    local s = { kind = "prepare" }
    advance(1)
    s.name = dynamic_name()
    if s.name.name and (is_op("(") or is_kw("AS")) then
      nonstd("PREPARE ... AS")
      if is_op("(") then
        s.types = p.signature()
      end
      p.expect_kw("AS")
      local t = peek()
      s.statement = p.statement()
      if not PREPARED[s.statement.kind] then
        p.syntax(t)
      end
      M.numbered(s.statement)
      return s
    end
    if p.accept_word("ATTRIBUTES") then
      s.attributes = given("ATTRIBUTES an expression")
    end
    p.expect_kw("FROM")
    s.text = given("PREPARE FROM an expression")
    return s
  end

  -- [SQL] DESCRIPTOR and a name at token k: how many tokens the words are, or nil.
  local function descriptor_at(k)
    local n = is_word("SQL", k) and is_word("DESCRIPTOR", k + 1) and 2
      or is_word("DESCRIPTOR", k) and 1
    if not n or at_end(k + n) then
      return nil
    end
    local t = peek(k + n)
    return (p.is_name(k + n) or t.type == "string" or t.type == "variable") and n or nil
  end

  -- The name after [SQL] DESCRIPTOR.
  local function descriptor_name(ptf)
    p.accept_word("SQL")
    p.expect_word("DESCRIPTOR")
    return dynamic_name(ptf)
  end

  -- USING value, ... | USING [SQL] DESCRIPTOR name of EXECUTE and OPEN, into s.
  local function using(s)
    if not p.accept_kw("USING") then
      return
    elseif descriptor_at(0) then
      s.using_descriptor = descriptor_name(true)
      return
    end
    s.using = {}
    repeat
      s.using[#s.using + 1] = given("USING an expression")
    until not p.accept_op(",")
  end

  -- After INTO, a procedure's OUT and INOUT parameters (the standard's <fetch target list>, <into
  -- arguments>): p, name.p, p[i] (S097).
  local function target()
    local x = {}
    x.qualifier, x.target = p.qualified()
    local b = peek()
    if b.quoted == "[" then
      local q = require("flatql.parser").parse("SELECT (" .. b.value .. ")", p.file())
      x.index, b.accessor = q[1].columns[1].expr, true
      advance(1)
    end
    return x
  end
  local function targets()
    local list = {}
    repeat
      local x = target()
      x.by = p.mechanism() -- (of an XML value: 9075-14 14.1)
      list[#list + 1] = x
    until not p.accept_op(",")
    return list
  end

  -- EXECUTE IMMEDIATE text; EXECUTE name [INTO p, ... | INTO [SQL] DESCRIPTOR name] [USING ...];
  -- PostgreSQL's EXECUTE name (value, ...).
  local function execute()
    advance(1)
    if is_word("IMMEDIATE") and not (at_end(1) or is_op("(", 1) or is_kw("USING", 1)) then
      advance(1)
      return { kind = "execute_immediate", text = given("EXECUTE IMMEDIATE an expression") }
    end
    local s = { kind = "execute", name = dynamic_name() }
    if s.name.name and p.accept_op("(") then
      nonstd("EXECUTE name (...)")
      s.args = is_op(")") and {} or p.expr_list(")")
      p.expect_op(")")
    else
      if p.accept_kw("INTO") then
        if descriptor_at(0) then
          s.into_descriptor = descriptor_name(true)
        else
          s.into = targets()
        end
      end
      using(s)
    end
    return s
  end

  -- ALLOCATE [SQL] DESCRIPTOR name [WITH MAX n] (20.2)
  local function allocate_descriptor()
    local s = { kind = "allocate_descriptor", name = descriptor_name() }
    if p.accept_kw("WITH") then
      p.expect_word("MAX")
      s.max = p.parse_expr()
    end
    return s
  end

  -- GET | SET [SQL] DESCRIPTOR name [VALUE n] item, ...: target = ITEM of GET (20.4), ITEM = value
  -- of SET (20.5).
  local function descriptor_items(kind)
    local s = { kind = kind, name = descriptor_name(true), items = {} }
    if is_word("VALUE") and not is_op("=", 1) and not is_op(".", 1) then
      advance(1)
      s.number = p.parse_expr(TIGHT)
    end
    local is_item = require("flatql.descriptor").is_item
    local set, seen = kind == "set_descriptor", {}
    local function item()
      local t = peek()
      local word = tostring(t.value):upper()
      local ptf = s.name.scope == "ptf"
      if t.quoted or not is_item(word, s.number ~= nil, set, ptf) or set and seen[word] then
        p.syntax(t)
      end
      advance(1)
      seen[word] = true
      return word
    end
    repeat
      local x = {}
      if set then
        x.item = item()
        p.expect_op("=")
        local from = peek()
        x.value = x.item == "DATA" and given("DATA an expression") or p.parse_expr()
        x.line, x.col = from.line, from.col
      else
        x.qualifier, x.target = p.qualified()
        p.expect_op("=")
        x.item = item()
      end
      s.items[#s.items + 1] = x
    until not p.accept_op(",")
    return s
  end

  -- An item's number before "(": a name, not a call of a function.
  local function item_number()
    local t = peek()
    if not p.is_name(0) then
      return p.parse_expr(TIGHT)
    end
    local of, n = p.qualified()
    return { kind = "column", table = of, name = n, line = t.line, col = t.col }
  end

  -- COPY name [VALUE n (NAME | TYPE | NAME, TYPE | DATA)] TO PTF name [VALUE n] (SQL:2016 20.6), of
  -- descriptor areas.
  local function copy_descriptor()
    advance(1)
    local s = { kind = "copy_descriptor", name = dynamic_name(true) }
    if p.accept_word("VALUE") then
      s.number, s.items = item_number(), {}
      p.expect_op("(")
      repeat
        local t = peek()
        local w = p.word()
        local before = s.items[1]
        if not (w == "TYPE" and #s.items < 2 and before ~= "TYPE" and before ~= "DATA") then
          if (w ~= "NAME" and w ~= "DATA") or before then
            p.syntax(t)
          end
        end
        s.items[#s.items + 1] = w
      until not p.accept_op(",")
      p.expect_op(")")
    end
    p.expect_kw("TO")
    local t = peek()
    s.to = dynamic_name(true)
    if s.to.scope ~= "ptf" then
      p.fail_at(t, "SYNTAX", "COPY copies a descriptor area to a PTF one: TO PTF name")
    end
    if s.number then
      p.expect_word("VALUE")
      s.to_number = item_number()
    end
    return s
  end

  -- PIPE ROW PTF name (SQL:2016 20.28)
  local function pipe_row()
    advance(2)
    local t = peek()
    local s = { kind = "pipe_row", name = dynamic_name(true) }
    if s.name.scope ~= "ptf" then
      p.syntax(t)
    end
    return s
  end

  -- DESCRIBE [INPUT | OUTPUT] name | CURSOR name STRUCTURE USING [SQL] DESCRIPTOR name [WITH |
  -- WITHOUT NESTING] (20.9)
  local function describe()
    advance(1)
    local s = { kind = "describe" }
    if (is_word("INPUT") or is_word("OUTPUT")) and not is_kw("USING", 1) then
      s.input = p.word() == "INPUT" or nil
    end
    if not s.input and is_word("CURSOR") and not is_kw("USING", 1) then
      advance(1)
      s.cursor = p.name():lower()
      p.expect_word("STRUCTURE")
    else
      s.statement = dynamic_name()
    end
    p.expect_kw("USING")
    s.descriptor = descriptor_name(true)
    if p.accept_kw("WITH") then
      p.expect_word("NESTING")
      s.nesting = true
    elseif p.accept_kw("WITHOUT") then
      p.expect_word("NESTING")
    end
    return s
  end

  -- DEALLOCATE [SQL] DESCRIPTOR name; DEALLOCATE PREPARE name; PostgreSQL's DEALLOCATE [PREPARE]
  -- name | ALL.
  local function deallocate()
    advance(1)
    if descriptor_at(0) then
      return { kind = "deallocate_descriptor", name = descriptor_name() }
    end
    local s = { kind = "deallocate" }
    if is_word("PREPARE") and not at_end(1) then
      advance(1)
    else
      nonstd("DEALLOCATE without PREPARE")
    end
    if p.accept_kw("ALL") then
      nonstd("DEALLOCATE ALL")
      s.all = true
    else
      s.name = dynamic_name()
    end
    return s
  end

  -- Cursors -----------------------------------------------------------------------------

  -- The name of a cursor into s: name, an identifier's; or ext, an extended one (5.4).
  local function cursor_name(s, ptf)
    local x = dynamic_name(ptf)
    s.name, s.ext = x.name and x.name:lower(), not x.name and x or nil
  end

  -- <cursor properties> into s, and FOR: [SENSITIVE | ASENSITIVE | INSENSITIVE] [[NO] SCROLL]
  -- CURSOR [WITH | WITHOUT HOLD] [WITH | WITHOUT RETURN] (PostgreSQL's DECLARE takes its options in
  -- any order).
  local function properties(s)
    local sens
    while not is_word("CURSOR") do
      local u = peek()
      local w = p.word()
      if w == "SCROLL" or w == "NO" then
        if w == "NO" then
          p.expect_word("SCROLL")
        end
        if s.scroll ~= nil then
          p.fail_at(u, "ERROR", "cannot specify both SCROLL and NO SCROLL")
        end
        s.scroll = w == "SCROLL"
      elseif w == "INSENSITIVE" or w == "ASENSITIVE" or w == "SENSITIVE" then
        if sens and sens ~= w then
          p.fail_at(u, "ERROR", "cannot specify both %s and %s", sens, w)
        end
        sens = w
      else
        p.syntax(u)
      end
    end
    advance(1)
    s.insensitive = sens == "INSENSITIVE" or nil
    s.sensitive = sens == "SENSITIVE" or nil
    while not is_kw("FOR") do
      local with = p.accept_kw("WITH")
      if not with then
        p.expect_word("WITHOUT")
      end
      if p.accept_word("RETURN") then
        s.with_return = with or nil
      else
        p.expect_word("HOLD")
        s.hold = with or nil
      end
    end
    advance(1)
  end

  -- FOR READ ONLY | FOR UPDATE [OF column, ...] after a cursor's query, into s.
  local function updatability(s)
    p.expect_kw("FOR")
    local u = peek()
    if p.accept_word("READ") then
      p.expect_word("ONLY")
      s.read_only = true
    elseif p.accept_kw("UPDATE") then
      s.for_update = true
      if p.accept_kw("OF") then
        s.for_update_of, s.for_update_toks = {}, {}
        repeat
          s.for_update_toks[#s.for_update_toks + 1] = peek()
          s.for_update_of[#s.for_update_of + 1] = p.name()
        until not p.accept_op(",")
      end
    else
      p.syntax(u)
    end
  end

  -- DECLARE name properties FOR query [updatability] | FOR a prepared statement's name.
  local function declare()
    local start = peek()
    advance(1)
    local s = { kind = "declare_cursor", line = start.line, col = start.col }
    s.name = p.name():lower()
    properties(s)
    if p.is_name(0) and not p.query_start(0) then
      s.statement = { name = p.name() }
      return s
    end
    s.select = p.parse_select()
    if is_kw("FOR") then
      updatability(s)
    end
    return s
  end

  -- FETCH | MOVE [direction] [FROM | IN] name [INTO p, ...] (PostgreSQL's, INTO the
  -- standard's): NEXT, PRIOR, FIRST, LAST, ABSOLUTE n, RELATIVE n, n, ALL, FORWARD [n | ALL],
  -- BACKWARD [n | ALL].
  local function fetch()
    local start = peek()
    local s = { kind = "fetch", dir = "forward", count = 1 }
    s.move = p.word() == "MOVE" or nil
    if s.move then
      nonstd("MOVE")
    end
    s.line, s.col = start.line, start.col
    local function signed(k)
      local neg = false
      if is_op("-", k) or is_op("+", k) then
        neg = is_op("-", k)
        k = k + 1
      end
      local u = peek(k)
      if u.type ~= "integer" then
        return nil
      end
      advance(k + 1)
      local n = assert(tonumber(u.value))
      return neg and -n or n
    end
    local function count(k)
      if is_kw("ALL", k) then
        advance(k + 1)
        return math.huge
      end
      return signed(k)
    end
    -- A name alone, or GLOBAL and a name: no direction.
    local alone = at_end(1) or (is_word("GLOBAL") or is_word("LOCAL")) and at_end(2)
    if not alone then
      local w = peek()
      local u = (w.type == "id" and not w.quoted or w.type == "keyword") and w.value:upper()
      if u == "NEXT" then
        advance(1)
      elseif u == "PRIOR" then
        advance(1)
        s.dir = "backward"
      elseif u == "FIRST" or u == "LAST" then
        advance(1)
        s.dir, s.count = "absolute", u == "FIRST" and 1 or -1
      elseif u == "ABSOLUTE" or u == "RELATIVE" then
        s.dir = u:lower()
        s.count = signed(1) or p.syntax(peek(1))
      elseif u == "FORWARD" or u == "BACKWARD" then
        nonstd("FETCH FORWARD / BACKWARD")
        advance(1)
        s.dir = u:lower()
        s.count = count(0) or 1
      else
        s.count = count(0) or 1
        if s.count ~= 1 then
          nonstd("FETCH n / ALL")
        end
      end
    end
    if not p.accept_kw("FROM") then
      p.accept_kw("IN")
    end
    cursor_name(s, true)
    if not s.move and is_kw("INTO") and descriptor_at(1) then
      advance(1)
      s.into_descriptor = descriptor_name(true)
    elseif not s.move and p.accept_kw("INTO") then
      s.into = targets()
    end
    return s
  end

  -- OPEN name [USING value, ...]
  local function open()
    advance(1)
    local s = { kind = "open_cursor" }
    cursor_name(s)
    using(s)
    return s
  end

  -- CLOSE name | ALL
  local function close()
    advance(1)
    local s = { kind = "close_cursor" }
    if p.accept_kw("ALL") then
      nonstd("CLOSE ALL")
      s.all = true
    else
      cursor_name(s)
    end
    return s
  end

  -- ALLOCATE an extended name, properties FOR a statement's (20.15); ALLOCATE name [CURSOR] FOR
  -- PROCEDURE p | [SPECIFIC] PROCEDURE p (20.16).
  local function allocate()
    advance(1)
    local cursor = is_kw("FOR", 1) or is_word("CURSOR", 1) and is_kw("FOR", 2) -- (its name)
    if descriptor_at(0) and not cursor then
      return allocate_descriptor()
    end
    local s = { kind = "allocate_cursor" }
    cursor_name(s)
    if s.ext then
      properties(s)
      s.statement = dynamic_name()
      return s
    end
    p.accept_word("CURSOR")
    p.expect_kw("FOR")
    p.expect_word("PROCEDURE")
    if is_word("SPECIFIC") and is_word("PROCEDURE", 1) then
      advance(2)
      s.specific = true
    elseif is_word("PROCEDURE") and p.is_name(1) then
      advance(1)
    end
    s.schema, s.procedure = p.qualified()
    s.types = not s.specific and p.signature() or nil
    return s
  end

  -- After WHERE CURRENT OF, whose token is t: a cursor's name; in a prepared text [GLOBAL |
  -- LOCAL] and an identifier (20.24).
  local function current_of(t, prepared)
    local e = { kind = "current_of", line = t.line, col = t.col }
    if prepared then
      if (is_word("GLOBAL") or is_word("LOCAL")) and p.is_name(1) and not at_end(1) then
        e.scope = p.word():lower()
      end
      e.name, e.prepared = p.name():lower(), true
    else
      cursor_name(e)
    end
    return e
  end

  return {
    PREPARE = prepare,
    EXECUTE = execute,
    DEALLOCATE = deallocate,
    DECLARE = declare,
    FETCH = fetch,
    MOVE = fetch,
    OPEN = open,
    CLOSE = close,
    ALLOCATE = allocate,
    COPY = copy_descriptor,
    PIPE = pipe_row,
    DESCRIBE = describe,
    GET = function()
      advance(1)
      return descriptor_items("get_descriptor")
    end,
    SET = function() -- (the word read)
      return descriptor_items("set_descriptor")
    end,
    current_of = current_of,
    updatability = updatability,
    target = target,
  }
end

return M
