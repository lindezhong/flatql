-- UTF-8 without the utf8 library (Lua 5.1; ARCHITECTURE.md#values, design 15): SQLite's
-- lenient reading of text (utf.c), which string functions follow byte for byte so that
-- they agree with SQLite even on invalid UTF-8; and the strict check applied where text
-- enters flatql (data files, bound parameters). Case mapping is ASCII only, as SQLite's
-- (sqlite3UpperToLower), and independent of the C locale (string.upper is not).
local M = {}

local byte, char, sub, find, gsub = string.byte, string.char, string.sub, string.find, string.gsub
local floor = math.floor

---The UTF-8 bytes of a code point, as SQLite's char() writes them (func.c charFunc): a
---value below 0 or above 0x10FFFF becomes U+FFFD; surrogates are written as they are.
---@param cp number
---@return string
function M.encode(cp)
  if cp < 0 or cp > 0x10FFFF then
    cp = 0xFFFD
  end
  if cp < 0x80 then
    return char(cp)
  elseif cp < 0x800 then
    return char(0xC0 + floor(cp / 64), 0x80 + cp % 64)
  elseif cp < 0x10000 then
    return char(0xE0 + floor(cp / 4096), 0x80 + floor(cp / 64) % 64, 0x80 + cp % 64)
  end
  return char(
    0xF0 + floor(cp / 262144),
    0x80 + floor(cp / 4096) % 64,
    0x80 + floor(cp / 64) % 64,
    0x80 + cp % 64
  )
end

-- sqlite3Utf8Trans1 (utf.c:52): the payload bits of a lead byte 0xC0..0xFF.
local function lead_bits(b)
  if b < 0xE0 then
    return b - 0xC0
  elseif b < 0xF0 then
    return b - 0xE0
  elseif b < 0xF8 then
    return b - 0xF0
  elseif b < 0xFC then
    return b - 0xF8
  elseif b < 0xFE then
    return b - 0xFC
  end
  return 0
end

---Read the character at byte i of s, as SQLite's READ_UTF8 (utf.c:164): a lead byte
---takes every continuation byte after it; an overlong 7-bit value or a surrogate is
---U+FFFD; a stray continuation byte is a character of its own. Returns the code point and
---the index of the next character.
---@param s string
---@param i integer
---@return integer cp, integer next
function M.read(s, i)
  local c = byte(s, i)
  i = i + 1
  if c >= 0xC0 then
    c = lead_bits(c)
    local b = byte(s, i)
    while b and b >= 0x80 and b < 0xC0 do
      c = (c * 64 + (b - 0x80)) % 4294967296 -- an unsigned 32-bit value, as in C
      i = i + 1
      b = byte(s, i)
    end
    if c < 0x80 or (c >= 0xD800 and c < 0xE000) then
      c = 0xFFFD
    end
  end
  return c, i
end

---The first byte of the character that byte i is in (i itself beyond the end).
---@param s string
---@param i integer
---@return integer
function M.start_of(s, i)
  local b = byte(s, i)
  while b and b >= 0x80 and b < 0xC0 and i > 1 do
    i = i - 1
    b = byte(s, i)
  end
  return i
end

---The first byte of the first character that begins at byte i or after it.
---@param s string
---@param i integer
---@return integer
function M.start_from(s, i)
  local b = byte(s, i)
  while b and b >= 0x80 and b < 0xC0 do
    i = i + 1
    b = byte(s, i)
  end
  return i
end

---The index after the character at byte i, as SQLITE_SKIP_UTF8 (sqliteInt.h:4757): only a
---byte >= 0xC0 takes the continuation bytes after it.
---@param s string
---@param i integer
---@return integer
function M.skip(s, i)
  local c = byte(s, i)
  i = i + 1
  if c and c >= 0xC0 then
    local b = byte(s, i)
    while b and b >= 0x80 and b < 0xC0 do
      i = i + 1
      b = byte(s, i)
    end
  end
  return i
end

-- East Asian Wide and Fullwidth ranges (UAX #11, main blocks) take two columns; combining
-- marks and zero-width characters none.
local WIDE = {
  { 0x1100, 0x115F },
  { 0x2E80, 0x303E },
  { 0x3041, 0x33FF },
  { 0x3400, 0x4DBF },
  { 0x4E00, 0x9FFF },
  { 0xA000, 0xA4CF },
  { 0xAC00, 0xD7A3 },
  { 0xF900, 0xFAFF },
  { 0xFE30, 0xFE4F },
  { 0xFF00, 0xFF60 },
  { 0xFFE0, 0xFFE6 },
  { 0x1F300, 0x1F64F },
  { 0x1F900, 0x1F9FF },
  { 0x20000, 0x3FFFD },
}
local ZERO = {
  { 0x0300, 0x036F },
  { 0x200B, 0x200F },
  { 0x20D0, 0x20FF },
  { 0xFE00, 0xFE0F },
  { 0xFE20, 0xFE2F },
}

local function within(ranges, cp)
  for _, r in ipairs(ranges) do
    if cp >= r[1] and cp <= r[2] then
      return true
    end
  end
  return false
end

---The columns s takes on a terminal (for the command line's table and line modes).
---@param s string
---@return integer
function M.width(s)
  local w, i, n = 0, 1, #s
  while i <= n do
    local cp
    cp, i = M.read(s, i)
    if cp >= 0x20 and not within(ZERO, cp) then
      w = w + (cp >= 0x1100 and within(WIDE, cp) and 2 or 1)
    end
  end
  return w
end

---The number of characters of s as SQLite's length() counts them (func.c lengthFunc):
---up to the first NUL; any byte >= 0x80 starts a character that takes the continuation
---bytes after it.
---@param s string
---@return integer
function M.length(s)
  local nul = find(s, "\0", 1, true)
  if nul then
    s = sub(s, 1, nul - 1)
  end
  local n = #s
  if not find(s, "[\128-\255]") then
    return n
  end
  for run in s:gmatch("[\128-\255][\128-\191]*") do
    n = n - (#run - 1)
  end
  return n
end

---Whether s is valid UTF-8 (RFC 3629: no overlong forms, surrogates, values above
---0x10FFFF, stray or missing continuation bytes); if not, the byte index of the first
---invalid sequence.
---@param s string
---@return boolean ok, integer? at
function M.valid(s)
  if not find(s, "[\128-\255]") then
    return true
  end
  local i, n = 1, #s
  while i <= n do
    local c = byte(s, i)
    if c < 0x80 then
      local j = find(s, "[\128-\255]", i)
      if not j then
        return true
      end
      i = j
    else
      local len, min
      if c >= 0xC2 and c <= 0xDF then
        len, min = 2, 0x80
      elseif c >= 0xE0 and c <= 0xEF then
        len, min = 3, 0x800
      elseif c >= 0xF0 and c <= 0xF4 then
        len, min = 4, 0x10000
      else
        return false, i
      end
      local cp = lead_bits(c)
      for k = 1, len - 1 do
        local b = byte(s, i + k)
        if not b or b < 0x80 or b >= 0xC0 then
          return false, i
        end
        cp = cp * 64 + (b - 0x80)
      end
      if cp < min or cp > 0x10FFFF or (cp >= 0xD800 and cp < 0xE000) then
        return false, i
      end
      i = i + len
    end
  end
  return true
end

local UPPER, LOWER = {}, {}
for b = 97, 122 do
  UPPER[char(b)] = char(b - 32)
  LOWER[char(b - 32)] = char(b)
end

---ASCII letters to upper case, other bytes as they are (SQLite's upper()).
---@param s string
---@return string
function M.upper(s)
  return (gsub(s, "[a-z]", UPPER))
end

---ASCII letters to lower case, other bytes as they are (SQLite's lower()).
---@param s string
---@return string
function M.lower(s)
  return (gsub(s, "[A-Z]", LOWER))
end

return M
