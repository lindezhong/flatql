-- x IN (SELECT ...) whose values work_mem has no room for (ARCHITECTURE.md#temporary-files), a term
-- of a WHERE that is joined by AND: a semi-join in parts on disk, as PostgreSQL makes of it. The
-- values go to a temporary file by a hash of their keys. Then the IN says yes for each row
-- (planner in_select), and the rows for which the whole WHERE holds so are kept in a file too, by
-- the same hash; one part's values at a time are held and looked up, and the rows found are merged
-- by when they came: the query has them in the order it would.
--
-- An error of another term may not be one, when the IN is false: such a row is kept with the rest,
-- and its WHERE is computed again with the answer of the IN, which raises it or does not.
local partjoin = require("flatql.partjoin")
local spill = require("flatql.spill")
local T = require("flatql.types")

local NULL, truth = T.NULL, T.truth

local M = {}

local PARTS = 64

---The IN of a WHERE. o: { left = the bare column's function, apply = its affinity and the values',
---key = the collation's key function or false, same = whether two values are equal, one by one,
---each = function(take) that gives the values }
---@param o table
---@return table
function M.new(o)
  local semi = { on = false }
  local parts -- the values on disk
  local has_null, texts, dated, zones, holes

  -- A value's key, as a hash table has it.
  local function key_of(v)
    if o.key and type(v) == "string" then
      v = o.key(v)
    end
    local key = T.key(v)
    return key == key and key or "\255nan"
  end

  local function to_part(v)
    if v == NULL then
      has_null = true
      return
    end
    texts = texts or type(v) == "string"
    dated = dated or T.reads_text(v)
    holes = holes or T.equals_none(v)
    local zone = T.zone_kind(v)
    if zone then
      zones[zone] = true
    end
    parts.add(partjoin.part_of(key_of(v), PARTS), { v })
  end

  ---The values: a list while there is room; else they are on disk, semi.late is set, and nothing is
  ---given.
  ---@param mem table?
  ---@return table?
  function semi.values(mem)
    local list, n, kept = {}, 0, 0
    parts, semi.late, semi.answer = nil, nil, 1
    o.each(function(row)
      local v = row[1]
      if parts then
        to_part(o.apply(v))
        return
      end
      n = n + 1
      list[n] = v
      if mem then
        local size = type(v) == "number" and 120 or 40 + spill.size(row, 1)
        kept, mem.used = kept + size, mem.used + size
        if mem.used > mem.limit and kept * 8 >= mem.limit then
          if spill.available(mem) then
            mem.used = mem.used - kept
            has_null, texts, dated, zones, holes = false, false, false, {}, false
            parts = spill.parts(mem, PARTS, 1, function()
              return 0
            end)
            for i = 1, n do
              to_part(o.apply(list[i]))
            end
            list = {}
          end
          mem = nil
        end
      end
    end)
    semi.late, semi.known = parts ~= nil, true
    return not parts and list or nil
  end

  ---Lets go of the values.
  function semi.release()
    if parts then
      parts.close()
    end
    parts, semi.late, semi.known = nil, nil, nil
  end

  ---The rows whose value is among those of the IN, and of the rows with an error all.
  ---@param mem table
  ---@param n integer a record's length
  ---@param err integer the place in it of whether the row had an error
  ---@param at integer the place for the IN's answer
  ---@param seq integer the place of the row's number
  ---@return { add: fun(rec: table), rows: fun(): fun(): table? } add does not keep rec
  function semi.stage(mem, n, err, at, seq)
    local function by_place(a, b)
      return a[seq] - b[seq]
    end
    local lefts = spill.parts(mem, PARTS, n, by_place)
    local outs = spill.parts(mem, PARTS, n, by_place)
    local others = spill.sorter(mem, n, by_place) -- (rows given, that are in no part)
    local odd = {}
    local function copy(rec)
      local c = {}
      for i = 1, n do
        c[i] = rec[i]
      end
      return c
    end
    local function add(rec)
      local raw = o.left(rec)
      local v = o.apply(raw)
      if v == NULL then
        if rec[err] then
          rec[at] = NULL
          others.add(copy(rec))
        end
      elseif
        -- (values with other keys may be equal: planner in_select)
        holes
        or T.equals_none(v)
        or dated and (T.meets_other(v, zones) or type(v) == "string")
        or texts and T.reads_text(v)
      then
        odd[#odd + 1] = { rec = copy(rec), v = raw }
      else
        lefts.add(partjoin.part_of(key_of(v), PARTS), rec)
      end
    end
    local function rows()
      local none = has_null and NULL or 0
      for p = 1, PARTS do
        local set = {}
        for r in parts.rows(p) do
          local w = r[1]
          set[key_of(w)] = true
          for _, x in ipairs(odd) do
            if not x.found and o.same(x.v, w) then
              x.found = true
            end
          end
        end
        for rec in lefts.rows(p) do
          local found = set[key_of(o.apply(o.left(rec)))]
          if found or rec[err] then
            rec[at] = found and 1 or none
            outs.add(p, rec)
          end
        end
      end
      for _, x in ipairs(odd) do
        if x.found or x.rec[err] then
          x.rec[at] = x.found and 1 or none
          others.add(x.rec)
        end
      end
      lefts.close()
      return outs.merged(others.rows())
    end
    return { add = add, rows = rows }
  end
  return semi
end

---The rows that each gives for which where is true, by a function that gives them to take, one at a
---time until it says that it has enough.
---@param semis table[] the INs of where
---@param where fun(row: table): any
---@param width integer the rows' columns
---@param mem fun(): table? the statement's account
---@param each fun(take: fun(row: table): boolean?)
---@return fun(take: fun(row: table): boolean?)
function M.filter(semis, where, width, mem, each)
  local err, seq = width + 1, width + #semis + 2
  -- semis[k]'s answer is at err + k
  local function late()
    local some = {}
    for k, semi in ipairs(semis) do
      if semi.late then
        some[#some + 1] = k
      end
    end
    return some
  end
  local function stage(k)
    return semis[k].stage(mem(), seq, err, err + k, seq)
  end
  return function(take)
    local first, first_k, count = nil, nil, 0
    local own = {} -- a record to add (it is not kept)
    for _, semi in ipairs(semis) do
      semi.on = true
    end
    local memory = false -- every IN has its values in memory
    local function in_memory()
      for _, semi in ipairs(semis) do
        if not semi.known or semi.late then
          return false
        end
      end
      return true
    end
    each(function(row)
      if memory then
        if truth(where(row)) == true then
          return take(row)
        end
        return
      end
      local ok, v = pcall(where, row)
      memory = in_memory()
      if ok and truth(v) ~= true then
        return
      end
      if not first then
        first_k = late()[1]
        if not first_k then
          if not ok then
            error(v, 0)
          end
          return take(row)
        end
        first = stage(first_k)
      end
      count = count + 1
      for i = 1, width do
        own[i] = row[i]
      end
      for i = err + 1, seq - 1 do
        own[i] = nil
      end
      own[err], own[seq] = not ok, count
      first.add(own)
    end)
    if first then
      local rows = first.rows()
      for _, k in ipairs(late()) do
        if k ~= first_k then
          local s = stage(k)
          for rec in rows do
            s.add(rec)
          end
          rows = s.rows()
        end
      end
      for rec in rows do
        local good = true
        if rec[err] then
          for k, semi in ipairs(semis) do
            semi.answer = semi.late and rec[err + k] or 1
          end
        end
        local again = rec[err]
        for i = err, seq do
          rec[i] = nil
        end
        if again then
          good = truth(where(rec)) == true
        end
        if good and take(rec) then
          break
        end
      end
    end
    for _, semi in ipairs(semis) do
      semi.release()
      semi.on = false
    end
  end
end

return M
