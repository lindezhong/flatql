-- printf(FORMAT, ...) and format() (func.c printfFunc): SQLite's own printf, ported from
-- sqlite3_str_vappendf (printf.c:212) as SQL calls it (SQLITE_PRINTF_SQLFUNC: arguments are
-- SQL values, missing ones are 0, NULL or ''). Floating-point conversions round the exact
-- value of the double, half away from zero, to at most 16 significant digits (20 with "!"),
-- as sqlite3FpDecode (util.c:1401) does on its 18 approximate digits.
local M = {}

local T = require("flatql.types")
local bigint = require("flatql.bigint")

local NULL = T.NULL
local byte, sub, rep, char, format = string.byte, string.sub, string.rep, string.char, string.format
local floor = math.floor
local huge = math.huge
local unpack = rawget(_G, "unpack") or rawget(table, "unpack")

-- The conversions (printf.c fmtinfo): base, signed, kind, digits (upper / lower), the "#"
-- prefix and its size.
local UPPER, LOWER = "0123456789ABCDEF", "0123456789abcdef"
local INFO = {
  d = { kind = "decimal", base = 10, signed = true },
  i = { kind = "decimal", base = 10, signed = true },
  u = { kind = "decimal", base = 10 },
  r = { kind = "ordinal", base = 10, signed = true },
  x = { kind = "radix", base = 16, digits = LOWER, prefix = "0x" },
  X = { kind = "radix", base = 16, digits = UPPER, prefix = "0X" },
  o = { kind = "radix", base = 8, prefix = "0" },
  p = { kind = "radix", base = 16, digits = UPPER, prefix = "0x" },
  f = { kind = "float" },
  e = { kind = "exp", echar = "e" },
  E = { kind = "exp", echar = "E" },
  g = { kind = "generic", echar = "e" },
  G = { kind = "generic", echar = "E" },
  s = { kind = "string" },
  z = { kind = "string" },
  c = { kind = "char" },
  q = { kind = "escape", quote = "'" },
  Q = { kind = "escape", quote = "'", wrap = true },
  w = { kind = "escape", quote = '"' },
  j = { kind = "json" },
  J = { kind = "json", wrap = true },
  n = { kind = "size" },
  ["%"] = { kind = "percent" },
}

-- Decimal digits of a double (r > 0, finite), or of dec, a decimal not 0 (then with no limit
-- of digits), for a conversion (sqlite3FpDecode): round to iRound significant digits
-- (iRound > 0) or to -iRound digits after the point (iRound <= 0), at most mx digits.
-- Returns the digits without trailing zeros and iDP, the number of digits before the point
-- (the value is 0.digits * 10^iDP).
local function decode(r, iRound, mx, dec)
  local d, e
  if dec then
    d = dec.s:gsub("[-.]", ""):gsub("^0+", "")
    e, mx = -dec.e, #d
  else
    d, e = bigint.decimal(r)
  end
  local n = #d
  local iDP = n + e
  if iRound <= 0 then
    iRound = iDP - iRound
    if iRound == 0 and byte(d, 1) >= 53 then -- '5': rounds up to 10^iDP
      d, n, iDP, iRound = "0" .. d, n + 1, iDP + 1, 1
    end
  end
  if iRound > 0 and (iRound < n or n > mx) then
    if iRound > mx then
      iRound = mx
    end
    if iRound == 17 and not dec then
      -- "%!.17g": fewer digits when they give the double back (util.c:1487).
      iRound = T.digits17(r)
    end
    local keep = sub(d, 1, iRound)
    if iRound < n and byte(d, iRound + 1) >= 53 then
      -- Add one to the last kept digit, carrying.
      local digits = { byte(keep, 1, -1) }
      local j = iRound
      while true do
        digits[j] = digits[j] + 1
        if digits[j] <= 57 then
          break
        end
        digits[j] = 48
        if j == 1 then
          table.insert(digits, 1, 49)
          iDP = iDP + 1
          break
        end
        j = j - 1
      end
      keep = char(unpack(digits))
    end
    d = keep
  elseif iRound <= 0 then
    -- Nothing of the number is shown: SQLite keeps its approximate digits.
    d = sub(d, 1, mx)
  end
  d = d:gsub("0+$", "")
  if d == "" then
    d = "0"
  end
  return d, iDP
