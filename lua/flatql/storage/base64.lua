-- Base64 (RFC 4648) for BLOBs in text files (design 8.6), with arithmetic only (Lua 5.1
-- has no bitwise operators).
local M = {}

local byte, char, sub = string.byte, string.char, string.sub
local floor = math.floor
local concat = table.concat

local ALPHA = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/"
local ENC, DEC = {}, {}
for i = 1, 64 do
  local c = sub(ALPHA, i, i)
  ENC[i - 1] = c
  DEC[byte(c)] = i - 1
end

---Bytes as base64 text, padded with =.
---@param s string
---@return string
function M.encode(s)
  local out = {}
  for i = 1, #s, 3 do
    local a, b, c = byte(s, i, i + 2)
    local n = a * 65536 + (b or 0) * 256 + (c or 0)
    out[#out + 1] = ENC[floor(n / 262144)]
      .. ENC[floor(n / 4096) % 64]
      .. (b and ENC[floor(n / 64) % 64] or "=")
      .. (c and ENC[n % 64] or "=")
  end
  return concat(out)
end

---Base64 text as bytes; nil when it is not base64 (whitespace is not allowed).
---@param s string
---@return string?
function M.decode(s)
  if #s % 4 ~= 0 or s:find("[^%w+/=]") or s:find("=[^=]") or s:find("===") then
    return nil
  end
  local out = {}
  for i = 1, #s, 4 do
    local q = { byte(s, i, i + 3) }
    local n, pad = 0, 0
    for k = 1, 4 do
      local v = DEC[q[k]]
      if q[k] == 61 then
        v, pad = 0, pad + 1
      elseif v == nil then
        return nil
      end
      n = n * 64 + v
    end
    local bytes = char(floor(n / 65536), floor(n / 256) % 256, n % 256)
    out[#out + 1] = sub(bytes, 1, 3 - pad)
  end
  return concat(out)
end

return M
