-- DEFLATE (RFC 1951) and CRC-32, for the ZIP archives workbooks are (codec/zip.lua), with
-- arithmetic only (Lua 5.1 has no bitwise operators). inflate reads every kind of block;
-- deflate writes blocks of dynamic Huffman codes, or stored ones where these are shorter.
local M = {}

local byte, char, sub = string.byte, string.char, string.sub
local floor, min = math.floor, math.min
local concat = table.concat
local unpack = rawget(_G, "unpack") or rawget(table, "unpack") -- 5.1 / 5.2+

local POW = {}
for i = 0, 48 do
  POW[i] = 2 ^ i
end

-- CRC-32 --------------------------------------------------------------------------------

-- The exclusive or of two bytes at a * 256 + b, and the CRC table's four bytes (the lowest
-- first); made when first needed.
local XOR, C0, C1, C2, C3

local function crc_tables()
  local nib = {}
  for a = 0, 15 do
    for b = 0, 15 do
      local r, p, x, y = 0, 1, a, b
      for _ = 1, 4 do
        if x % 2 ~= y % 2 then
          r = r + p
        end
        x, y, p = floor(x / 2), floor(y / 2), p * 2
      end
      nib[a * 16 + b] = r
    end
  end
  local xor = {}
  for a = 0, 255 do
    local ah, al = floor(a / 16), a % 16
    for b = 0, 255 do
      xor[a * 256 + b] = nib[ah * 16 + floor(b / 16)] * 16 + nib[al * 16 + b % 16]
    end
  end
  C0, C1, C2, C3 = {}, {}, {}, {}
  for n = 0, 255 do
    local c0, c1, c2, c3 = n, 0, 0, 0
    for _ = 1, 8 do
      local odd = c0 % 2 == 1
      c0 = floor(c0 / 2) + (c1 % 2) * 128
      c1 = floor(c1 / 2) + (c2 % 2) * 128
      c2 = floor(c2 / 2) + (c3 % 2) * 128
      c3 = floor(c3 / 2)
      if odd then -- the polynomial EDB88320
        c0, c1 = xor[c0 * 256 + 0x20], xor[c1 * 256 + 0x83]
        c2, c3 = xor[c2 * 256 + 0xB8], xor[c3 * 256 + 0xED]
      end
    end
    C0[n], C1[n], C2[n], C3[n] = c0, c1, c2, c3
  end
  XOR = xor
end

---The CRC-32 of bytes, as ZIP has it.
---@param s string
---@return integer
function M.crc32(s)
  if not XOR then
    crc_tables()
  end
  local X, T0, T1, T2, T3 = XOR, C0, C1, C2, C3
  local a, b, c, d = 255, 255, 255, 255
  for i = 1, #s do
    local t = X[a * 256 + byte(s, i)]
    a, b, c, d = X[b * 256 + T0[t]], X[c * 256 + T1[t]], X[d * 256 + T2[t]], T3[t]
  end
  return (255 - a) + (255 - b) * 256 + (255 - c) * 65536 + (255 - d) * 16777216
end

-- Codes -----------------------------------------------------------------------------------

-- Lengths' and distances' codes: the least value of each and its extra bits.
local LBASE, LBITS, DBASE, DBITS = {}, {}, {}, {}
do
  local v = 3
  for i = 0, 27 do
    local e = i < 8 and 0 or floor(i / 4) - 1
    LBASE[257 + i], LBITS[257 + i] = v, e
    v = v + POW[e]
  end
  LBASE[285], LBITS[285] = 258, 0
  v = 1
  for i = 0, 29 do
    local e = i < 4 and 0 or floor(i / 2) - 1
    DBASE[i], DBITS[i] = v, e
    v = v + POW[e]
  end
end

-- The order in which the lengths of the code lengths' own code are written.
local ORDER = { 16, 17, 18, 0, 8, 7, 9, 6, 10, 5, 11, 4, 12, 3, 13, 2, 14, 1, 15 }

local function reversed(code, len)
  local r = 0
  for _ = 1, len do
    r = r * 2 + code % 2
    code = floor(code / 2)
  end
  return r
end

