-- The syntax of multisets (the standard's S271, S275; ISO/IEC 9075-2 6.25, 6.39 to 6.41, 8.16 to
-- 8.18), for parser.lua, whose helpers it gets as p. Made at the first use (parser.lua
-- multiset_parsers). MULTISET[x, ...] is an ARRAY[...]'s node with multiset, the others are
--
--   { kind = "multiset", op = "set" | "union" | "intersect" | "except" | "member" |
--     "submultiset" | "isset", args = { operands }, distinct?, negated? }
--
-- which sqlmultiset.lua compiles. None of their words is reserved: where what follows a word is not
-- what the standard has there, it is a name or an alias as before.
local M = {}

local OPERATORS = { UNION = "union", INTERSECT = "intersect", EXCEPT = "except" }

function M.new(p)
  local is_kw, is_word, is_op = p.is_kw, p.is_word, p.is_op
  local peek, advance, parse_expr, PREC = p.peek, p.advance, p.parse_expr, p.PREC

  local P = { helpers = p } -- (period.lua's too)

  ---MULTISET[...], MULTISET(SELECT ...), TABLE(SELECT ...) or SET(m) at the cursor, else nil.
  function P.primary()
    local t = peek()
    local rows = t.type == "keyword" and t.value == "TABLE" -- its rows, whole (6.41, T326)
    if rows and not p.paren_query(1) then
      return nil
    elseif t.type == "keyword" and not rows then -- SET
      if not is_op("(", 1) then
        return nil
      end
      advance(2)
      local of = parse_expr()
      p.expect_op(")")
      return { kind = "multiset", op = "set", args = { of }, line = t.line, col = t.col }
    end
    if is_op("(", 1) and p.paren_query(1) then
      -- MULTISET(SELECT ...): ARRAY(SELECT ...)'s node; without an order (6.41 SR 4)
      advance(1)
      local e = p.primary()
      if e.kind ~= "subquery" then
        p.syntax(t)
      elseif e.select.order_by then
        local what = rows and "TABLE" or "MULTISET"
        p.fail_at(t, "SYNTAX", "%s(SELECT ...) takes no ORDER BY", what)
      end
      e.array, e.line, e.col, e.whole = "multiset", t.line, t.col, rows or nil
      return e
    end
    local b = peek(1)
    local list = b.quoted == "[" and p.bracketed(b, p.array_elements)
    if not list then
      return nil
    end
    b.accessor = true -- (not flagged)
    advance(2)
    return { kind = "array", multiset = true, list = list, line = t.line, col = t.col }
  end

  -- a MULTISET UNION | EXCEPT | INTERSECT [ALL | DISTINCT] b; not before a query, which the word is
  -- an alias of the column before (SELECT 1 multiset UNION SELECT 2).
  local function operator(left, min, t)
    local op = OPERATORS[peek(1).value]
    if peek(1).type ~= "keyword" or not op then
      return nil
    end
    local k = (is_kw("ALL", 2) or is_kw("DISTINCT", 2)) and 3 or 2
    if p.query_start(k) or p.paren_query(k) then
      return nil
    end
    -- INTERSECT binds tighter, as in a query.
    local prec = op == "intersect" and PREC.MUL or PREC.ADD
    if prec < min then
      return nil
    end
    local distinct = is_kw("DISTINCT", 2)
    advance(k)
    return {
      kind = "multiset",
      op = op,
      distinct = distinct,
      args = { left, parse_expr(prec + 1) },
      line = t.line,
      col = t.col,
    }
  end

  ---What follows left at the cursor, of a precedence >= min: an operator, [NOT] MEMBER [OF] m or
  ---[NOT] SUBMULTISET [OF] m; nil when it is none of them.
  function P.infix(left, min)
    local t = peek()
    if is_word("MULTISET") then
      return operator(left, min, t)
    end
    local negated = is_kw("NOT")
    local k = negated and 1 or 0
    local op = is_word("MEMBER", k) and "member" or "submultiset"
    local of = is_word("OF", k + 1) and p.operand(k + 2)
    if PREC.EQ < min or not (of or p.operand(k + 1)) then
      return nil
    end
    advance(k + (of and 2 or 1))
    return {
      kind = "multiset",
      op = op,
      negated = negated,
      args = { left, parse_expr(PREC.EQ + 1) },
      line = t.line,
      col = t.col,
    }
  end

  return P
end

return M
