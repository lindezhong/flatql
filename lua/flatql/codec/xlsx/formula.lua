-- The references in a formula (Excel's A1 notation, as files have it): what a formula says once
-- rows or columns were taken out or put in, and once it is copied to another cell. A formula is
-- read only as far as its references: strings, names, functions and tables' [columns] stay.
local M = {}

local S = require("flatql.codec.xlsx.sheet")

local find, sub, match, byte = string.find, string.sub, string.match, string.byte

M.ROWS, M.COLUMNS = 1048576, 16384

-- Places moved -------------------------------------------------------------------------------

-- How many of a sorted list are less than x, or not more than it.
local function below(list, x, too)
  local lo, hi = 1, #list
  while lo <= hi do
    local mid = math.floor((lo + hi) / 2)
    if list[mid] < x or too and list[mid] == x then
      lo = mid + 1
    else
      hi = mid - 1
    end
  end
  return lo - 1
end

---What rows or columns become by changes made one after another: { gone = { numbers, sorted } }
---(taken out), { at, n } (n put in before at), or { at, n, under = { first, c1, c2 }, still }: n
---rows put in under an Excel table's last, whose rows begin at first: an area that has all its rows
---in its columns has the new ones too; still: nothing was there to move. It gives area(a, b, c1,
---c2), what is left of a to b (nil: nothing; c1, c2: its columns), and near(a), the place of a, or
---of what is now where it was.
---@param ops table[]
---@param max integer the last row or column a sheet has, which an area to it keeps
---@return table map
function M.map(ops, max)
  local map = {}
  function map.area(a, b, c1, c2)
    local whole = b == max
    for _, op in ipairs(ops) do
      if op.gone then
        a, b = a - below(op.gone, a), b - below(op.gone, b, true)
        if b < a then
          return nil
        end
      else
        local t = op.under
        if t and b == op.at - 1 and c1 and c1 >= t.c1 and c2 <= t.c2 then
          b = (a == t.first or a == t.first - 1) and b + op.n or b
        elseif not op.still then
          a, b = a >= op.at and a + op.n or a, b >= op.at and b + op.n or b
        end
      end
    end
    return a, whole and max or math.min(b, max)
  end
  function map.near(a)
    for _, op in ipairs(ops) do
      if op.gone then
        a = a - below(op.gone, a)
      elseif a >= op.at and not op.still then
        a = a + op.n
      end
    end
    return a
  end
  return map
end

-- Formulas -----------------------------------------------------------------------------------

-- One corner of a reference: { c, r (one may be nil: B:B, 2:2), fixed_c, fixed_r ($) }.
local function corner(s)
  local dc, c, dr, r = match(s, "^(%$?)(%a%a?%a?)(%$?)(%d+)$")
  if c then
    local col, row = S.column(c:upper()), tonumber(r)
    if col <= M.COLUMNS and row >= 1 and row <= M.ROWS then
      return { c = col, r = row, fixed_c = dc, fixed_r = dr }
    end
    return nil
  end
  dc, c = match(s, "^(%$?)(%a%a?%a?)$")
  if c then
    return S.column(c:upper()) <= M.COLUMNS and { c = S.column(c:upper()), fixed_c = dc } or nil
  end
  dr, r = match(s, "^(%$?)(%d+)$")
  if r and tonumber(r) >= 1 and tonumber(r) <= M.ROWS then
    return { r = tonumber(r), fixed_r = dr }
  end
end

local function text_of(p)
  return (p.c and p.fixed_c .. S.letters(p.c) or "")
    .. (p.r and p.fixed_r .. ("%d"):format(p.r) or "")
end

-- Where a [ ... ] that begins at i ends, those in it too; ' escapes a character.
local function bracket(f, i)
  local depth, n = 0, #f
  while i <= n do
    local c = byte(f, i)
    if c == 39 then
      i = i + 1
    elseif c == 91 then
      depth = depth + 1
    elseif c == 93 then
      depth = depth - 1
      if depth == 0 then
        return i
      end
    end
    i = i + 1
  end
  return n
end

local WORD = "^[%w_%.\\%$%?\128-\255]+"

---A formula with each reference as change gives it: change(sheet (its name, nil when it is not
---said), a, b (corners; b nil: one cell)) returns the reference's new text without its sheet, or
---nil to keep it. References to other workbooks, and to a range of sheets, are kept. One that is
---lost is #REF! without its sheet, which every program reads.
---@param f string
---@param change fun(sheet: string?, a: table, b: table?): string?
---@return string
function M.each(f, change)
  local out, n, from, i = {}, #f, 1, 1
  local function reference(sheet, at)
    -- The reference at a place, a word: its end, and its corners.
    local s, e = find(f, WORD, at)
    if not s then
      return nil
    end
    local a = corner(sub(f, s, e))
    if not a or find(f, "^[%(%[!]", e + 1) then
      return nil
    end
    local s2, e2 = find(f, WORD, e + 2)
    if s2 and byte(f, e + 1) == 58 and not find(f, "^[%(%[!]", e2 + 1) then
      local b = corner(sub(f, s2, e2))
      if b and (a.c == nil) == (b.c == nil) and (a.r == nil) == (b.r == nil) then
        return e2, a, b, sheet
      end
    end
    if a.c and a.r then
      return e, a, nil, sheet
    end
  end
  local function take(sheet, at, start)
    local e, a, b = reference(sheet, at)
    if not (e and a) then
      return false
    end
    local new = change(sheet, a, b)
    if new then
      out[#out + 1] = sub(f, from, (new == "#REF!" and start or at) - 1)
      out[#out + 1] = new
      from = e + 1
    end
    i = e + 1
    return true
  end
  while i <= n do
    local c = byte(f, i)
    if c == 34 then -- "text"
      local _, e = find(f, '^"[^"]*"', i)
      i = (e or n) + 1
    elseif c == 39 then -- 'a sheet'!A1
      local start, e = i, i ---@type integer, integer?
      local twice
      repeat
        e = find(f, "'", e + 1, true)
        twice = e and byte(f, e + 1) == 39
        e = twice and e + 1 or e
      until not twice
      if not e then
        break
      end
      local name = sub(f, i + 1, e - 1):gsub("''", "'")
      i = e + 1
      if byte(f, i) == 33 then
        i = i + 1
        local mine = not find(name, "[%[%]:]")
        if not (mine and take(name, i, start)) then
          local _, stop = find(f, WORD, i)
          i = (stop or i - 1) + 1
        end
      end
    elseif c == 91 then
      i = bracket(f, i) + 1
      local _, e = find(f, WORD .. "!" .. sub(WORD, 2), i) -- [1]Sheet1!A1: another workbook's
      i = (e or i - 1) + 1
    elseif c == 35 then -- #REF!, #N/A
      local _, e = find(f, "^#[%u%d/]+[!%?]?", i)
      i = (e or i) + 1
    else
      local s, e = find(f, WORD, i)
      if not s then
        i = i + 1
      elseif byte(f, e + 1) == 33 then
        i = e + 2
        if not take(sub(f, s, e), i, s) then
          local _, stop = find(f, WORD, i)
          i = (stop or i - 1) + 1
        end
      elseif find(f, "^:[%w_%.\\\128-\255]+!", e + 1) then -- Sheet1:Sheet3!A1
        local _, stop = find(f, "^:[%w_%.\\\128-\255]+![%w%$:]*", e + 1)
        i = stop + 1
      elseif not take(nil, i) then
        i = e + 1
      end
    end
  end
  if #out == 0 then
    return f
  end
  out[#out + 1] = sub(f, from)
  return table.concat(out)
end

---A formula once rows and columns of a sheet moved. own: whether the formula is on that sheet;
---name: the sheet's; maps: { r?, c? } (M.map).
---@param f string
---@param own boolean
---@param name string
---@param maps { r: table?, c: table? }
---@return string
function M.moved(f, own, name, maps)
  name = name:lower()
  return M.each(f, function(sheet, a, b)
    if sheet and sheet:lower() ~= name or not sheet and not own then
      return nil
    end
    local x, y = {}, b and {} or nil
    for k, v in pairs(a) do
      x[k] = v
    end
    for k, v in pairs(b or {}) do
      ---@cast y -nil
      y[k] = v
    end
    for axis, map in pairs(maps) do
      if x[axis] then
        local lo, hi = a[axis], b and b[axis] or a[axis]
        local turned = lo > hi
        local c1, c2 = a.c, b and b.c or a.c
        if c2 and c2 < c1 then
          c1, c2 = c2, c1
        end
        lo, hi = map.area(math.min(lo, hi), math.max(lo, hi), b and c1, b and c2)
        if not lo then
          return "#REF!"
        end
        x[axis] = turned and hi or lo
        if y then
          y[axis] = turned and lo or hi
        end
      end
    end
    return text_of(x) .. (y and ":" .. text_of(y) or "")
  end)
end

---A formula copied to a cell some rows and columns away: what has no $ moves with it.
---@param f string
---@param rows integer
---@param columns integer
---@return string
function M.copied(f, rows, columns)
  return M.each(f, function(_, a, b)
    local out = {}
    for i, p in ipairs({ a, b }) do
      local c = p.c and p.fixed_c == "" and p.c + columns or p.c
      local r = p.r and p.fixed_r == "" and p.r + rows or p.r
      if c and (c < 1 or c > M.COLUMNS) or r and (r < 1 or r > M.ROWS) then
        return "#REF!"
      end
      out[i] = text_of({ c = c, r = r, fixed_c = p.fixed_c, fixed_r = p.fixed_r })
    end
    return table.concat(out, ":")
  end)
end

return M