-- The canonical codes of lengths (by symbol from 0 to n - 1), their bits reversed as they are
-- in the stream; nil when there are more codes than bits have room for, and whether some are
-- left over.
local function canonical(lens, n)
  local count, nxt = {}, {}
  for l = 0, 15 do
    count[l] = 0
  end
  for s = 0, n - 1 do
    local l = lens[s] or 0
    count[l] = count[l] + 1
  end
  local code, left = 0, 1
  count[0] = 0
  for l = 1, 15 do
    code = (code + count[l - 1]) * 2
    nxt[l] = code
    left = left * 2 - count[l]
    if left < 0 then
      return nil
    end
  end
  local codes = {}
  for s = 0, n - 1 do
    local l = lens[s] or 0
    if l > 0 then
      codes[s] = reversed(nxt[l], l)
      nxt[l] = nxt[l] + 1
    end
  end
  return codes, left > 0
end

-- inflate ---------------------------------------------------------------------------------

local FAST = 9 -- the bits a code's first table looks at

-- What reads a code: [the next FAST bits] = symbol * 16 + its length; longer codes are in a
-- second table, by all their bits: long[length][bits] = symbol.
local function decoder(lens, n)
  local codes, open = canonical(lens, n)
  if not codes then
    return nil
  end
  local fast, long, longest = {}, {}, 0
  for s, code in pairs(codes) do
    local l = lens[s]
    if l > longest then
      longest = l
    end
    if l <= FAST then
      local step = POW[l]
      for k = code, POW[FAST] - 1, step do
        fast[k] = s * 16 + l
      end
    else
      long[l] = long[l] or {}
      long[l][code] = s
    end
  end
  return { fast = fast, long = long, longest = longest, open = open }
end

local fixed_lit, fixed_dist

local function fixed()
  if not fixed_lit then
    local lens, d = {}, {}
    for s = 0, 287 do
      lens[s] = s < 144 and 8 or s < 256 and 9 or s < 280 and 7 or 8
    end
    for s = 0, 29 do
      d[s] = 5
    end
    d[30], d[31] = 5, 5
    fixed_lit, fixed_dist = decoder(lens, 288), decoder(d, 32)
  end
  return fixed_lit, fixed_dist
end

local BAD = {}

