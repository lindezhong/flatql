-- The syntax of polymorphic table functions (the standard's B200; SQL:2016 7.6, 10.4), for
-- parser.lua, whose helpers it gets as p. Made at the first use (parser.lua later_parsers). The
-- arguments a function in FROM may have besides expressions:
--
--   TABLE (t | query | f(args)) [[AS] alias [(columns)]] [PARTITION BY ...]
--     [PRUNE | KEEP WHEN EMPTY] [ORDER BY ...]
--     { kind = "table_arg", select = SELECT * FROM the table as a FROM term, partition = {
--       columns }?, empty = "prune" | "keep"?, order = { ORDER BY terms }?, tok }
--
-- f(args) alone is one too when such a clause follows it; TABLE (query) alone is the multiset it
-- also is, with that node as its table_arg.
--
--   DESCRIPTOR (column [type], ...)
--     { kind = "descriptor", columns = { { name, type?, tytok? } } }
--
-- (CAST (NULL AS DESCRIPTOR) is read as any CAST.) After the last one:
--
--   COPARTITION (e, d, ...), ...    { { { schema?, name, ntok, stok }, ... }, ... }
--
-- in the list of arguments as its copartition. ptf.lua plans them.
local M = {}

function M.new(p)
  local peek, is_kw, is_op, is_word = p.peek, p.is_kw, p.is_op, p.is_word
  local P = {}

  local function pruning_next()
    return (is_word("PRUNE") or is_word("KEEP")) and is_kw("WHEN", 1) and is_word("EMPTY", 2)
  end

  function P.copartition_next()
    return is_word("COPARTITION") and is_op("(", 1) and (is_op(",", 3) or is_op(".", 3))
  end

  ---COPARTITION (e, d, ...), ...
  ---@return table[]
  function P.copartition()
    local list = {}
    p.advance(1)
    repeat
      local group = {}
      p.expect_op("(")
      repeat
        local t = peek()
        local r = {}
        r.schema, r.name, r.ntok, r.stok = p.qualified()
        r.line, r.col = t.line, t.col
        group[#group + 1] = r
        if #group == 1 and not is_op(",") then
          p.expect_op(",") -- (two at least)
        end
      until not p.accept_op(",")
      p.expect_op(")")
      list[#list + 1] = group
    until not p.accept_op(",")
    return list
  end

  -- Whether one of the clauses of a table argument is next.
  local function clause_next()
    return (is_kw("PARTITION") or is_kw("ORDER")) and is_kw("BY", 1) or pruning_next()
  end

  local function column()
    local t = peek()
    local e = p.parse_expr()
    if e.kind ~= "column" then
      p.fail_at(t, "SYNTAX", "PARTITION BY and ORDER BY of a table argument take its columns")
    end
    return e
  end

  -- one, or (one, ...).
  local function list_of(one, empty)
    local list = {}
    if p.accept_op("(") then
      if not (empty and is_op(")")) then
        repeat
          list[#list + 1] = one()
        until not p.accept_op(",")
      end
      p.expect_op(")")
    else
      list[1] = one()
    end
    return list
  end

  local function clauses(node)
    if is_kw("PARTITION") and is_kw("BY", 1) then
      p.advance(2)
      node.partition = list_of(column, true)
    end
    if pruning_next() then
      node.empty = is_word("PRUNE") and "prune" or "keep"
      p.advance(3)
    end
    if is_kw("ORDER") and is_kw("BY", 1) then
      p.advance(2)
      node.order = list_of(function()
        local o = { expr = column() }
        if p.accept_kw("DESC") then
          o.desc = true
        else
          p.accept_kw("ASC")
        end
        if p.accept_kw("NULLS") then
          o.nulls = p.accept_word("FIRST") and "first" or "last"
          if o.nulls == "last" then
            p.expect_word("LAST")
          end
        end
        return o
      end)
    end
    return node
  end

  local function table_arg(item, tok)
    return {
      kind = "table_arg",
      select = {
        kind = "select",
        distinct = false,
        columns = { { star = true } },
        from = { item },
      },
      tok = tok,
      line = tok.line,
      col = tok.col,
    }
  end

  local function ends_type()
    return is_op(",") or is_op(")")
  end

  local function descriptor()
    local t = peek()
    p.advance(2)
    local node = { kind = "descriptor", columns = {}, line = t.line, col = t.col }
    repeat
      local c = { name = p.name(true) }
      if not ends_type() then
        local first = peek()
        c.type = p.type_name(ends_type) or p.fail_at(first, "SYNTAX", "a type is expected")
        c.tytok = { pos = first.pos, stop = peek(-1).stop, quoted = first.quoted }
      end
      node.columns[#node.columns + 1] = c
    until not p.accept_op(",")
    p.expect_op(")")
    return node
  end

  -- Whether TABLE (query) at the cursor is an operand of an expression, a multiset.
  local function value_goes_on()
    local k, depth = 2, 1
    while depth > 0 do
      if peek(k).type == "eof" then
        return false
      end
      depth = depth + (is_op("(", k) and 1 or is_op(")", k) and -1 or 0)
      k = k + 1
    end
    if is_word("MULTISET", k) then
      return is_kw("UNION", k + 1) or is_kw("EXCEPT", k + 1) or is_kw("INTERSECT", k + 1)
    end
    return peek(k).type == "op" and not is_op(",", k) and not is_op(")", k)
  end

  ---An argument that starts with TABLE ( or DESCRIPTOR (, or nil.
  ---@return table?
  function P.argument()
    if is_word("DESCRIPTOR") and is_op("(", 1) and p.is_name(2) then
      return descriptor()
    elseif not (is_kw("TABLE") and is_op("(", 1)) then
      return nil
    elseif p.query_start(2) and value_goes_on() then
      return nil
    end
    local t = peek()
    p.advance(2)
    local item = {}
    if p.query_start() then
      item.select = p.parse_select()
    else
      item.schema, item.name, item.ntok, item.stok = p.qualified()
      if p.accept_op("(") then
        item.args, item.arg_names = p.from_arguments()
        p.expect_op(")")
      end
    end
    p.expect_op(")")
    if
      p.accept_kw("AS") or p.is_name(0, true) and not clause_next() and not P.copartition_next()
    then
      item.alias = p.name(true)
      if p.accept_op("(") then
        item.columns = {}
        repeat
          item.columns[#item.columns + 1] = (p.name(true))
        until not p.accept_op(",")
        p.expect_op(")")
      end
    end
    if item.args and item.alias then -- (the argument's, not the call's: of all its columns)
      local call = { schema = item.schema, name = item.name, ntok = item.ntok, stok = item.stok }
      call.args, call.arg_names = item.args, item.arg_names
      item = { select = table_arg(call, t).select, alias = item.alias, columns = item.columns }
    end
    local node = clauses(table_arg(item, t))
    if item.select and not item.alias and not item.args and not item.select.order_by then
      if not (node.partition or node.order or node.empty) then
        -- TABLE (query) is a multiset too (6.41, T326): for a function that takes a value.
        return {
          kind = "subquery",
          select = item.select,
          array = "multiset",
          whole = true,
          table_arg = node,
          line = t.line,
          col = t.col,
        }
      end
    end
    return node
  end

  ---An argument that was read as an expression e at t: a table's when a clause of one follows.
  ---@param e table
  ---@param t table
  ---@return table
  function P.after(e, t)
    if e.kind ~= "call" or not clause_next() then
      return e
    end
    local item = { schema = e.schema, name = e.name, ntok = e.tok, stok = e.schema_tok }
    item.args, item.arg_names = e.args, e.arg_names
    return clauses(table_arg(item, t))
  end

  return P
end

return M