end

-- A negative integer as SQLite's unsigned 64 bits (two's complement), as {hi, lo} halves.
local TWO32 = 4294967296
local function u64(v)
  if v >= 0 then
    local lo = v % TWO32
    return (v - lo) / TWO32, lo
  end
  local a = -v
  local alo = a % TWO32
  local ahi = (a - alo) / TWO32
  if alo == 0 then
    return (TWO32 - ahi) % TWO32, 0
  end
  return TWO32 - 1 - ahi, TWO32 - alo
end

-- The digits of {hi, lo} in a base (2..16), most significant first.
local function radix(hi, lo, base, digits)
  local out = {}
  repeat
    local r = hi % base
    hi = (hi - r) / base
    local cur = r * TWO32 + lo -- < 16 * 2^32: exact
    local d = cur % base
    lo = (cur - d) / base
    out[#out + 1] = sub(digits, d + 1, d + 1)
  until hi == 0 and lo == 0
  return string.reverse(table.concat(out))
end

-- UTF-8 continuation bytes in s (for the "!" flag's widths in characters).
local function continuations(s)
  local n = 0
  for i = 1, #s do
    local b = byte(s, i)
    if b >= 0x80 and b < 0xC0 then
      n = n + 1
    end
  end
  return n
end

-- The first n characters of s (bytes unless chars).
local function prefix(s, n, chars)
  if not chars then
    return sub(s, 1, n)
  end
  local i, k = 1, 0
  while k < n and i <= #s do
    i = i + 1
    while i <= #s do
      local b = byte(s, i)
      if b < 0x80 or b >= 0xC0 then
        break
      end
      i = i + 1
    end
    k = k + 1
  end
  return sub(s, 1, i - 1)
end

-- A decimal beyond the INTEGERs as an unsigned 64-bit integer's halves, its fraction cut, no
-- greater than 2^63 - 1, or 2^63 for a negative one (then its magnitude).
local function halves(v)
  local neg, digits = v.s:match("^(-?)(%d+)")
  if #digits > 19 or #digits == 19 and digits > "9223372036854775807" then
    return neg == "-" and 2147483648 or 2147483647, neg == "-" and 0 or TWO32 - 1
  end
  local hi, lo = 0, 0
  for d in digits:gmatch("%d") do
    lo = lo * 10 + tonumber(d)
    local carry = floor(lo / TWO32)
    hi, lo = hi * 10 + carry, lo - carry * TWO32
  end
  return hi, lo
end

local HEX = "0123456789abcdef"

---printf as SQL calls it.
---@param fmt string
---@param args flatql.Value[]
---@param nargs integer
---@return string
function M.format(fmt, args, nargs)
  local used = 0
  local function arg()
    if used >= nargs then
      return nil
    end
    used = used + 1
    return args[used]
  end
  -- The k-th argument when it is a decimal or a DECFLOAT, as a decimal.
  local function decimal_at(k)
    local v = args[k]
    if k > nargs or not (T.is_decimal(v) or T.is_decfloat(v)) then
      return nil
    end
    return T.coerce(v, "DECIMAL")
  end
  local function int_arg()
    local v = arg()
    if v == nil then
      return 0
    end
    return T.intvalue(v)
  end
  local function double_arg()
    local v = arg()
    if v == nil then
      return 0
    end
    return T.realvalue(v)
  end
  local function text_arg()
    local v = arg()
    if v == nil or v == NULL then
      return nil
    end
    return T.totext(v) --[[@as string]]
  end

  local out = {}
  local i, len = 1, #fmt
  while i <= len do
    local p = fmt:find("%", i, true)
    if not p then
      out[#out + 1] = sub(fmt, i)
      break
    end
    if p > i then
      out[#out + 1] = sub(fmt, i, p - 1)
    end
    i = p + 1
    if i > len then
      out[#out + 1] = "%"
      break
    end
    -- Flags, width, precision (printf.c:282).
    local left, sign, alt, alt2, zero, thousand = false, nil, false, false, false, false
    local width, precision = 0, -1
    local c
    while true do
      c = sub(fmt, i, i)
      if c == "-" then
        left = true
      elseif c == "+" then
        sign = "+"
      elseif c == " " then
        sign = " "
      elseif c == "#" then
        alt = true
      elseif c == "!" then
        alt2 = true
      elseif c == "0" then
        zero = true
      elseif c == "," then
        thousand = true
      else
        break
      end
      i = i + 1
    end
    if c:match("%d") then
      local digits = fmt:match("^%d+", i)
      width = tonumber(digits) % 2147483648
      i = i + #digits
    elseif c == "*" then
      width = int_arg()
      if width < 0 then
        left = true
        width = width >= -2147483647 and -width or 0
      end
      i = i + 1
    end
    if sub(fmt, i, i) == "." then
      i = i + 1
      if sub(fmt, i, i) == "*" then
        precision = int_arg()
        if precision < 0 then
          precision = precision >= -2147483647 and -precision or -1
        end
        i = i + 1
      else
        local digits = fmt:match("^%d*", i)
        precision = (tonumber(digits) or 0) % 2147483648
        i = i + #digits
      end
    end
    -- l and ll change nothing for SQL arguments.
    if sub(fmt, i, i) == "l" then
      i = i + 1
      if sub(fmt, i, i) == "l" then
        i = i + 1
      end
    end
    c = sub(fmt, i, i)
    i = i + 1
    local info = INFO[c]
    if not info then
      break -- an unknown conversion ends the output (printf.c etINVALID)
    end
    local kind = info.kind
    local text -- the conversion's text; width applied after
    if kind == "decimal" or kind == "ordinal" or kind == "radix" then
      if kind ~= "decimal" then
        thousand = false
      end
      local raw = decimal_at(used + 1)
      local v = int_arg()
      local pre = ""
      local hi, lo
      if raw and (v == T.MAXINT or v == -T.MAXINT) then
        hi, lo = halves(raw)
        if v < 0 and not info.signed then -- two's complement
          hi, lo = TWO32 - 1 - hi, TWO32 - lo
          if lo == TWO32 then
            hi, lo = (hi + 1) % TWO32, 0
          end
        elseif info.signed then
          pre = v < 0 and "-" or sign or ""
        end
      elseif info.signed then
        if v < 0 then
          pre, v = "-", -v
        else
          pre = sign or ""
        end
        hi, lo = u64(v)
      else
        hi, lo = u64(v)
      end
      if hi == 0 and lo == 0 then
        alt = false
      end
      if zero then
        if alt and info.prefix then
          width = width - #info.prefix
        end
        local w = width - (pre ~= "" and 1 or 0)
        if precision < w then
          precision = w
        end
      end
      local digits = radix(hi, lo, info.base, info.digits or UPPER)
      local ones = byte(digits, -1) - 48
      local tens = #digits > 1 and byte(digits, -2) - 48 or 0
      if precision > #digits then
        digits = rep("0", precision - #digits) .. digits
      end
      if thousand then
        local head = (#digits - 1) % 3 + 1
        local parts = { sub(digits, 1, head) }
        for k = head + 1, #digits, 3 do
          parts[#parts + 1] = sub(digits, k, k + 2)
        end
        digits = table.concat(parts, ",")
      end
      if kind == "ordinal" then
        local x = ones
        if x >= 4 or tens == 1 then
          x = 0
        end
        digits = digits .. sub("thstndrd", x * 2 + 1, x * 2 + 2)
      end
      if alt and info.prefix then
        digits = info.prefix .. digits
      end
      text = pre .. digits
    elseif kind == "float" or kind == "exp" or kind == "generic" then
      local dec = decimal_at(used + 1)
      local r = double_arg()
      if dec then
        r = T.compare(dec, 0) -- its sign: the digits are its own
      end
      if precision < 0 then
        precision = 6
      end
      if precision > 100000000 then
        precision = 100000000
      end
      local iRound
      if kind == "float" then
        iRound = -precision
      elseif kind == "generic" then
        if precision == 0 then
          precision = 1
        end
        iRound = precision
      else
        iRound = precision + 1
      end
      local neg = r < 0
      local mag = neg and -r or r
      if r ~= r then
        text = zero and "null" or "NaN"
      elseif mag == huge and not zero then
        text = neg and "-Inf" or ((sign or "") .. "Inf")
      else
        local d, iDP
        if mag == huge then
          d, iDP = "9", 1000 -- printf.c: a zero-padded infinity prints as 9e+999
        elseif mag == 0 then
          d, iDP = "0", 1
        else
          d, iDP = decode(mag, iRound, alt2 and 20 or 16, dec)
        end
        local pre
        if neg then
          if alt and not sign and kind == "float" and iDP <= iRound then
            pre = ""
          else
            pre = "-"
          end
        else
          pre = sign or ""
        end
        local exp = iDP - 1
        local rtz
        if kind == "generic" then
          precision = precision - 1
          rtz = not alt
          if exp < -4 or exp > precision then
            kind = "exp"
          else
            precision = precision - exp
            kind = "float"
          end
        else
          rtz = alt2
        end
        local e2 = kind == "exp" and 0 or iDP - 1
        local dp = precision > 0 or alt or alt2
        local buf = { pre }
        local j = 0
        local n = #d
        if e2 < 0 then
          buf[#buf + 1] = "0"
        elseif thousand then
          while e2 >= 0 do
            j = j + 1
            buf[#buf + 1] = j <= n and sub(d, j, j) or "0"
            if e2 % 3 == 0 and e2 > 1 then
              buf[#buf + 1] = ","
            end
            e2 = e2 - 1
          end
          j = j > n and n or j
        else
          j = e2 + 1
          if j > n then
            j = n
          end
          buf[#buf + 1] = sub(d, 1, j)
          e2 = e2 - j
          if e2 >= 0 then
            buf[#buf + 1] = rep("0", e2 + 1)
            e2 = -1
          end
        end
        if dp then
          buf[#buf + 1] = "."
        end
        if e2 < -1 and precision > 0 then
          local nn = -1 - e2
          if nn > precision then
            nn = precision
          end
          buf[#buf + 1] = rep("0", nn)
          precision = precision - nn
        end
        if precision > 0 then
          local nn = n - j
          if nn > precision then
            nn = precision
          end
          if nn > 0 then
            buf[#buf + 1] = sub(d, j + 1, j + nn)
            precision = precision - nn
          end
          if precision > 0 and not rtz then
            buf[#buf + 1] = rep("0", precision)
          end
        end
        local s = table.concat(buf)
        if rtz and dp then
          s = s:gsub("0+$", "")
          if sub(s, -1) == "." then
            s = alt2 and (s .. "0") or sub(s, 1, -2)
          end
        end
        if kind == "exp" then
          local x = iDP - 1
          local es = x < 0 and "-" or "+"
          x = x < 0 and -x or x
          s = s .. info.echar .. es .. (x >= 100 and format("%d", x) or format("%02d", x))
        end
        if #s < width then
          local pad = width - #s
          if left then
            s = s .. rep(" ", pad)
          elseif not zero then
            s = rep(" ", pad) .. s
          else
            local adj = #pre
            s = sub(s, 1, adj) .. rep("0", pad) .. sub(s, adj + 1)
          end
        end
        out[#out + 1] = s
        text = false -- done, width included
      end
    elseif kind == "size" then
      text = false
    elseif kind == "percent" then
      text = "%"
    elseif kind == "char" then
      local s = text_arg()
      local ch = s and prefix(s, 1, true) or ""
      if precision > 1 then
        width = width - (precision - 1)
        if width > 1 and not left then
          out[#out + 1] = rep(" ", width - 1)
          width = 0
        end
        out[#out + 1] = rep(ch, precision - 1)
      end
      text = ch
      alt2 = true
    elseif kind == "string" then
      local s = text_arg() or ""
      if precision >= 0 then
        s = prefix(s, precision, alt2)
      end
      text = s
    elseif kind == "escape" then
      local s = text_arg()
      local wrap = false
      if s == nil then
        s = info.wrap and "NULL" or "(NULL)"
      elseif info.wrap then
        wrap = true
      end
      if info.quote == '"' then
        alt = false
      end
      if precision >= 0 then
        s = prefix(s, precision, alt2)
      end
      local q = info.quote
      local body
      local unistr = false
      if alt then
        -- %#q / %#Q: unistr()-style escapes of controls and backslashes (only when there
        -- is a control character, for %#Q).
        local ctrl = s:find("[%z\1-\31]")
        if ctrl or not info.wrap then
          body = s:gsub("[%z\1-\31\\" .. q .. "]", function(ch)
            if ch == q then
              return q .. q
            elseif ch == "\\" then
              return "\\\\"
            end
            return format("\\u%04x", byte(ch))
          end)
          unistr = info.wrap and wrap
        else
          body = s:gsub(q, q .. q)
        end
      else
        body = s:gsub(q, q .. q)
      end
      if wrap then
        body = unistr and ("unistr('" .. body .. "')") or ("'" .. body .. "'")
      end
      text = body
    elseif kind == "json" then
      local s = text_arg()
      local start = #out + 1
      if s == nil then
        if info.wrap then
          out[#out + 1] = "null"
        end
      else
        if precision >= 0 then
          s = prefix(s, precision, alt2)
        end
        s = s:gsub("%z.*$", "")
        local body = s:gsub('[%z\1-\31"\\]', function(ch)
          local b = byte(ch)
          if b > 0x1f then
            return "\\" .. ch
          elseif b == 8 then
            return "\\b"
          elseif b == 9 then
            return "\\t"
          elseif b == 10 then
            return "\\n"
          elseif b == 12 then
            return "\\f"
          elseif b == 13 then
            return "\\r"
          end
          return "\\u00"
            .. sub(HEX, floor(b / 16) + 1, floor(b / 16) + 1)
            .. sub(HEX, b % 16 + 1, b % 16 + 1)
        end)
        out[#out + 1] = info.wrap and ('"' .. body .. '"') or body
      end
      local written = table.concat(out, "", start)
      local w = #written - (alt2 and continuations(written) or 0)
      if width > w then
        local sp = rep(" ", width - w)
        for k = #out, start, -1 do
          out[k] = nil
        end
        out[#out + 1] = left and (written .. sp) or (#written > 0 and (sp .. written) or sp)
      end
      text = false
    end
    if text then
      if alt2 and width > 0 then
        width = width + continuations(text)
      end
      local pad = width - #text
      if pad > 0 then
        text = left and (text .. rep(" ", pad)) or (rep(" ", pad) .. text)
      end
      out[#out + 1] = text
    end
  end
  return table.concat(out)
end

---A value as an SQL literal (func.c sqlite3QuoteValue): text in quotes ('it''s'), a blob as
---X'..', a REAL as "%!0.17g" (the fewest digits that give it back), a decimal as its digits, NULL
---as NULL; with
---escape, text with control characters as unistr('...') ("%#Q"). Booleans are TRUE /
---FALSE, JSON its text quoted (flatql's types, design 13.10, 13.11).
---@param v flatql.Value
---@param escape boolean
---@return string
function M.quote(v, escape)
  local t = T.typeof(v)
  if t == "null" then
    return "NULL"
  elseif t == "integer" then
    return T.format_integer(v --[[@as number]])
  elseif t == "real" then
    return M.format("%!0.17g", { v }, 1)
  elseif t == "decimal" then
    return v.s
  elseif t == "blob" then
    return "X'" .. T.hex(v.s) .. "'"
  elseif t == "boolean" then
    return v and "TRUE" or "FALSE"
  elseif t == "array" or t == "multiset" then
    local out = {}
    for i = 1, v.n do
      out[i] = M.quote(v[i], escape)
    end
    return t:upper() .. "[" .. table.concat(out, ", ") .. "]"
  elseif t == "row" then
    local out = {}
    for i = 1, v.n do
      out[i] = M.quote(v[i], escape)
    end
    return "ROW(" .. table.concat(out, ", ") .. ")"
  end
  return M.format(escape and "%#Q" or "%Q", { T.totext(v) }, 1)
end

return M
