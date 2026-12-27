-- The statements of character sets (9075-2 11.41, 11.42), split from parser.lua (Lua 5.1's limit
-- of local variables); charset.lua and usercharset.lua do them.
--
--   { kind = "create_charset", schema?, name, source (as written), collate? }
--   { kind = "drop_charset", schema?, name, if_exists? }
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

  ---DROP CHARACTER SET [IF EXISTS] [db.]c, after SET; IF EXISTS is flatql's.
  function P.drop()
    local s = { kind = "drop_charset" }
    if p.is_kw("IF") or p.is_word("IF") then
      p.nonstd("DROP CHARACTER SET IF EXISTS")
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
