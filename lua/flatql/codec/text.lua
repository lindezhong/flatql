-- What every codec does with its input first (ARCHITECTURE.md#storage-and-cst, design
-- 15.3): refuse what is not UTF-8 (a UTF-16 byte order mark, invalid bytes, likely a GBK
-- file), and report errors at a line and column.
local M = {}

local E = require("flatql.error")
local U8 = require("flatql.utf8util")

local byte = string.byte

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

---A whole number of up to 15 digits at i, that starts with no 0 but its own: its value and the
---index after it; nil for anything else (a sign too). By bytes, without a string for it: LuaJIT
---compiles this, and no pattern.
---@param text string
---@param i integer
---@return number? value, integer after
function M.digits(text, i)
  local c = byte(text, i)
  if not c or c < 48 or c > 57 then
    return nil, i
  end
  local v, j = c - 48, i + 1
  if c == 48 then
    c = byte(text, j)
    if c and c >= 48 and c <= 57 then
      return nil, i
    end
    return v, j
  end
  local stop = i + 15
  while true do
    c = byte(text, j)
    if not c or c < 48 or c > 57 then
      return v, j
    elseif j == stop then
      return nil, i
    end
    v, j = v * 10 + (c - 48), j + 1
  end
end

return M
