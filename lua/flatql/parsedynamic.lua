-- The syntax of dynamic SQL (ISO/IEC 9075-2 chapter 20; PostgreSQL gram.y's PrepareStmt,
-- ExecuteStmt and DeallocateStmt), for parser.lua, whose helpers it gets as p: the statements
-- dynamic.lua runs. Made at the first use (parser.lua dynamic_parsers).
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
---@return table<string, fun(): table> by the first word
function M.new(p)
  local peek, is_kw, is_word, is_op = p.peek, p.is_kw, p.is_word, p.is_op
  local nonstd, advance = p.nonstd, p.advance

  local function at_end(k)
    return peek(k).type == "eof" or is_op(";", k)
  end

  -- A name: an identifier, { name }; or [GLOBAL | LOCAL] and a value, an extended name (5.4),
  -- { value, scope }.
  local function dynamic_name()
    local x, t = {}, peek()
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

  -- PREPARE name FROM text; PostgreSQL's PREPARE name [(type, ...)] AS statement.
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
    p.expect_kw("FROM")
    s.text = given("PREPARE FROM an expression")
    return s
  end

  -- EXECUTE IMMEDIATE text; EXECUTE name [USING value, ...]; PostgreSQL's EXECUTE name (value,
  -- ...).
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
    elseif p.accept_kw("USING") then
      s.using = {}
      repeat
        s.using[#s.using + 1] = given("USING an expression")
      until not p.accept_op(",")
    end
    return s
  end

  -- DEALLOCATE PREPARE name; PostgreSQL's DEALLOCATE [PREPARE] name | ALL.
  local function deallocate()
    advance(1)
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

  return { PREPARE = prepare, EXECUTE = execute, DEALLOCATE = deallocate }
end

return M
