-- Rows in temporary files, for what a statement has to keep and work_mem does not allow it to
-- (ARCHITECTURE.md#temporary-files): a sorter, whose sorted runs are merged 16 at a time as
-- SQLite's (vdbesort.c), and a list read back in its order (a large result).
--
-- A file is written in chunks of whole rows, each value a letter of its kind and its text; the
-- places of the chunks stay in memory. A row with a value of another kind (an array, a row, XML)
-- cannot be written: what has one stays in memory, as everything did before 0.14.0.
local E = require("flatql.error")
local T = require("flatql.types")
local sort = require("flatql.sort")
local NULL = T.NULL

local M = { sort = sort.sort }

local byte, sub, find, format = string.byte, string.sub, string.find, string.format
local concat, floor, huge = table.concat, math.floor, math.huge
local mtype = rawget(math, "type") ---@type (fun(x: number): string)?

-- The bytes of a chunk, about, and the runs merged at a time (SORTER_MAX_MERGE_COUNT).
local CHUNK = 65536
local WAYS = 16

-- Values as text --------------------------------------------------------------------------

-- The boxed values by their letters. An array, a row and XML hold more than their fields.
local MTS = {
  r = T.REAL_MT,
  b = T.BLOB_MT,
  j = T.JSON_MT,
  m = T.DECIMAL_MT,
  x = T.DECFLOAT_MT,
  d = T.DATETIME_MT,
}
local LETTER = {}
for letter, mt in pairs(MTS) do
  LETTER[mt] = letter
end

-- A number's text: i and its digits when it is an integer, else f and what gives it back.
local function number_text(v)
  local whole
  if mtype then
    whole = mtype(v) == "integer"
  else
    whole = v == floor(v) and v <= 2 ^ 53 and v >= -2 ^ 53 and (v ~= 0 or 1 / v > 0)
  end
  if whole then
    return format("i%d;", v)
  elseif v ~= v then
    return "fnan;"
  elseif v == huge or v == -huge then
    return v > 0 and "finf;" or "f-inf;"
  end
  local s = format("%.17g", v)
  -- (with a point: "-0" would be read as the integer 0)
  return "f" .. (find(s, "[.e]") and s or s .. ".0") .. ";"
end

-- The parts of a value's text into out after k: the new k, or nil when it cannot be written.
-- inside: a field of a boxed value, which may be a plain table (a long decimal's digits).
local function put(out, k, v, inside)
  local t = type(v)
  if v == nil then -- (a column of a streamed table that the query does not read)
    out[k + 1] = "u"
    return k + 1
  elseif t == "number" then
    out[k + 1] = number_text(v)
    return k + 1
  elseif t == "string" then
    out[k + 1] = format("s%d;", #v)
    out[k + 2] = v
    return k + 2
  elseif t == "boolean" then
    out[k + 1] = v and "y" or "z"
    return k + 1
  elseif v == NULL then
    out[k + 1] = "n"
    return k + 1
  elseif t ~= "table" then
    return nil
  end
  local mt = getmetatable(v)
  local letter = mt == nil and inside and "t" or LETTER[mt]
  if not letter then
    return nil
  end
  local at, n = k + 1, 0
  k = at
  for key, x in pairs(v) do
    if not (letter == "j" and key == "tree") then -- (made of the text again)
      n = n + 1
      k = put(out, k, key)
      k = k and put(out, k, x, true)
      if not k then
        return nil
      end
    end
  end
  out[at] = format("%s%d;", letter, n)
  return k
end

-- The digits at i up to the ; after them: their number, and the index after it.
local function count_at(s, i)
  local n, c = 0, byte(s, i)
  while c ~= 59 do
    n = n * 10 + c - 48
    i = i + 1
    c = byte(s, i)
  end
  return n, i + 1
end

local FLOATS = { ["nan"] = 0 / 0, ["inf"] = huge, ["-inf"] = -huge }

-- The value at i, and the index after it.
local function get(s, i)
  local c = byte(s, i)
  if c == 105 then -- i
    local e = i + 1
    local d = byte(s, e)
    if d == 45 or e + 15 <= #s and byte(s, e + 15) >= 48 and byte(s, e + 15) <= 57 then
      e = find(s, ";", e, true) --[[@as integer]]
      return tonumber(sub(s, i + 1, e - 1)), e + 1
    end
    return count_at(s, e)
  elseif c == 115 then -- s
    local n, from = count_at(s, i + 1)
    return sub(s, from, from + n - 1), from + n
  elseif c == 110 then -- n
    return NULL, i + 1
  elseif c == 117 then -- u
    return nil, i + 1
  elseif c == 102 then -- f
    local e = find(s, ";", i, true)
    local x = sub(s, i + 1, e - 1)
    return FLOATS[x] or tonumber(x), e + 1
  elseif c == 121 or c == 122 then -- y, z
    return c == 121, i + 1
  end
  local v = {}
  local n
  n, i = count_at(s, i + 1)
  for _ = 1, n do
    local key, x ---@type any, any
    key, i = get(s, i)
    x, i = get(s, i)
    v[key] = x ---@diagnostic disable-line: need-check-nil
  end
  local mt = MTS[string.char(c)]
  return mt and setmetatable(v, mt) or v, i
end
M.put, M.get = put, get -- (for spec/spill_spec.lua)

-- Memory ----------------------------------------------------------------------------------

---What a row takes in memory, about: its table, and its texts and boxed values.
---@param row table
---@param n integer
---@return number
function M.size(row, n)
  local size = 64 + 16 * n
  for i = 1, n do
    local v = row[i]
    local t = type(v)
    if t == "string" then
      size = size + 24 + #v
    elseif t == "table" and v ~= NULL then
      local s = rawget(v, "s")
      size = size + 120 + (type(s) == "string" and #s or 0)
    end
  end
  return size
end
local size_of = M.size

---What the statement being run keeps, against work_mem: { limit = bytes, used, fs }, made when
---first asked for (executor M.run begins each without one); nil without a limit.
---@param session table
---@return table?
function M.account(session)
  local mem = session.mem
  if mem == nil then
    local limit = session.dbs.work_mem
    mem = limit and limit > 0 and { limit = limit, used = 0, dbs = session.dbs } or false
    session.mem = mem
  end
  return mem or nil
end

-- Files -----------------------------------------------------------------------------------

-- A temporary file: { file (fs.tempfile), size }, or nil when none can be made. It is closed when
-- the statement ends (close), a result's when its last row is read (M.list).
local function open_file(mem)
  if mem.none then
    return nil
  end
  local dbs = mem.dbs
  local fs = dbs.fs or dbs.attach_opts and dbs.attach_opts.fs
  if type(fs) == "function" then
    fs = fs() -- (a :memory: handle's, opened when first needed)
  end
  local file = fs and fs.tempfile and fs.tempfile()
  if not file then
    mem.none = true -- (what there is stays in memory)
    return nil
  end
  local f = { file = file, size = 0, formats = {} }
  mem.files = mem.files or {}
  mem.files[f] = true
  return f
end

---Closes the files of a statement that ended or failed.
---@param mem table
function M.close(mem)
  for f in pairs(mem.files or {}) do
    f.file.close()
  end
  mem.files = nil
end

---Whether a temporary file can be made.
---@param mem table
---@return boolean
function M.available(mem)
  if not mem.none and not mem.available then
    local f = open_file(mem)
    if f then
      mem.available = true
      f.file.close()
      mem.files[f] = nil
    end
  end
  return not mem.none
end

local function check(ok, err)
  if not ok then
    E.raise("IOERR", "temporary file: %s", tostring(err or "cannot be read"))
  end
  return ok
end

-- LuaJIT's string buffers (2.1): a number's digits without a string of them for each.
local has_buffer, buffer = pcall(require, "string.buffer")
has_buffer = has_buffer and not mtype

-- string.pack (Lua 5.3 and later) takes a row of numbers and texts in one call: a P, the number of
-- its format in the file's list, the values.
local pack, unpacked = rawget(string, "pack"), rawget(string, "unpack")
local unpack = rawget(_G, "unpack") or rawget(table, "unpack")
local PACKED = { integer = "j", float = "n", string = "s4" }

-- What packs rows of n values, or nil for one that has others. formats: the file's list.
local function packer(n, formats)
  local kinds, head, fmt = {}, nil, nil -- the last row's
  local by = {}
  return function(row)
    local same = head ~= nil
    for i = 1, n do
      local v = row[i]
      local kind = type(v)
      if kind == "number" then
        kind = assert(mtype)(v)
      end
      if kinds[i] ~= kind then
        if not PACKED[kind] then
          head = nil -- (kinds is of two rows)
          return nil
        end
        kinds[i], same = kind, false
      end
    end
    if not same then
      local parts = {}
      for i = 1, n do
        parts[i] = PACKED[kinds[i]]
      end
      fmt = "<" .. concat(parts)
      if not by[fmt] then
        if #formats >= 255 then
          head = nil
          return nil
        end
        formats[#formats + 1] = fmt
        by[fmt] = "P" .. string.char(#formats)
      end
      head = by[fmt]
    end
    return head .. pack(fmt, unpack(row, 1, n))
  end
end

-- What gathers a chunk: add(row) (false when a value cannot be written: nothing of the row is
-- then), size() in bytes and take(), its text, which empties it.
local function gathered(n, formats)
  local out, k, bytes = {}, 0, 0
  local packs = pack and n > 0 and n < 200 and packer(n, formats)
  return {
    add = function(row)
      local s = packs and packs(row)
      if s then
        k = k + 1
        out[k], bytes = s, bytes + #s
        return true
      end
      local at = k
      for i = 1, n do
        local after = put(out, at, row[i])
        if not after then
          return false
        end
        at = after
      end
      for i = k + 1, at do
        bytes = bytes + #out[i]
      end
      k = at
      return true
    end,
    size = function()
      return bytes
    end,
    take = function()
      local s = concat(out, "", 1, k)
      k, bytes = 0, 0
      return s
    end,
  }
end

local function buffered(n)
  local buf = buffer.new()
  return {
    add = function(row)
      local boxed -- the texts of the values that are tables, first: one may not have any
      for i = 1, n do
        local v = row[i]
        if type(v) == "table" and v ~= NULL then
          local out = {}
          if not put(out, 0, v) then
            return false
          end
          boxed = boxed or {}
          boxed[i] = concat(out)
        end
      end
      for i = 1, n do
        local v = row[i]
        local t = type(v)
        if t == "number" then
          if v == floor(v) and v < 1e14 and v > -1e14 and v ~= 0 then
            buf:put("i", v, ";")
          else
            buf:put(number_text(v))
          end
        elseif t == "string" then
          buf:put("s", #v, ";", v)
        elseif t == "boolean" then
          buf:put(v and "y" or "z")
        elseif v == nil then
          buf:put("u")
        else
          buf:put(boxed and boxed[i] or "n")
        end
      end
      return true
    end,
    size = function()
      return #buf
    end,
    take = function()
      return buf:get()
    end,
  }
end

-- A writer of rows of n values into f: add(row) (false when it cannot be written: nothing of the
-- row is then), and done(), which gives the places of its chunks (of so many bytes, about).
local function writer(f, n, size)
  size = size or CHUNK
  local chunks, some = {}, (has_buffer and buffered or gathered)(n, f.formats)
  local function flush()
    local s = some.take()
    if #s > 0 then
      check(f.file.append(s))
      chunks[#chunks + 1] = { f.size, #s }
      f.size = f.size + #s
    end
  end
  return {
    add = function(row)
      if not some.add(row) then
        return false
      end
      if some.size() >= size then
        flush()
      end
      return true
    end,
    done = function()
      flush()
      return chunks
    end,
  }
end

-- The rows of n values in the chunks, one at a time; one: all in that table.
local function reader(f, chunks, n, one)
  local c, s, i = 0, "", 1
  return function()
    if i > #s then
      c = c + 1
      local at = chunks[c]
      if not at then
        s, i = "", 1
        return nil
      end
      s = check(f.file.read(at[1], at[2]))
      if #s ~= at[2] then
        check(nil, "it is shorter than what was written")
      end
      i = 1
    end
    if pack and byte(s, i) == 80 then -- P
      local packed = { unpacked(f.formats[byte(s, i + 1)], s, i + 2) }
      i, packed[n + 1] = packed[n + 1], nil
      return packed
    end
    local row = one or {}
    for j = 1, n do
      row[j], i = get(s, i)
    end
    return row
  end
end

-- Sorting -----------------------------------------------------------------------------------

-- The rows of sorted runs (what gives each one's) in one order, one at a time; of equal ones the
-- earlier run's first. A heap of the runs by their next rows.
local function merged(readers, cmp)
  local heap, size = {}, 0
  local function less(a, b)
    local c = cmp(a.row, b.row)
    return c < 0 or c == 0 and a.run < b.run
  end
  local function down(i)
    local x = heap[i]
    while true do
      local j = 2 * i
      if j < size and less(heap[j + 1], heap[j]) then
        j = j + 1
      end
      if j > size or not less(heap[j], x) then
        break
      end
      heap[i] = heap[j]
      i = j
    end
    heap[i] = x
  end
  for r, read in ipairs(readers) do
    local row = read()
    if row then
      size = size + 1
      heap[size] = { row = row, run = r, read = read }
    end
  end
  for i = floor(size / 2), 1, -1 do
    down(i)
  end
  return function()
    local top = heap[1]
    if not top then
      return nil
    end
    local row = top.row
    top.row = top.read()
    if not top.row then
      heap[1], heap[size] = heap[size], nil
      size = size - 1
    end
    if size > 0 then
      down(1)
    end
    return row
  end
end

-- The rows of a list, which lets go of them.
local function taken(list)
  local i = 0
  return function()
    i = i + 1
    local row = list[i]
    list[i] = nil
    return row
  end
end

---A sorter of rows of n values: add(row); rows(), then, gives them one at a time in order, equal
---ones as they came. best: only so many of them are wanted; those not before the last of them are
---dropped, and the others sorted in when there are as many again (select.c pushOntoSorter).
---@param mem table? the statement's account (account); nil: all is kept in memory
---@param n integer
---@param cmp fun(a: table, b: table): number
---@param best integer?
---@return { add: fun(row: table), rows: (fun(): fun(): table?), ready: function }
function M.sorter(mem, n, cmp, best)
  local list, m, kept = {}, 0, 0
  local f, runs = nil, {}
  local room = best and math.max(2 * best, best + 100)
  local bound -- the last of the best rows
  -- What is in memory as a run of the file; it stays when it cannot be written.
  local function spill()
    local account = mem ---@cast account table
    f = f or open_file(account)
    if not f then
      mem = nil
      return
    end
    sort.sort(list, cmp)
    local w = writer(f, n)
    for i = 1, m do
      if not w.add(list[i]) then
        w.done()
        mem = nil
        return
      end
    end
    runs[#runs + 1] = w.done()
    account.used = account.used - kept
    list, m, kept = {}, 0, 0
  end
  return {
    add = function(row)
      if best == 0 or bound and cmp(row, bound) >= 0 then
        return
      end
      m = m + 1
      list[m] = row
      if mem then
        local size = size_of(row, n)
        kept, mem.used = kept + size, mem.used + size
        if mem.used > mem.limit and kept * 8 >= mem.limit then
          return spill()
        end
      end
      if best and m == room then
        sort.sort(list, cmp)
        for i = m, best + 1, -1 do
          if mem then
            local size = size_of(list[i], n)
            kept, mem.used = kept - size, mem.used - size
          end
          list[i] = nil
        end
        m, bound = best, list[best]
      end
    end,
    -- Whether rows can go to a file: there is one, and it takes this one's first n values.
    ready = function(row, k)
      f = f or mem and open_file(mem)
      if not f then
        return false
      end
      local out, at = {}, 0
      for i = 1, k do
        local after = put(out, at, row[i])
        if not after then
          return false
        end
        at = after
      end
      return true
    end,
    rows = function()
      if #runs > 0 and m > 0 and mem then
        spill()
      end
      sort.sort(list, cmp)
      if mem then
        mem.used = mem.used - kept
      end
      if #runs == 0 then
        return taken(list)
      end
      local function readers(from, to)
        local some = {}
        for i = from, math.min(to, #runs) do
          some[#some + 1] = reader(f, runs[i], n)
        end
        return some
      end
      while #runs > WAYS do
        -- (neighbours together: equal rows stay in the order they came)
        local more = {}
        for i = 1, #runs, WAYS do
          local w = writer(f, n)
          for row in merged(readers(i, i + WAYS - 1), cmp) do
            w.add(row)
          end
          more[#more + 1] = w.done()
        end
        runs = more
      end
      local all = readers(1, #runs)
      all[#all + 1] = taken(list) -- (what could not be written)
      return merged(all, cmp)
    end,
  }
end

---Rows of n values in so many parts of one file: add(p, row), which does not keep row; then rows(p)
---gives a part's in the order they came, which must be cmp's (each may be the table of the one
---before), merged(more) those of all parts (and of the iterator more) in cmp's order. close() lets
---go of the file.
---@param mem table
---@param parts integer
---@param n integer
---@param cmp fun(a: table, b: table): number
---@return table
function M.parts(mem, parts, n, cmp)
  local f = open_file(mem)
  local writers, chunks, kept = {}, {}, {}
  local function rows(p, one)
    if writers[p] then
      chunks[p], writers[p] = writers[p].done(), nil
    end
    local read = f and chunks[p] and reader(f, chunks[p], n, not kept[p] and one or nil)
    if kept[p] then -- (what could not be written)
      return read and merged({ read, taken(kept[p]) }, cmp) or taken(kept[p])
    end
    return read or taken({})
  end
  return {
    add = function(p, row)
      if f then
        -- (smaller chunks the more there are: each part's is in memory)
        writers[p] = writers[p] or writer(f, n, math.max(2048, CHUNK * 4 / parts))
        if writers[p].add(row) then
          return
        end
      end
      local copy = {}
      for i = 1, n do
        copy[i] = row[i]
      end
      kept[p] = kept[p] or {}
      kept[p][#kept[p] + 1] = copy
    end,
    rows = function(p)
      return rows(p, {})
    end,
    merged = function(more)
      local all = {}
      for p = 1, parts do
        all[p] = rows(p)
      end
      all[#all + 1] = more
      return merged(all, cmp)
    end,
    close = function()
      if f then
        f.file.close()
        mem.files[f] = nil
        f = nil
      end
    end,
  }
end

---A list of rows of n values, in the order they come: add(row); done(), then, gives the list, or
---nil and what gives its rows one at a time from a file, once.
---@param mem table?
---@param n integer
---@return { add: fun(row: table), done: fun(): table[]?, (fun(): table?)? }
function M.list(mem, n)
  local account = mem ---@cast account table
  local list, m, kept = {}, 0, 0
  local f, w
  return {
    add = function(row)
      if w and mem and w.add(row) then
        return
      elseif w then
        mem = nil -- (from here on in memory)
      end
      m = m + 1
      list[m] = row
      if mem then
        local size = size_of(row, n)
        kept, mem.used = kept + size, mem.used + size
        if mem.used > mem.limit and kept * 8 >= mem.limit then
          mem.used, kept = mem.used - kept, 0
          f = open_file(mem)
          if not f then
            mem = nil
            return
          end
          w = writer(f, n)
          local i = 1
          while i <= m and w.add(list[i]) do
            i = i + 1
          end
          if i <= m then
            mem = nil
          end
          local rest = {}
          for j = i, m do
            rest[#rest + 1] = list[j]
          end
          list, m = rest, #rest
        end
      end
    end,
    done = function()
      if not w then
        return list
      end
      local read, rest = reader(f, w.done(), n), taken(list)
      account.files[f] = nil -- (it outlives the statement)
      return nil,
        function()
          local row = f and read()
          if row then
            return row
          elseif f then
            f.file.close()
            f = nil
          end
          return rest()
        end
    end,
  }
end

return M
