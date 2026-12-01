-- LIKE and GLOB matching (ARCHITECTURE.md#values): SQLite's patternCompare (func.c), with
-- its reading of UTF-8 and its ASCII-only case folding for LIKE. Strings end at their end
-- or at a NUL byte, as C strings do in SQLite.
local M = {}

local U8 = require("flatql.utf8util")

local byte = string.byte

local MATCH, NOMATCH, NOWILDCARDMATCH = 0, 1, 2

-- The character at byte i (0 at the end or at a NUL) and the index after it (Utf8Read).
local function read(s, i)
  local c = byte(s, i)
  if not c or c == 0 then
    return 0, i
  end
  if c < 0x80 then
    return c, i + 1
  end
  return U8.read(s, i)
end

local function lower(c)
  if c >= 65 and c <= 90 then
    return c + 32
  end
  return c
end

-- patternCompare (func.c): info = { all, one, nocase, set }; other is the escape character
-- (LIKE) or '[' (GLOB).
local function compare(p, pi, s, si, info, other)
  local all, one, nocase = info.all, info.one, info.nocase
  local escaped = nil -- one past the last escaped pattern character
  while true do
    local c
    c, pi = read(p, pi)
    if c == 0 then
      break
    end
    if c == all then
      -- Skip "*" and "?" (each "?" taking one input character).
      while true do
        c, pi = read(p, pi)
        if c == all then -- luacheck: ignore 542
        elseif c == one and one ~= 0 then
          local c2
          c2, si = read(s, si)
          if c2 == 0 then
            return NOWILDCARDMATCH
          end
        else
          break
        end
      end
      if c == 0 then
        return MATCH
      elseif c == other then
        if not info.set then
          c, pi = read(p, pi)
          if c == 0 then
            return NOWILDCARDMATCH
          end
        else
          -- "[...]" right after "*": try every position (rare, slow).
          local at = pi - 1
          while byte(s, si) and byte(s, si) ~= 0 do
            local m = compare(p, at, s, si, info, other)
            if m ~= NOMATCH then
              return m
            end
            si = U8.skip(s, si)
          end
          return NOWILDCARDMATCH
        end
      end
      -- Find the next occurrence of c in the input and match the rest from there.
      while true do
        local c2
        c2, si = read(s, si)
        if c2 == 0 then
          break
        end
        if c2 == c or (nocase and c < 0x80 and c2 < 0x80 and lower(c2) == lower(c)) then
          local m = compare(p, pi, s, si, info, other)
          if m ~= NOMATCH then
            return m
          end
        end
      end
      return NOWILDCARDMATCH
    end
    local in_set = false -- a [...] set matched one character: go on
    if c == other then
      if not info.set then
        c, pi = read(p, pi)
        if c == 0 then
          return NOMATCH
        end
        escaped = pi
      else
        local prior, seen, invert = 0, false, false
        local c1
        c1, si = read(s, si)
        if c1 == 0 then
          return NOMATCH
        end
        local c2
        c2, pi = read(p, pi)
        if c2 == 94 then -- ^
          invert = true
          c2, pi = read(p, pi)
        end
        if c2 == 93 then -- ]
          if c1 == 93 then
            seen = true
          end
          c2, pi = read(p, pi)
        end
        while c2 ~= 0 and c2 ~= 93 do
          local nb = byte(p, pi)
          if c2 == 45 and nb ~= 93 and nb and nb ~= 0 and prior > 0 then -- '-'
            c2, pi = read(p, pi)
            if c1 >= prior and c1 <= c2 then
              seen = true
            end
            prior = 0
          else
            if c1 == c2 then
              seen = true
            end
            prior = c2
          end
          c2, pi = read(p, pi)
        end
        if c2 == 0 or seen == invert then
          return NOMATCH
        end
        in_set = true
      end
    end
    if not in_set then
      local c2
      c2, si = read(s, si)
      if c ~= c2 then
        local ok = nocase and c < 0x80 and c2 < 0x80 and lower(c) == lower(c2)
        if not ok and not (c == one and pi ~= escaped and c2 ~= 0) then
          return NOMATCH
        end
      end
    end
  end
  local b = byte(s, si)
  return (not b or b == 0) and MATCH or NOMATCH
end

local LIKE = { all = 37, one = 95, nocase = true, set = false } -- % _
local GLOB = { all = 42, one = 63, nocase = false, set = true } -- * ?

---Whether s matches a LIKE pattern (case-insensitive for ASCII letters); esc is the
---escape character's code point or nil.
---@param pattern string
---@param s string
---@param esc integer?
---@return boolean
function M.like(pattern, s, esc)
  return compare(pattern, 1, s, 1, LIKE, esc or 0) == MATCH
end

---Whether s matches a GLOB pattern (case-sensitive; *, ?, [...]).
---@param pattern string
---@param s string
---@return boolean
function M.glob(pattern, s)
  return compare(pattern, 1, s, 1, GLOB, 91) == MATCH -- [
end

return M
