-- The statements of character sets and transliterations (9075-2 11.41, 11.42, 11.45, 11.46), split
-- from parser.lua (Lua 5.1's limit of local variables); charset.lua, usercharset.lua and
-- translation.lua do them.
--
--   { kind = "create_charset", schema?, name, source (as written), collate? }
--   { kind = "drop_charset" | "drop_translation", schema?, name, if_exists? }
--   { kind = "create_translation", schema?, name, source, target (as written), from (another's name
--     as written) or routine ({ schema?, name, types?, specific? }) }
--
-- TRANSLATE(x USING t) is a call with std "translate", its opts.using { name (as written), tok };
-- CONVERT(x USING c) a CAST to a text of the character set.
local M = {}

---@param p table the parser's functions
---@return table
function M.new(p)
  local P = {}

  ---[db.]name of a character set, as written.
  ---@return string
  function P.written()
    local from = p.peek().pos
    p.qualified()
    return p.text(from)
  end

  ---CREATE CHARACTER SET [db.]c [AS] GET source [COLLATE x], after SET.
  function P.create()
    local s = { kind = "create_charset" }
    s.schema, s.name = p.qualified()
    p.accept_kw("AS")
    if not p.accept_word("GET") then
      p.syntax()
    end
    s.source = P.written()
    if p.accept_kw("COLLATE") then
      s.collate = (p.qualified(true))
    end
    return s
  end

  ---CREATE TRANSLATION [db.]t FOR source TO target FROM other | [SPECIFIC] FUNCTION f [(type)],
  ---after TRANSLATION.
  function P.create_translation()
    local s = { kind = "create_translation" }
    s.schema, s.name = p.qualified()
    p.expect_kw("FOR")
    s.source = P.written()
    p.expect_kw("TO")
    s.target = P.written()
    p.expect_kw("FROM")
    local specific = p.accept_word("SPECIFIC") or nil
    if p.accept_word("FUNCTION") or p.accept_word("ROUTINE") then
      local f = { specific = specific }
      f.schema, f.name = p.qualified()
      f.types = not specific and p.signature() or nil
      s.routine = f
    elseif specific then
      p.syntax()
    else
      s.from = P.written()
    end
    return s
  end

  ---TRANSLATE(x USING t), after USING.
  ---@param x table
  ---@param done function parser.lua's: its ")" and the call
  ---@return table
  function P.translate(x, done)
    local tok = p.peek()
    local name = P.written()
    local node = done("translate", { x }, "translate")
    node.opts = { using = { name = name, tok = tok } }
    return node
  end

  ---CONVERT(x USING c), after USING: a transcoding has the name of a built-in character set.
  ---@param x table
  ---@param done function
  ---@param t table CONVERT
  ---@return table
  function P.convert(x, done, t)
    local tok = p.peek()
    local set = P.written()
    if not require("flatql.charset").known(set) then
      p.fail_at(tok, "ERROR", ('transcoding "%s" does not exist'):format(set))
    end
    done("convert", { x })
    require("flatql.types").charsets = true
    local ty = "text CHARACTER SET " .. set
    return { kind = "cast", expr = x, type = ty, line = t.line, col = t.col }
  end

  ---DROP CHARACTER SET [IF EXISTS] [db.]c, after SET, and DROP TRANSLATION; IF EXISTS is flatql's.
  ---@param kind string?
  function P.drop(kind)
    local s = { kind = kind or "drop_charset" }
    if p.is_kw("IF") or p.is_word("IF") then
      p.nonstd(kind and "DROP TRANSLATION IF EXISTS" or "DROP CHARACTER SET IF EXISTS")
      if not p.accept_kw("IF") then
        p.accept_word("IF")
      end
      p.expect_kw("EXISTS")
      s.if_exists = true
    end
    s.schema, s.name = p.qualified()
    return s
  end

  return P
end

return M
