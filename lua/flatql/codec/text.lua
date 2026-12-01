-- What every codec does with its input first (ARCHITECTURE.md#storage-and-cst, design
-- 15.3): refuse what is not UTF-8 (a UTF-16 byte order mark, invalid bytes, likely a GBK
-- file), and report errors at a line and column.
local M = {}

local E = require("flatql.error")
local U8 = require("flatql.utf8util")

---Line and column (1-based, in bytes) of a byte position.
---@param text string
---@param pos integer
---@return integer line, integer col
function M.where(text, pos)
  local line, start = 1, 1
  local i = 1
  while true do
    local nl = text:find("\n", i, true)
    if not nl or nl >= pos then
      break
    end
    line, start, i = line + 1, nl + 1, nl + 1
  end
  return line, pos - start + 1
end

---Raise CORRUPT at a position of a file's text.
---@param text string
---@param file string?
---@param pos integer
function M.fail(text, file, pos, fmt, ...)
  local line, col = M.where(text, pos)
  E.raise_at("CORRUPT", { file = file or "<text>", line = line, col = col }, fmt, ...)
end

---Check that text is UTF-8 (a UTF-8 byte order mark is allowed, and kept by the codecs).
---@param text string
---@param file string?
function M.check(text, file)
  local b1, b2 = text:byte(1, 2)
  if (b1 == 0xFE and b2 == 0xFF) or (b1 == 0xFF and b2 == 0xFE) then
    M.fail(text, file, 1, "the file is UTF-16 (a byte order mark): convert it to UTF-8")
  end
  local ok, at = U8.valid(text)
  if not ok then
    ---@cast at integer
    M.fail(text, file, at, "not UTF-8 (maybe GBK or Latin-1): convert the file to UTF-8")
  end
end

return M
