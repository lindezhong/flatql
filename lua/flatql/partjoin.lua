-- A join's step whose table has no room in work_mem (ARCHITECTURE.md#temporary-files): both sides
-- go to a temporary file in parts, by a hash of the key, and one part of the table at a time is
-- held and looked up, as PostgreSQL's hash join in batches (nodeHashjoin.c). It gives rows in any
-- order; here each carries its place, and the parts' rows are merged by it, so that the join's
-- order is the one it has in memory: the rows before, and for each the table's in their order.
local spill = require("flatql.spill")
local T = require("flatql.types")
local NULL = T.NULL

local M = {}

local byte, floor, huge = string.byte, math.floor, math.huge

-- The most parts, and the most bytes of a text's start and of its end that its hash reads.
local PARTS, BYTES = 64, 24
local PRIME = 2147483647

local function hash_bytes(h, s, from, to)
  for i = from, to do
    h = (h * 31 + byte(s, i)) % PRIME
  end
  return h
end

---The part, 1 to parts, of a key as a table has it (types.key, types.tuple_key).
---@param key any
---@param parts integer
---@return integer
function M.part_of(key, parts)
  local h
  if type(key) == "string" then
    local n = #key
    h = hash_bytes(n, key, 1, math.min(n, BYTES))
    h = hash_bytes(h, key, math.max(BYTES + 1, n - BYTES + 1), n)
  elseif type(key) ~= "number" or key ~= key or key == huge or key == -huge then
    return 1
  else
    h = key % PRIME
  end
  -- (mixed, by two generators of random numbers: keys that are all multiples of parts are not in
  -- one; the products are exact)
  return floor(floor(h * 16807 % PRIME) * 48271 % PRIME) % parts + 1
end

---How many parts for a table that takes so many bytes.
---@param bytes number
---@param mem table
---@return integer
function M.parts_for(bytes, mem)
  return math.max(2, math.min(PARTS, math.ceil(bytes / (mem.limit / 2))))
end

-- By a row's place: the row before's, then the table's.
local function by_place(a, b)
  return a[1] - b[1]
end
local function by_places(a, b)
  local c = a[1] - b[1]
  return c ~= 0 and c or a[2] - b[2]
end

---@class flatql.PartJoin what the step of a join (join.lua) gives:
---@field mem table the statement's account
---@field parts integer
---@field scratch table the row being joined
---@field before integer[] the places in it of the columns of the tables before
---@field cids integer[] the table's columns that are used
---@field off integer where the table's columns are in scratch
---@field key_of fun(row: table, side: string): any
---@field odd fun(): boolean whether the last key_of's key may equal one with another hash
---@field same fun(l: table, r: table): boolean the keys compared as values
---@field passes fun(): boolean the rest of the ON condition, of scratch
---@field left boolean? a LEFT or FULL JOIN
---@field right boolean? a RIGHT or FULL JOIN
---@field width integer
---@field emit fun() a joined row, in scratch
---@field stopped fun(): boolean

