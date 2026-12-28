-- The concrete syntax tree every lossless format parses into (ARCHITECTURE.md#storage-and-cst,
-- design 8.7 and 16.13), and the edits made on it. Serializing is concatenating the text
-- of every node in order, so serialize(parse(text)) == text byte for byte.
--
--   document  { head, records = { record... } | nil, tail, eol }
--             head / tail: text before the first and after the last record ("[\n", the
--             CSV header line, "\n]\n"); records nil: the text is not a table (head is
--             all of it); eol: the line ending new lines use
--   record    { lead, parts = { text | field ... }, sep, trail, fields = { field... },
--             by_name = { [key] = field }, line }
--             lead: whitespace and comments before it; sep: the separator after it ("," in
--             JSON, the line ending in CSV); trail: comments on its line after that
--   field     { key, parts = { text | value ... }, value }
--   value     { text, kind, data }   the literal as written; kind (format's: "string",
--             "number", "null", "true", "false", "object", ...); data, its decoded form
--
-- A format gives parse (text -> document) and the hooks the edits need: new_record,
-- new_field and prepare_append (design 16.13); and, for ALTER TABLE, alter (rename_key
-- and drop_key below do most of it).
local M = {}

local concat = table.concat

local function parts_text(parts, out)
  for _, p in ipairs(parts) do
    if type(p) == "string" then
      out[#out + 1] = p
    elseif p.parts then
      parts_text(p.parts, out)
    else
      out[#out + 1] = p.text
    end
  end
end

---The text of a record, with its lead, separator and trail.
---@param rec table
---@return string
function M.record_text(rec)
  local out = { rec.lead }
  parts_text(rec.parts, out)
  out[#out + 1] = rec.sep
  out[#out + 1] = rec.trail
  return concat(out)
end

---The text of a document.
---@param doc table
---@return string
function M.serialize(doc)
  local out = { doc.head }
  for _, rec in ipairs(doc.records or {}) do
    out[#out + 1] = rec.lead
    parts_text(rec.parts, out)
    out[#out + 1] = rec.sep
    out[#out + 1] = rec.trail
  end
  out[#out + 1] = doc.tail
  return concat(out)
end

---A record whose fields are listed (by_name and fields filled from its parts).
---@param rec table
---@return table rec
function M.index(rec)
  rec.fields, rec.by_name = {}, {}
  for _, p in ipairs(rec.parts) do
    if type(p) == "table" and p.key ~= nil then
      rec.fields[#rec.fields + 1] = p
      rec.by_name[p.key] = p
    end
  end
  return rec
end

---Replace a field's value by a literal (the format's encode_value gave it).
---@param field table
---@param text string
---@param kind string
---@param data any
---@param extra table? what the format's encode_value gave besides: indent, an indentation;
---inline, the value goes on its key's line where it did not begin: after a space, before a comment
function M.set_value(field, text, kind, data, extra)
  local v = { text = text, kind = kind, data = data, indent = extra and extra.indent }
  for i, p in ipairs(field.parts) do
    if p == field.value then
      field.parts[i] = v
      if extra and extra.inline then
        local note = (field.parts[i - 1] .. field.parts[i + 1]):match("#.*$")
        field.parts[i - 1], field.parts[i + 1] = " ", note and " " .. note or ""
      end
      break
    end
  end
  field.value = v
end

---Add a field a record does not have, after its last one (design 8.7): the format's
---new_field(doc, rec, key, literal, kind) gives the parts to insert there (after the last
---field, or at their .at).
function M.add_field(fmt, doc, rec, key, text, kind, data, extra)
  local insert, field = fmt.new_field(doc, rec, key, text, kind, data, extra)
  local at = #rec.parts + 1
  local last = rec.fields[#rec.fields]
  if insert.at then
    at = insert.at
  elseif last then
    for i, p in ipairs(rec.parts) do
      if p == last then
        at = i + 1
      end
    end
  end
  for k = #insert, 1, -1 do
    table.insert(rec.parts, at, insert[k])
  end
  rec.fields[#rec.fields + 1] = field
  rec.by_name[key] = field
  return field
end

---The text around the records with parts of it replaced.
---@param head string
---@param tail string
---@param edits table[] { from, to, text } in head .. tail; to = from - 1 puts text in there
---@return string head, string tail
function M.edited(head, tail, edits)
  for i, e in ipairs(edits) do
    e.i = i
  end
  table.sort(edits, function(a, b)
    if a[1] ~= b[1] then
      return a[1] < b[1]
    end
    local ina, inb = a[2] < a[1], b[2] < b[1]
    if ina ~= inb then
      return ina -- what is put in comes before what is replaced
    end
    return a.i < b.i
  end)
  local text, n = head .. tail, #head
  local heads, tails, from = {}, {}, 1
  local function copy(to)
    if from <= n then
      heads[#heads + 1] = text:sub(from, math.min(to, n))
    end
    if to > n then
      tails[#tails + 1] = text:sub(math.max(from, n + 1), to)
    end
    from = to + 1
  end
  for _, e in ipairs(edits) do
    copy(e[1] - 1)
    local into = e[1] <= n and heads or tails
    into[#into + 1] = e[3]
    from = e[2] + 1
  end
  copy(#text)
  return concat(heads), concat(tails)
end

-- A lead split where its last blank line ends: what is before stays when the record goes
-- (comments set apart by a blank line), what is after goes with it.
local function split_lead(lead)
  local cut = 0
  local pos = 1
  while true do
    local s, e = lead:find("\n[ \t\r]*\n", pos)
    if not s then
      break
    end
    cut = e
    pos = e
  end
  return lead:sub(1, cut), lead:sub(cut + 1)
end
M.split_lead = split_lead

---Remove record i (design 8.7): with it go the comments right before it (no blank line
---between), its trail and one separator; comments set apart by a blank line stay, before
---the next record (or the tail).
---@param doc table
---@param i integer
function M.delete(doc, i)
  local recs = doc.records
  local rec = recs[i]
  local detached = split_lead(rec.lead)
  table.remove(recs, i)
  if rec.sep == "" and i > #recs and i > 1 then
    -- It was the last and had no separator: so has the record now last.
    recs[i - 1].sep = ""
  end
  local nxt = recs[i]
  if detached ~= "" then
    if nxt then
      local l = nxt.lead
      if detached:sub(-1) == "\n" then
        l = l:gsub("^\r?\n", "", 1)
      end
      nxt.lead = detached .. l
    else
      local t = doc.tail
      if detached:sub(-1) == "\n" then
        t = t:gsub("^\r?\n", "", 1)
      end
      doc.tail = detached .. t
    end
  end
end

---Append a record made by the format's new_record(doc, columns, literals) (design 8.8),
---after the format's prepare_append(doc) (a separator for the record now before it, a
---line ending the file lacked).
function M.append(fmt, doc, columns, literals)
  if fmt.prepare_append then
    fmt.prepare_append(doc)
  end
  local rec = fmt.new_record(doc, columns, literals)
  doc.records[#doc.records + 1] = M.index(rec)
  return rec
end

-- ALTER TABLE ----------------------------------------------------------------------------

---A key renamed in every record (RENAME COLUMN): the field's key text, the first part
---of it that is not blank, becomes key_text(record, new).
---@param doc table
---@param old string
---@param new string
---@param key_text fun(rec: table, name: string): string
function M.rename_key(doc, old, new, key_text)
  for _, rec in ipairs(doc.records) do
    local f = rec.by_name[old]
    if f then
      for i, p in ipairs(f.parts) do
        if type(p) == "string" and p:find("%S") then
          f.parts[i] = key_text(rec, new)
          break
        end
      end
      f.key = new
      rec.by_name[old], rec.by_name[new] = nil, f
    end
  end
  for i, c in ipairs(doc.columns or {}) do
    if c == old then
      doc.columns[i] = new
    end
  end
end

---A key removed from every record (DROP COLUMN): the field and the text between it and
---the field before it (else the one after it), so the separators stay as they were.
---fix(rec, at, dropped) may then mend the record's parts (a YAML item's first line).
---@param doc table
---@param name string
---@param fix (fun(rec: table, at: integer, dropped: table))?
function M.drop_key(doc, name, fix)
  for _, rec in ipairs(doc.records) do
    local f = rec.by_name[name]
    if f then
      local parts = rec.parts
      local at, prev, nxt
      for i, p in ipairs(parts) do
        if p == f then
          at = i
        elseif type(p) == "table" and p.key ~= nil then
          if not at then
            prev = i
          elseif not nxt then
            nxt = i
          end
        end
      end
      local from, to = at, at
      if prev then
        from = prev + 1
      elseif nxt then
        to = nxt - 1
      end
      for _ = from, to do
        table.remove(parts, from)
      end
      M.index(rec)
      if fix then
        fix(rec, from, f)
      end
    end
  end
  local cols = doc.columns or {}
  for i = #cols, 1, -1 do
    if cols[i] == name then
      table.remove(cols, i)
    end
  end
end

return M
