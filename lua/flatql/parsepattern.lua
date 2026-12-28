-- The syntax of row pattern recognition (the standard's R010; SQL:2016), for parser.lua, whose
-- helpers it gets as p. Made at the first use (parser.lua later_parsers). t MATCH_RECOGNIZE
-- (...) is the FROM term SELECT * FROM t with match:
--
--   { input = t's name there, partition = { columns }, order = { ORDER BY terms },
--     measures = { { name, expr, tok } }, all = nil | "show" | "omit" | "unmatched",
--     skip = { to = "past" | "next" | "first" | "last", var },
--     pattern, subset = { { name, vars } }, define = { { name, expr, tok } } }
--
-- which rowpattern.lua plans. A window's (R020) has window = true, seek (SEEK) and only measures,
-- skip, pattern, subset and define. A pattern is a tree of
--
--   { kind = "var", name } { kind = "seq" | "alt" | "permute", list } { kind = "empty" }
--   { kind = "repeat", of, min, max?, reluctant? } { kind = "start" } { kind = "finish" }
--   { kind = "exclude", of }
--
-- The name's token of a call knows what is written around it: semantics "running" or "final"
-- before it, star_of the variable in count(x.*).
--
-- None of the words is reserved: MATCH_RECOGNIZE is an alias or a column list's unless one of its
-- clauses follows the "(".
local M = {}

local CLAUSES = { MEASURES = true, ONE = true, AFTER = true, PATTERN = true }

function M.new(p)
  local is_kw, is_word, is_op, peek = p.is_kw, p.is_word, p.is_op, p.peek
  local accept_word, accept_op, expect_word = p.accept_word, p.accept_op, p.expect_word
  local expect_op, expect_kw, name, syntax = p.expect_op, p.expect_kw, p.name, p.syntax

  local P = {}

  ---Whether MATCH_RECOGNIZE ( and one of its clauses are next.
  function P.starts()
    if not is_word("MATCH_RECOGNIZE") or not is_op("(", 1) then
      return false
    end
    local t = peek(2)
    if t.type ~= "keyword" and t.type ~= "id" or t.quoted then
      return false
    end
    local w = t.value:upper()
    if w == "PARTITION" or w == "ORDER" then
      return is_kw("BY", 3)
    elseif w == "ALL" then
      return is_word("ROWS", 3)
    elseif w == "PATTERN" then
      return is_op("(", 3)
    end
    return CLAUSES[w] and not (is_op(",", 3) or is_op(")", 3)) or false
  end

  -- RUNNING f(...), FINAL f(...) and f(x.*) as f(...) and f(*), f's token knowing the rest, up to
  -- the ")" of the clause: the tokens after RUNNING and FINAL.
  local function rewrite()
    local k, depth, marked = 0, 0, {}
    while peek(k).type ~= "eof" do
      if is_word("PATTERN", k) and is_op("(", k + 1) then -- a pattern has no calls
        local open = 0
        repeat
          k = k + 1
          open = open + (is_op("(", k) and 1 or is_op(")", k) and -1 or 0)
        until open == 0 or peek(k).type == "eof"
      elseif
        (is_word("RUNNING", k) or is_word("FINAL", k))
        and p.is_name(k + 1)
        and not is_word("PATTERN", k + 1)
        and is_op("(", k + 2)
      then
        peek(k + 1).semantics = peek(k).value:lower()
        marked[#marked + 1] = peek(k + 1)
        p.remove(k, 1)
      elseif is_op("(", k) then
        depth = depth + 1
        if is_op(".", k + 2) and is_op("*", k + 3) and is_op(")", k + 4) then
          peek(k - 1).star_of = peek(k + 1)
          p.remove(k + 1, 2)
        end
      elseif is_op(")", k) then
        depth = depth - 1
        if depth < 0 then
          break
        end
      end
      k = k + 1
    end
    return marked
  end

  local alternatives
  local excluding -- the first {- of the pattern read

  -- For another text: what failed may have left its own.
  function P.reset()
    excluding = nil
  end

  local function whole()
    local t = peek()
    if t.type ~= "integer" then
      syntax()
    end
    p.advance(1)
    return tonumber(t.value), t
  end

  -- After an element: * + ? {n} {n,} {n,m} {,m}, then ? when it is reluctant.
  local function quantified(of)
    local t = peek()
    local min, max
    if accept_op("*") then
      min = 0
    elseif accept_op("+") then
      min = 1
    elseif t.type == "variable" and t.value == "?" then
      p.advance(1)
      min, max = 0, 1
    elseif is_op("{") and not is_op("-", 1) then
      p.advance(1)
      if accept_op(",") then
        min, max = 0, (whole())
      else
        min = whole()
        max = min
        if accept_op(",") then
          max = nil
          if not is_op("}") then
            max = whole()
          end
        end
      end
      expect_op("}")
      if max == 0 then
        p.fail_at(t, "SYNTAX", "a quantifier's upper bound must be greater than zero")
      elseif max and max < min then
        p.fail_at(t, "SYNTAX", "a quantifier's lower bound must not exceed its upper bound")
      end
    else
      return of
    end
    local node = { kind = "repeat", of = of, min = min, max = max }
    t = peek()
    if t.type == "variable" and t.value == "?" then
      p.advance(1)
      node.reluctant = true
    end
    return node
  end

  local function element()
    local t = peek()
    if accept_op("^") then
      return { kind = "start", tok = t }
    elseif accept_op("$") then
      return { kind = "finish", tok = t }
    elseif is_op("{") and is_op("-", 1) then
      p.advance(2)
      local inner = alternatives()
      expect_op("-")
      expect_op("}")
      excluding = excluding or t
      return { kind = "exclude", of = inner }
    elseif accept_op("(") then
      if accept_op(")") then
        return { kind = "empty", tok = t }
      end
      local inner = alternatives()
      expect_op(")")
      return inner
    elseif is_word("PERMUTE") and is_op("(", 1) then
      p.advance(2)
      local list = {}
      repeat
        list[#list + 1] = alternatives()
      until not accept_op(",")
      expect_op(")")
      return { kind = "permute", list = list }
    elseif p.is_name() then
      return { kind = "var", name = (name()), tok = t }
    end
    return nil
  end

  local function sequence()
    local list = {}
    while true do
      local e = element()
      if not e then
        break
      end
      list[#list + 1] = quantified(e)
    end
    if #list == 0 then
      syntax()
    end
    return #list == 1 and list[1] or { kind = "seq", list = list }
  end

  function alternatives()
    local list = {}
    repeat
      list[#list + 1] = sequence()
    until not accept_op("|")
    return #list == 1 and list[1] or { kind = "alt", list = list }
  end

  -- AFTER MATCH SKIP ...
  local function skip_to(window)
    expect_kw("MATCH")
    expect_word("SKIP")
    if accept_word("PAST") then
      expect_word("LAST")
      expect_word("ROW")
      return { to = "past" }
    end
    expect_word("TO")
    if is_word("NEXT") and is_word("ROW", 1) then
      p.advance(2)
      return { to = "next" }
    end
    local to = "last"
    local k = 1 -- the word after a variable alone: PATTERN, in a window INITIAL or SEEK before it
    if window and (is_word("INITIAL", 1) or is_word("SEEK", 1)) and is_word("PATTERN", 2) then
      k = 2
    end
    if p.is_name(1) and not (is_word("PATTERN", k) and is_op("(", k + 1)) then
      if accept_word("FIRST") then
        to = "first"
      else
        expect_word("LAST")
      end
    end
    local t = peek()
    return { to = to, var = (name()), tok = t }
  end

  -- MEASURES x AS name, ...
  local function measures()
    local list = {}
    repeat
      local e = p.parse_expr()
      expect_kw("AS")
      local t = peek()
      list[#list + 1] = { expr = e, name = (name(true)), tok = t }
    until not accept_op(",")
    return list
  end

  -- [AFTER MATCH ...] [INITIAL | SEEK] PATTERN (...) [SUBSET ...] DEFINE ...
  local function common(m)
    m.skip = accept_word("AFTER") and skip_to(m.window) or { to = "past" }
    if m.window and not accept_word("INITIAL") then
      m.seek = accept_word("SEEK")
    end
    expect_word("PATTERN")
    expect_op("(")
    if is_op(")") then
      m.pattern = { kind = "empty", tok = peek() }
    else
      m.pattern = alternatives()
    end
    expect_op(")")
    m.subset, m.define = {}, {}
    if accept_word("SUBSET") then
      repeat
        local t = peek()
        local u = { name = (name()), vars = {}, tok = t }
        expect_op("=")
        expect_op("(")
        repeat
          u.vars[#u.vars + 1] = (name())
        until not accept_op(",")
        expect_op(")")
        m.subset[#m.subset + 1] = u
      until not accept_op(",")
    end
    expect_word("DEFINE")
    repeat
      local t = peek()
      local n = name()
      expect_kw("AS")
      m.define[#m.define + 1] = { name = n, expr = p.parse_expr(), tok = t }
    until not accept_op(",")
  end

  -- RUNNING and FINAL stood before calls of the usual form: the others are no aggregates.
  local function check_marked(marked)
    for _, tok in ipairs(marked) do
      if not tok.plain_call then -- (SUBSTRING(x FROM 2), CAST ...)
        local word = tok.semantics:upper()
        p.fail_at(tok, "ERROR", "%s is for aggregates, FIRST and LAST only", word)
      end
    end
  end

  -- MATCH_RECOGNIZE (...) at the cursor, of the FROM term input.
  local function clause(input)
    local t = peek()
    local m = { input = input.alias or input.name, line = t.line, col = t.col }
    p.advance(2)
    local marked = rewrite()
    if p.accept_kw("PARTITION") then
      expect_kw("BY")
      m.partition = {}
      repeat
        local at = peek()
        local e = p.parse_expr()
        if e.kind ~= "column" then
          p.fail_at(at, "SYNTAX", "PARTITION BY of MATCH_RECOGNIZE takes columns")
        end
        m.partition[#m.partition + 1] = e
      until not accept_op(",")
    end
    if p.accept_kw("ORDER") then
      expect_kw("BY")
      local at = peek()
      m.order = p.order_terms()
      for _, o in ipairs(m.order) do
        if o.expr.kind ~= "column" then
          p.fail_at(at, "SYNTAX", "ORDER BY of MATCH_RECOGNIZE takes columns")
        end
      end
    end
    m.measures = accept_word("MEASURES") and measures() or {}
    if accept_word("ONE") then
      expect_word("ROW")
      expect_word("PER")
      expect_kw("MATCH")
    elseif p.accept_kw("ALL") then
      expect_word("ROWS")
      expect_word("PER")
      expect_kw("MATCH")
      m.all = "show"
      if is_word("SHOW") or is_word("OMIT") then
        m.all = p.word():lower()
        expect_word("EMPTY")
        expect_word("MATCHES")
      elseif p.accept_kw("WITH") then
        expect_word("UNMATCHED")
        expect_word("ROWS")
        m.all = "unmatched"
      end
    end
    excluding = nil
    common(m)
    expect_op(")")
    check_marked(marked)
    if excluding and m.all == "unmatched" then
      p.fail_at(excluding, "SYNTAX", "WITH UNMATCHED ROWS takes no {- -} in PATTERN")
    end
    return m
  end

  ---Whether a window's MEASURES or row pattern is at the cursor (after its frame: framed).
  ---@param framed boolean
  ---@return boolean
  function P.in_window(framed)
    if framed then
      return is_word("AFTER") or is_word("INITIAL") or is_word("SEEK") or is_word("PATTERN")
    end
    return is_word("MEASURES")
  end

  ---The row pattern of a window (R020): frame() reads its frame, which stands between the
  ---MEASURES and the rest.
  ---@param frame fun(): table?
  ---@return table? match nil without a pattern
  ---@return table? frame
  function P.window(frame)
    local t = peek()
    local m = { window = true, line = t.line, col = t.col, measures = {} }
    local marked
    if P.in_window(false) then
      marked = rewrite()
      p.advance(1)
      m.measures = measures()
    end
    local f = frame()
    if not marked and not P.in_window(true) then
      return nil, f
    elseif not f then
      syntax()
    end
    marked = marked or rewrite()
    common(m)
    check_marked(marked)
    return m, f
  end

  ---The FROM term that input MATCH_RECOGNIZE (...) is, at the cursor at that word.
  ---@param input table
  ---@return table
  function P.term(input)
    local t = peek()
    local m = clause(input)
    return {
      match = m,
      select = {
        kind = "select",
        distinct = false,
        columns = { { star = true, quiet = not m.all } }, -- (planner.lua, session.renaming)
        from = { input },
        line = t.line,
        col = t.col,
      },
    }
  end

  return P
end

-- The dump of a clause (parser.lua dump_from).
local function dump_pattern(e)
  local k = e.kind
  if k == "var" then
    return e.name
  elseif k == "repeat" then
    local most = e.max == e.min and "" or "," .. (e.max or "")
    return ("(repeat{%d%s}%s %s)"):format(
      e.min,
      most,
      e.reluctant and "?" or "",
      dump_pattern(e.of)
    )
  elseif k == "exclude" then
    return "(exclude " .. dump_pattern(e.of) .. ")"
  elseif not e.list then
    return "(" .. k .. ")"
  end
  local parts = {}
  for i, x in ipairs(e.list) do
    parts[i] = dump_pattern(x)
  end
  return "(" .. k .. " " .. table.concat(parts, " ") .. ")"
end

---@param m table
---@param dump_expr fun(e: table): string
---@return string
function M.dump(m, dump_expr)
  local parts = { "(match-recognize" }
  for _, e in ipairs(m.partition or {}) do
    parts[#parts + 1] = "(partition-by " .. dump_expr(e) .. ")"
  end
  for _, o in ipairs(m.order or {}) do
    parts[#parts + 1] = ("(order-by %s%s%s)"):format(
      dump_expr(o.expr),
      o.desc == nil and "" or (o.desc and " desc" or " asc"),
      o.nulls and (" nulls-" .. o.nulls) or ""
    )
  end
  for _, x in ipairs(m.measures) do
    parts[#parts + 1] = ("(measure %s as %s)"):format(dump_expr(x.expr), x.name)
  end
  if m.all then
    parts[#parts + 1] = "(all-rows " .. m.all .. ")"
  end
  if m.seek then
    parts[#parts + 1] = "(seek)"
  end
  parts[#parts + 1] = ("(skip-to %s%s)"):format(m.skip.to, m.skip.var and " " .. m.skip.var or "")
  parts[#parts + 1] = "(pattern " .. dump_pattern(m.pattern) .. ")"
  for _, u in ipairs(m.subset) do
    parts[#parts + 1] = ("(subset %s %s)"):format(u.name, table.concat(u.vars, " "))
  end
  for _, d in ipairs(m.define) do
    parts[#parts + 1] = ("(define %s %s)"):format(d.name, dump_expr(d.expr))
  end
  return table.concat(parts, " ") .. ")"
end

return M