---@param o flatql.PartJoin
---@return { table_row: fun(ri: integer, row: table), row: fun(), finish: fun() }
function M.new(o)
  local scratch, before, cids, off = o.scratch, o.before, o.cids, o.off
  local nb, nc, parts, mem = #before, #cids, o.parts, o.mem
  local rights = spill.parts(mem, parts, nc + 1, by_place)
  local lefts = spill.parts(mem, parts, nb + 1, by_place)
  local outs = spill.parts(mem, parts, nb + nc + 2, by_places)
  local alone = o.right and spill.parts(mem, parts, nc + 1, by_place) or nil
  local odd = {} -- the rows before whose key is compared with every one
  local nleft = 0
  local own = {} -- a record to write (the parts do not keep it)

  -- The row before of rec (from its value at + 1 on) in scratch.
  local function put_before(rec, at)
    for i = 1, nb do
      scratch[before[i]] = rec[at + i]
    end
  end
  -- The joined row in scratch, as a record of both places, in the table out. No row of the table:
  -- NULLs.
  local function record(out, seq, ri)
    out[1], out[2] = seq, ri
    for i = 1, nb do
      out[2 + i] = scratch[before[i]]
    end
    for i = 1, nc do
      out[2 + nb + i] = scratch[off + cids[i]]
    end
    return out
  end
  local function no_match(out, seq)
    for i = 1, nc do
      scratch[off + cids[i]] = NULL
    end
    return record(out, seq, 0)
  end

  -- The rows of a part of the table, as arrays, and the places by key.
  local function held(p)
    local places, cols, buckets, n = {}, {}, {}, 0
    for i = 1, nc do
      cols[i] = {}
    end
    local row = {}
    for rec in rights.rows(p) do
      n = n + 1
      places[n] = rec[1]
      for i = 1, nc do
        cols[i][n] = rec[i + 1]
        row[cids[i]] = rec[i + 1]
      end
      local k = o.key_of(row, "r")
      if k then -- (NULL equals none)
        local b = buckets[k]
        if not b then
          buckets[k] = n
        elseif type(b) == "number" then
          buckets[k] = { b, n }
        else
          b[#b + 1] = n
        end
      end
    end
    return places, cols, buckets, n
  end

  -- The rows before with an odd key, beside every row of the table; which of its rows they met.
  local function odd_rows()
    local met, found = {}, {}
    if #odd == 0 then
      return nil, met
    end
    local sorter = spill.sorter(mem, nb + nc + 2, by_places)
    local row = {}
    for p = 1, parts do
      for rec in rights.rows(p) do
        for i = 1, nc do
          row[cids[i]] = rec[i + 1]
        end
        for i, l in ipairs(odd) do
          put_before(l, 1)
          if o.same(scratch, row) then
            for c = 1, nc do
              scratch[off + cids[c]] = rec[c + 1]
            end
            if o.passes() then
              met[rec[1]], found[i] = true, true
              sorter.add(record({}, l[1], rec[1]))
            end
          end
        end
      end
    end
    for i, l in ipairs(odd) do
      if o.left and not found[i] then
        put_before(l, 1)
        sorter.add(no_match({}, l[1]))
      end
    end
    return sorter.rows(), met
  end

  local function join_part(p, met)
    local places, cols, buckets, n = held(p)
    local matched, out = {}, {}
    for rec in lefts.rows(p) do
      put_before(rec, 1)
      local k = o.key_of(scratch, "l")
      local cands = k and buckets[k]
      local one = type(cands) == "number"
      local found = false
      for c = 1, one and 1 or cands and #cands or 0 do
        local at = one and cands or cands[c]
        for i = 1, nc do
          scratch[off + cids[i]] = cols[i][at]
        end
        if o.passes() then
          found, matched[at] = true, true
          outs.add(p, record(out, rec[1], places[at]))
        end
      end
      if o.left and not found then
        outs.add(p, no_match(out, rec[1]))
      end
    end
    if alone then
      for at = 1, n do
        if not matched[at] and not met[places[at]] then
          out[1] = places[at]
          for i = 1, nc do
            out[i + 1] = cols[i][at]
          end
          alone.add(p, out)
        end
      end
    end
  end

  return {
    table_row = function(ri, row)
      own[1] = ri
      for i = 1, nc do
        own[i + 1] = row[cids[i]]
      end
      local k = o.key_of(row, "r")
      if k then
        rights.add(M.part_of(k, parts), own)
      elseif alone then
        rights.add(1, own)
      end
    end,
    -- The row before in scratch: kept until finish.
    row = function()
      local k = o.key_of(scratch, "l")
      if not k and not o.left then
        return
      end
      nleft = nleft + 1
      own[1] = nleft
      for i = 1, nb do
        own[i + 1] = scratch[before[i]]
      end
      if k and o.odd() then
        odd[#odd + 1], own = own, {}
      else
        lefts.add(k and M.part_of(k, parts) or 1, own)
      end
    end,
    finish = function()
      local extra, met = odd_rows()
      for p = 1, parts do
        join_part(p, met)
      end
      rights.close()
      lefts.close()
      for rec in outs.merged(extra) do
        put_before(rec, 2)
        for i = 1, nc do
          scratch[off + cids[i]] = rec[2 + nb + i]
        end
        o.emit()
        if o.stopped() then
          return
        end
      end
      outs.close()
      if alone then
        for rec in alone.merged() do
          -- The tables before are NULL (those after are filled in later).
          for i = 1, o.width do
            scratch[i] = NULL
          end
          for i = 1, nc do
            scratch[off + cids[i]] = rec[i + 1]
          end
          o.emit()
          if o.stopped() then
            return
          end
        end
        alone.close()
      end
    end,
  }
end

return M
