-- The syntax of what a procedure's body has of SQL/PSM (ISO/IEC 9075-4 14.4, 14.5), for parser.lua,
-- whose helpers it gets as p: variables and SET, which routine.lua runs. Made at the first use
-- (parser.lua later_parsers).
--
--   { kind = "declare_variable", vars = { { name, type, tytok } }, default? }
--   { kind = "set_variable", into = { { target, qualifier?, index? } }, expr }
local M = {}

-- What follows the name of a cursor in DECLARE.
local CURSOR = {}
for w in ("CURSOR SENSITIVE INSENSITIVE ASENSITIVE NO SCROLL BINARY"):gmatch("%S+") do
  CURSOR[w] = true
end

function M.new(p)
  local peek, is_kw, is_word, is_op = p.peek, p.is_kw, p.is_word, p.is_op
  local P = {}

  local function variable_next()
    local t = peek(2)
    return is_word("DECLARE")
      and p.is_name(1)
      and (is_op(",", 2) or p.is_name(2) and not (not t.quoted and CURSOR[t.value:upper()]))
  end

  ---DECLARE name, ... type [DEFAULT expr]; ... at a body's start, into it.
  ---@param body table[]
  function P.variables(body)
    local seen = {}
    while variable_next() do
      local s = { kind = "declare_variable", vars = {}, line = peek().line, col = peek().col }
      repeat
        p.advance(1) -- DECLARE, or a comma
        local t = peek()
        local n = p.name()
        if seen[n:lower()] then
          p.fail_at(t, "ERROR", 'variable name "%s" used more than once', n)
        end
        seen[n:lower()] = true
        s.vars[#s.vars + 1] = { name = n, mode = "variable" }
      until not is_op(",")
      local ty, tytok = p.data_type()
      for _, v in ipairs(s.vars) do
        v.type, v.tytok = ty, tytok
      end
      if p.accept_kw("DEFAULT") then
        s.default = p.parse_expr()
      end
      p.expect_op(";")
      body[#body + 1] = s
    end
  end

  ---SET target = expr, or nil when what comes is none.
  ---@return table?
  function P.statement()
    if not is_kw("SET") or not p.is_name(1) then
      return nil
    end
    local at = is_op(".", 2) and p.is_name(3) and 4 or 2
    if not is_op("=", at) and peek(at).quoted ~= "[" then
      return nil
    end
    local s = { kind = "set_variable", line = peek().line, col = peek().col }
    p.advance(1)
    s.into = { p.target() }
    p.expect_op("=")
    s.expr = p.parse_expr()
    return s
  end

  return P
end

return M
