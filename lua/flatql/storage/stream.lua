-- Large files read as a stream (design 14.7): a table's records given one at a time, its file
-- read in blocks, so that a query keeps only what it needs of them.
--
-- A block is cut where a record ends and given to the format's own decode as a small file: the
-- text before the records, some records, the text that closes them. What is accepted is so what
-- decode accepts, and a block cut at a wrong place (a line inside a text that looks like a
-- record's start) is no valid file: its text or its brackets are left open.
--
-- Before its rows are given the first time, a file is read once from end to end (survey): the
-- types of an undeclared table's columns, every value against its type, the keys of the UNIQUE
-- constraints, the number of rows. When anything is not as it should be, or is more than a stream
-- does, there is no stream: the table is loaded whole, as a small one, which raises what there is
-- to raise. So a stream's rows can fail only because the file was changed in place meanwhile.
local M = {}

local E = require("flatql.error")
local T = require("flatql.types")
local storage = require("flatql.storage")

local NULL = T.NULL

local byte, find, sub, match = string.byte, string.find, string.sub, string.match

---The bytes read at a time (a field, for the tests).
M.BLOCK = 256 * 1024

-- Where records end ----------------------------------------------------------------------
--
-- Of each format, from the text of a file's first block: its parts { head, close, extra, cut };
-- nil when it is not in a form that is streamed. head goes before each block but the first,
-- close after each but the last; extra: close has a record of its own, to be taken away; cut(text)
-- is the length of the whole records at the text's start, nil when there is none.

local FORMS = {}

-- A line break outside quotes: after an even number of them.
local function csv_cut(text)
  local at = #text
  while at > 0 and byte(text, at) ~= 10 do
    at = at - 1
  end
  if at > 0 and not find(text, '"', 1, true) then
    return at
  end
  while at and at > 0 do
    local _, quotes = sub(text, 1, at):gsub('"', "")
    if quotes % 2 == 0 then
      return at
    end
    -- The last quote opens a field that is not whole: before its line.
    local open = match(sub(text, 1, at), '.*()"')
    at = match(sub(text, 1, open), ".*()\n")
  end
  return nil
end

function FORMS.csv(text)
  local at = find(text, "\n", 1, true)
  local head = at and sub(text, 1, at)
  if not head or find(head, '"', 1, true) then
    return nil -- (a name in quotes may have line breaks)
  end
  return { head = head, close = "", cut = csv_cut }
end

-- A line that starts with the first record's dash, at its column.
local function dashes(text, from)
  local dash = match(text, "^( *)%- ", from)
  local pattern = dash and ".*\n()" .. dash .. "%- "
  return pattern and function(s)
    local at = match(s, pattern)
    return at and at - 1
  end
end

function FORMS.yaml(text)
  local i, rows = 1, nil
  if sub(text, 1, 3) == "\239\187\191" then
    i = 4
  end
  while true do -- (the first line that is not blank or a comment, or that starts the rows)
    local nl = find(text, "\n", i, true)
    if not nl then
      return nil
    end
    local line = sub(text, i, nl)
    if find(line, "^ *%- ") then
      local cut = dashes(text, i)
      return {
        head = rows and sub(text, 1, i - 1) or "",
        first = i - 1, -- where the first record starts
        close = "",
        cut = cut,
      }
    elseif find(line, "^rows:[ \t]*\r?\n$") then
      rows = true
    elseif rows and not find(line, "^[ \t]*\r?\n$") and not find(line, "^[ \t]*#") then
      return nil
    end
    i = nl + 1
  end
end
FORMS.yml = FORMS.yaml

-- `},` at a line's end before a line that starts with `{` at the same column as the others. The
-- comma stays, and an empty record after it: so a comma in a comment is not taken for one.
function FORMS.json(text)
  local at = match(text, "^[ \t\r\n]*%[[ \t\r\n]*(){")
  local close = "{}]"
  if not at and find(text, "^[ \t\r\n]*{") then
    at = match(text, '[\n,{][ \t]*"rows"[ \t]*:[ \t\r\n]*%[[ \t\r\n]*(){')
    close = "{}]}"
  end
  local indent = at and match(text, "}[ \t]*,[ \t]*\r?\n([ \t]*){", at)
  if not indent then
    return nil
  end
  local pattern = ".*}[ \t]*,[ \t]*\r?\n" .. indent .. "(){"
  return {
    head = sub(text, 1, at - 1),
    close = close,
    extra = true,
    cut = function(s)
      local to = match(s, pattern)
      return to and to - 1
    end,
  }
end
FORMS.jsonc = FORMS.json

---Whether a format's files can be streamed.
---@param fmt table
---@return boolean
function M.can(fmt)
  return fmt.level == "cst" and FORMS[fmt.name] ~= nil
end

-- A stream ------------------------------------------------------------------------------

local Stream = {}
Stream.__index = Stream

---Open a table's file as a stream; nil when it has to be loaded whole.
---@param o table { file: gives the open file, stamp: gives what tells that it changed, fmt, opts:
---storage.load's, indexes: gives a definition's indexes, not filled }
---@return table? stream
function M.open(o)
  local self = setmetatable({
    file = o.file,
    stamp = o.stamp,
    at_open = o.stamp(),
    fmt = o.fmt,
    opts = o.opts,
  }, Stream)
  local ok, res = pcall(T.in_utc, self.survey, self, o.indexes)
  if ok then
    return res and self or nil
  elseif E.is(res) and (res.code == "BUSY_SNAPSHOT" or res.code == "IOERR") then
    error(res, 0)
  end
  return nil -- (loaded whole: it says what is wrong, and where)
end

-- The bytes from a place on. Raises when the file is no longer what was opened: who writes a new
-- file in its place (as a commit does) leaves this one as it is.
function Stream:read(from, n)
  local file = self.file()
  local ok, err = file:seek("set", from)
  local text
  if ok then
    text, err = file:read(n or "*a")
  end
  if ok and not text and n then
    text, err = "", nil -- the end
  end
  if not text or err then
    E.raise("IOERR", "%s: %s", self.opts.file, tostring(err))
  end
  if self.stamp() ~= self.at_open then
    E.raise("BUSY_SNAPSHOT", "%s was changed while it was read", self.opts.file)
  end
  return text --[[@as string]]
end

---All of the file's text.
---@return string
function Stream:text()
  return self:read(0)
end

-- The decoded blocks: an iterator of what decode gives of each. wanted: the columns to give, of a
-- file that was read once (codec/json.lua decode).
function Stream:blocks(wanted)
  local at, rest, form, first, done = 0, "", self.form, true, false
  local ctx = storage.decoding(self.fmt, self.opts)
  ctx.checked, ctx.wanted = wanted ~= nil, wanted
  return function()
    if done then
      return nil
    end
    local size, cut = M.BLOCK, nil
    while not cut do
      local more = self:read(at, size)
      at, rest = at + #more, rest .. more
      done = #more < size
      form = form or FORMS[self.fmt.name](rest)
      self.form = form
      if done then
        if not form and at > M.BLOCK then
          error("not streamed", 0) -- (its records cannot be told apart without reading all)
        end
        break
      end
      cut = form and form.cut(rest)
      if cut and first and cut <= (form.first or #form.head) then
        cut = nil
      end
      size = #rest -- (a record larger than what was read: twice as much)
    end
    if not form and not done then
      error("not streamed", 0)
    end
    local text = done and rest or sub(rest, 1, cut)
    if not first then
      if done and not find(text, "[^\r\n]") then
        return nil -- (nothing after the last record)
      end
      text = form.head .. text
    end
    if not done then
      text, rest = text .. form.close, sub(rest, cut + 1)
    end
    first = false
    local t = self.fmt.decode(text, ctx)
    if not done and form.extra then
      local last = table.remove(t.rows)
      if not last or next(last) ~= nil then
        error("not streamed", 0) -- (it is another array's)
      end
    end
    return t
  end
end

-- What tells whether a UNIQUE index has a key twice: seen(row).
local function keys_of(ix)
  local index = require("flatql.index")
  local seen = {}
  local cid = #ix.cols == 1 and not ix.where and not ix.get and ix.cols[1]
  local keyfn = ix.keyfns[1]
  return function(row)
    local key
    local v = cid and row[cid]
    if cid and v ~= NULL and v == v then
      -- (as the hash of a join: a number is its own key)
      key = T.key(keyfn and type(v) == "string" and keyfn(v) or v)
      key = key == key and key or nil
    end
    key = key or index.key(ix, row)
    if key ~= nil and seen[key] then
      return true
    elseif key ~= nil then
      seen[key] = true
    end
    return false
  end
end

-- Read all of it once (the header above): sets def, count and shape (its indexes, not filled: what
-- a query could use if the table were loaded); false when it is not streamed.
function Stream:survey(indexes)
  local fmt, opts = self.fmt, self.opts
  local def, columns, known, infer = opts.def, {}, {}, {}
  local checks, convert = {}, nil
  local members -- how many other members the object around the rows has
  local n = 0
  self.shape = {}
  local function fail()
    error("not streamed", 0)
  end
  local function ready()
    if def.has_generated or def.sysperiod or def.of_type or def.under then
      return false
    end
    self.shape = indexes(def)
    for _, ix in ipairs(self.shape) do
      if ix.period or ix.kind ~= "hash" and ix.kind ~= "ordered" then
        return false
      elseif ix.unique or ix.deferrable then
        checks[#checks + 1] = keys_of(ix)
      end
    end
    convert = storage.converter(def, fmt, opts, function()
      return fail
    end)
    return true
  end
  if def and not ready() then
    return false
  end
  for t in self:blocks() do
    local around = t.schema and #t.schema.keys or 0
    if members and around ~= members then
      return false -- (members after the rows)
    elseif not members and not def and t.schema and opts.describe then
      def = opts.describe(t.schema)
      for _, col in ipairs(def and def.columns or {}) do
        if col.infer then
          return false
        end
      end
      if def and not ready() then
        return false
      end
    end
    members = members or around
    for _, c in ipairs(t.columns) do
      if not known[c] then
        known[c] = true
        columns[#columns + 1] = c
        if not def then
          local one = { name = c }
          one.add, one.result = storage.inferrer(fmt, opts)
          infer[#infer + 1] = one
        end
      end
    end
    for _, raw in ipairs(t.rows) do
      n = n + 1
      if convert then
        local row = convert(raw, n)
        for i = 1, #checks do
          if checks[i](row) then
            return false
          end
        end
      else
        for i = 1, #infer do
          local one = infer[i]
          local v = raw[one.name]
          if v ~= nil then
            if type(v) == "table" and T.is_decimal(v) and v.e == 0 then
              return false -- (an integer that no inferred column takes)
            end
            one.add(v)
          end
        end
      end
    end
  end
  storage.check_columns(columns, def, opts.file)
  if not def then
    local types = {}
    for i, one in ipairs(infer) do
      types[i] = one.result()
    end
    def = storage.inferred_def(opts.name, columns, types)
    def.text = (opts.infer or fmt.infer) == "text"
  end
  self.def, self.count = def, n
  return true
end

---The rows, one at a time, each a new table: only the columns asked for, the others nil.
---@param used table<integer, boolean>
---@return fun(): table?
function Stream:rows(used)
  local cids, wanted = {}, {}
  for cid, col in ipairs(self.def.columns) do
    if used[cid] then
      cids[#cids + 1] = cid
      local plain = col.affinity == "INTEGER" and not (col.xtype and col.xtype.input)
      wanted[col.name] = plain and "integer" or true
    end
  end
  local function changed()
    E.raise("BUSY_SNAPSHOT", "%s was changed while it was read", self.opts.file)
  end
  local convert = storage.converter(self.def, self.fmt, self.opts, function()
    return changed
  end, cids)
  local nextof, rows, r = self:blocks(wanted), {}, 0 ---@type any, table[]?, integer
  local function block()
    local t = nextof()
    local list = t and t.rows
    for i = 1, list and #list or 0 do
      list[i] = convert(list[i], i)
    end
    return list
  end
  return function()
    r = r + 1
    while rows and not rows[r] do
      rows, r = T.in_utc(block), 1
    end
    return rows and rows[r]
  end
end

return M