---The bytes a DEFLATE stream holds; nil and why when it is damaged, or longer than size.
---@param s string
---@param from integer? where the stream begins (1)
---@param size integer? the bytes it must have, no more and no less
---@return string? data, string? err
function M.inflate(s, from, size)
  local pos = from or 1
  local buf, have = 0, 0 -- bits read and not used, the next one lowest
  local out, n = {}, 0 -- bytes not yet in pieces, at least the last 32 KB once there are
  local pieces, done = {}, 0

  local function fail(why)
    BAD.why = why
    error(BAD, 0)
  end

  local function need(k)
    while have < k do
      local b = byte(s, pos)
      if not b then
        fail("the compressed data ends early")
      end
      buf = buf + b * POW[have]
      have, pos = have + 8, pos + 1
    end
  end

  local function bits(k)
    if k == 0 then
      return 0
    end
    need(k)
    local p = POW[k]
    local v = buf % p
    buf, have = (buf - v) / p, have - k
    return v
  end

  -- The next symbol of a code; the bits after the stream's end read as zeros while it lasts.
  local function symbol(d)
    while have < 15 do
      local b = byte(s, pos)
      if not b then
        break
      end
      buf = buf + b * POW[have]
      have, pos = have + 8, pos + 1
    end
    local e = d.fast[buf % 512]
    if e then
      local l = e % 16
      if l > have then
        fail("the compressed data ends early")
      end
      buf, have = floor(buf / POW[l]), have - l
      return (e - l) / 16
    end
    for l = FAST + 1, d.longest do
      local t = d.long[l]
      local sym = t and t[buf % POW[l]]
      if sym then
        if l > have then
          fail("the compressed data ends early")
        end
        buf, have = floor(buf / POW[l]), have - l
        return sym
      end
    end
    fail(have < 15 and "the compressed data ends early" or "a code that is none")
  end

  -- All but the last 32 KB go to a piece.
  local function flush(all)
    local upto = all and n or n - 32768
    for i = 1, upto, 4096 do
      pieces[#pieces + 1] = char(unpack(out, i, min(i + 4095, upto)))
    end
    if not all then
      for i = 1, 32768 do
        out[i] = out[upto + i]
      end
    end
    done, n = done + upto, n - upto
  end

  local function room(k)
    if size and done + n + k > size then
      fail("more data than the archive says")
    end
  end

  local function stored()
    local drop = have % 8
    bits(drop)
    local len = bits(16)
    if bits(16) ~= 65535 - len then
      fail("a stored block's length is damaged")
    end
    pos = pos - have / 8 -- whole bytes read ahead
    buf, have = 0, 0
    if pos + len - 1 > #s then
      fail("the compressed data ends early")
    end
    room(len)
    for i = pos, pos + len - 1 do
      n = n + 1
      out[n] = byte(s, i)
      if n >= 98304 then
        flush()
      end
    end
    pos = pos + len
  end

  local function dynamic()
    local nlit, ndist, nlen = bits(5) + 257, bits(5) + 1, bits(4) + 4
    if nlit > 286 or ndist > 30 then
      fail("a block with too many codes")
    end
    local cl = {}
    for i = 1, nlen do
      cl[ORDER[i]] = bits(3)
    end
    local d = decoder(cl, 19)
    if not d or d.open then
      fail("the code of a block's codes is damaged")
    end
    local lens, i = {}, 0
    while i < nlit + ndist do
      local sym = symbol(d)
      if sym < 16 then
        lens[i], i = sym, i + 1
      else
        local v = 0
        local times
        if sym == 16 then
          v, times = lens[i - 1], 3 + bits(2)
          if not v then
            fail("a block's codes begin with a repeat")
          end
        elseif sym == 17 then
          times = 3 + bits(3)
        else
          times = 11 + bits(7)
        end
        if i + times > nlit + ndist then
          fail("a block with too many codes")
        end
        for _ = 1, times do
          lens[i], i = v, i + 1
        end
      end
    end
    if lens[256] == 0 then
      fail("a block without an end")
    end
    local dl, used = {}, 0
    for k = 0, ndist - 1 do
      dl[k] = lens[nlit + k]
      used = used + (dl[k] > 0 and 1 or 0)
    end
    for k = nlit, nlit + ndist - 1 do
      lens[k] = nil
    end
    local lit, dist = decoder(lens, nlit), decoder(dl, ndist)
    if not lit or not dist or lit.open or dist.open and used > 1 then
      fail("a block's codes are damaged")
    end
    return lit, dist
  end

  local function codes(lit, dist)
    while true do
      local sym = symbol(lit)
      if sym < 256 then
        room(1)
        n = n + 1
        out[n] = sym
      elseif sym == 256 then
        return
      else
        local base = LBASE[sym]
        if not base then
          fail("a length that is none")
        end
        local len = base + bits(LBITS[sym])
        local ds = symbol(dist)
        if not DBASE[ds] then
          fail("a distance that is none")
        end
        local back = DBASE[ds] + bits(DBITS[ds])
        if back > n then
          fail("a distance beyond the start")
        end
        room(len)
        for i = n + 1, n + len do
          out[i] = out[i - back]
        end
        n = n + len
      end
      if n >= 98304 then
        flush()
      end
    end
  end

  local ok, err = pcall(function()
    repeat
      local last, kind = bits(1), bits(2)
      if kind == 0 then
        stored()
      elseif kind == 1 then
        codes(fixed())
      elseif kind == 2 then
        codes(dynamic())
      else
        fail("a block of no known kind")
      end
    until last == 1
    flush(true)
    if size and done ~= size then
      fail("less data than the archive says")
    end
  end)
  if ok then
    return concat(pieces)
  elseif err == BAD then
    return nil, BAD.why
  end
  error(err, 0)
end

-- deflate ---------------------------------------------------------------------------------

-- Code lengths (by symbol from 0) for symbols used freq[s] times, none over limit: Huffman's,
-- the frequencies evened out until they fit.
local function lengths(freq, n, limit)
  local used = {}
  for s = 0, n - 1 do
    if (freq[s] or 0) > 0 then
      used[#used + 1] = s
    end
  end
  local lens = {}
  for s = 0, n - 1 do
    lens[s] = 0
  end
  if #used < 2 then -- (a code has two symbols at least, for readers that insist)
    local s = used[1] or 0
    lens[s], lens[s == 0 and 1 or 0] = 1, 1
    return lens
  end
  local div = 1
  while true do
    local leaves = {}
    for i, s in ipairs(used) do
      leaves[i] = { w = math.ceil(freq[s] / div), s = s }
    end
    table.sort(leaves, function(a, b)
      return a.w < b.w or a.w == b.w and a.s < b.s
    end)
    -- Two queues, each in order: the leaves, and the nodes made from the two lightest.
    local nodes, i, j = {}, 1, 1
    local function lightest()
      local a, b = leaves[i], nodes[j]
      if a and (not b or a.w <= b.w) then
        i = i + 1
        return a
      end
      j = j + 1
      return b
    end
    for k = 1, #leaves - 1 do
      local a, b = lightest(), lightest()
      nodes[k] = { w = a.w + b.w, a, b }
    end
    local deepest = 0
    nodes[#nodes].d = 0
    for k = #nodes, 1, -1 do
      local d = nodes[k].d + 1
      nodes[k][1].d, nodes[k][2].d = d, d
      deepest = d > deepest and d or deepest
    end
    if deepest <= limit then
      for _, l in ipairs(leaves) do
        lens[l.s] = l.d
      end
      return lens
    end
    div = div * 2
  end
end

local LCODE, DCODE = {}, {} -- a length's code; a distance's, up to 256 and by 128 beyond
do
  for c = 257, 285 do
    for v = LBASE[c], min(258, LBASE[c] + POW[LBITS[c]] - 1) do
      LCODE[v] = c
    end
  end
  for c = 0, 29 do
    for v = DBASE[c], DBASE[c] + POW[DBITS[c]] - 1 do
      if v <= 256 then
        DCODE[v] = c
      elseif (v - 1) % 128 == 0 then
        DCODE[256 + (v - 1) / 128] = c
      end
    end
  end
end

local function dist_code(d)
  return d <= 256 and DCODE[d] or DCODE[256 + floor((d - 1) / 128)]
end

local BLOCK = 16384 -- symbols in a block
local CHAIN = 12 -- how many earlier places a match is looked for at

---Bytes compressed as a DEFLATE stream.
---@param s string
---@return string
function M.deflate(s)
  local out, buf, have = {}, 0, 0
  local function put(v, k)
    buf = buf + v * POW[have]
    have = have + k
    while have >= 8 do
      local b = buf % 256
      out[#out + 1] = char(b)
      buf, have = (buf - b) / 256, have - 8
    end
  end

  local total = #s
  local head, prev = {}, {}
  local syms, dists, ns = {}, {}, 0 -- a byte, or 256 + a match's length and its distance
  local start = 1 -- of the block in s

  local function block(stop, last)
    local lf, df = { [256] = 1 }, {}
    for i = 1, ns do
      local v = syms[i]
      if v < 256 then
        lf[v] = (lf[v] or 0) + 1
      else
        local c, d = LCODE[v - 256], dist_code(dists[i])
        lf[c], df[d] = (lf[c] or 0) + 1, (df[d] or 0) + 1
      end
    end
    local ll, dl = lengths(lf, 286, 15), lengths(df, 30, 15)
    local nlit, ndist = 286, 30
    while nlit > 257 and ll[nlit - 1] == 0 do
      nlit = nlit - 1
    end
    while ndist > 1 and dl[ndist - 1] == 0 do
      ndist = ndist - 1
    end
    -- The lengths as their own code has them: repeats of the one before and of zeros.
    local all, runs, cf = {}, {}, {}
    for i = 0, nlit - 1 do
      all[#all + 1] = ll[i]
    end
    for i = 0, ndist - 1 do
      all[#all + 1] = dl[i]
    end
    local i = 1
    local function run(sym, extra, k)
      runs[#runs + 1] = { sym, extra, k }
      cf[sym] = (cf[sym] or 0) + 1
    end
    while i <= #all do
      local v, j = all[i], i
      while all[j + 1] == v do
        j = j + 1
      end
      local times = j - i + 1
      if v ~= 0 then
        run(v, 0, 0)
        times = times - 1
      end
      while times >= 3 do
        local t
        if v ~= 0 then
          t = min(times, 6)
          run(16, t - 3, 2)
        elseif times <= 10 then
          t = times
          run(17, t - 3, 3)
        else
          t = min(times, 138)
          run(18, t - 11, 7)
        end
        times = times - t
      end
      for _ = 1, times do
        run(v, 0, 0)
      end
      i = j + 1
    end
    local cl = lengths(cf, 19, 7)
    local nlen = 19
    while nlen > 4 and cl[ORDER[nlen]] == 0 do
      nlen = nlen - 1
    end
    -- Its size, against the bytes as they are.
    local size = 17 + nlen * 3
    for _, r in ipairs(runs) do
      size = size + cl[r[1]] + r[3]
    end
    for c, f in pairs(lf) do
      size = size + f * (ll[c] + (LBITS[c] or 0))
    end
    for c, f in pairs(df) do
      size = size + f * (dl[c] + DBITS[c])
    end
    local len = stop - start + 1
    if len <= 65535 and size > len * 8 + 40 then
      put(last and 1 or 0, 3)
      if have > 0 then
        put(0, 8 - have)
      end
      put(len, 16)
      put(65535 - len, 16)
      out[#out + 1] = sub(s, start, stop)
    else
      put((last and 1 or 0) + 4, 3)
      put(nlit - 257, 5)
      put(ndist - 1, 5)
      put(nlen - 4, 4)
      for k = 1, nlen do
        put(cl[ORDER[k]], 3)
      end
      local cc = assert((canonical(cl, 19)))
      for _, r in ipairs(runs) do
        put(cc[r[1]], cl[r[1]])
        put(r[2], r[3])
      end
      local lc, dc = assert((canonical(ll, 286))), assert((canonical(dl, 30)))
      for k = 1, ns do
        local v = syms[k]
        if v < 256 then
          put(lc[v], ll[v])
        else
          local l, d = v - 256, dists[k]
          local c, e = LCODE[l], dist_code(d)
          put(lc[c], ll[c])
          put(l - LBASE[c], LBITS[c])
          put(dc[e], dl[e])
          put(d - DBASE[e], DBITS[e])
        end
      end
      put(lc[256], ll[256])
    end
    ns, start = 0, stop + 1
  end

  local i = 1
  local b1, b2 = byte(s, 1, 2)
  local function enter(at) -- the three bytes at a place, for the matches after it
    local b3 = byte(s, at + 2)
    if b3 then
      local key = b1 * 65536 + b2 * 256 + b3
      prev[at % 32768] = head[key]
      head[key] = at
    end
    b1, b2 = b2, b3
  end
  while i <= total do
    local best, where = 2, nil
    local b3 = byte(s, i + 2)
    if b3 then
      local at, tries = head[b1 * 65536 + b2 * 256 + b3], CHAIN
      local most = min(258, total - i + 1)
      while at and i - at <= 32768 and tries > 0 do
        if byte(s, at + best) == byte(s, i + best) then
          local l = 3
          while l < most and byte(s, at + l) == byte(s, i + l) do
            l = l + 1
          end
          if l > best then
            best, where = l, at
            if l == most then
              break
            end
          end
        end
        local before = prev[at % 32768]
        if not before or before >= at then
          break -- (its place was taken by a later one)
        end
        at, tries = before, tries - 1
      end
    end
    ns = ns + 1
    if where then
      syms[ns], dists[ns] = 256 + best, i - where
      for k = i, i + best - 1 do
        enter(k)
      end
      i = i + best
    else
      syms[ns] = b1
      enter(i)
      i = i + 1
    end
    if ns == BLOCK and i <= total then
      block(i - 1, false)
    end
  end
  block(total, true)
  if have > 0 then
    put(0, 8 - have)
  end
  return concat(out)
end

return M
