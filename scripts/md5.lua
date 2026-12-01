-- MD5 (RFC 1321) for scripts/slt.lua: sqllogictest gives large results as an MD5 of their
-- values. LuaJIT only (its bit library); never used by the library.
local bit = require("bit")
local band, bor, bxor, bnot = bit.band, bit.bor, bit.bxor, bit.bnot
local rol, tobit, tohex = bit.rol, bit.tobit, bit.tohex
local byte, char = string.byte, string.char

local M = {}

local K, S =
  {}, {
    7,
    12,
    17,
    22,
    7,
    12,
    17,
    22,
    7,
    12,
    17,
    22,
    7,
    12,
    17,
    22,
    5,
    9,
    14,
    20,
    5,
    9,
    14,
    20,
    5,
    9,
    14,
    20,
    5,
    9,
    14,
    20,
    4,
    11,
    16,
    23,
    4,
    11,
    16,
    23,
    4,
    11,
    16,
    23,
    4,
    11,
    16,
    23,
    6,
    10,
    15,
    21,
    6,
    10,
    15,
    21,
    6,
    10,
    15,
    21,
    6,
    10,
    15,
    21,
  }
for i = 0, 63 do
  K[i + 1] = tobit(math.floor(math.abs(math.sin(i + 1)) * 4294967296))
end

local function le32(n)
  return char(
    band(n, 255),
    band(bit.rshift(n, 8), 255),
    band(bit.rshift(n, 16), 255),
    band(bit.rshift(n, 24), 255)
  )
end

---The MD5 of s as 32 lowercase hex digits.
---@param s string
---@return string
function M.hex(s)
  local len = #s
  s = s
    .. "\128"
    .. ("\0"):rep((55 - len) % 64)
    .. le32(tobit(len * 8 % 4294967296))
    .. le32(tobit(math.floor(len * 8 / 4294967296)))
  local a0, b0, c0, d0 = tobit(0x67452301), tobit(0xefcdab89), tobit(0x98badcfe), tobit(0x10325476)
  local X = {}
  for chunk = 1, #s, 64 do
    for i = 0, 15 do
      local p = chunk + i * 4
      local b1, b2, b3, b4 = byte(s, p, p + 3)
      X[i] = bor(b1, bit.lshift(b2, 8), bit.lshift(b3, 16), bit.lshift(b4, 24))
    end
    local a, b, c, d = a0, b0, c0, d0
    for i = 0, 63 do
      local f, g
      if i < 16 then
        f, g = bor(band(b, c), band(bnot(b), d)), i
      elseif i < 32 then
        f, g = bor(band(d, b), band(bnot(d), c)), (5 * i + 1) % 16
      elseif i < 48 then
        f, g = bxor(b, c, d), (3 * i + 5) % 16
      else
        f, g = bxor(c, bor(b, bnot(d))), (7 * i) % 16
      end
      f = tobit(f + a + K[i + 1] + X[g])
      a, d, c = d, c, b
      b = tobit(b + rol(f, S[i + 1]))
    end
    a0, b0, c0, d0 = tobit(a0 + a), tobit(b0 + b), tobit(c0 + c), tobit(d0 + d)
  end
  local out = {}
  for _, w in ipairs({ a0, b0, c0, d0 }) do
    local h = tohex(w) -- big-endian digits of the word: MD5 writes it little-endian
    out[#out + 1] = h:sub(7, 8) .. h:sub(5, 6) .. h:sub(3, 4) .. h:sub(1, 2)
  end
  return table.concat(out)
end

return M
