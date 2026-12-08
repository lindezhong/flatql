-- The txt format: a plain-text file of one record per line, the table's one column
-- `line`. Blank lines and comment lines (starting with "#", or WITH (comment = '//')) are
-- not records: they are kept where they are, as any text between records, so a commit
-- rewrites only the lines that changed (level cst, design 16.13).
--
-- The CST (codec/cst.lua): head "" · records · tail. A record's lead is the blank and
-- comment lines before it; its one field holds the line's text; its sep the line ending
-- ("" for a last line without one). The tail is the blank and comment lines after the
-- last record.

-- The lines of a text: { text, ending } each (a last line without an ending has "").
local function lines(text)
  local out, i, n = {}, 1, #text
  while i <= n do
    local s, e = text:find("\r?\n", i)
    if not s then
      out[#out + 1] = { text:sub(i), "" }
      break
    end
    out[#out + 1] = { text:sub(i, s - 1), text:sub(s, e) }
    i = e + 1
  end
  return out
end

local function prefix(ctx)
  return ctx and ctx.options and ctx.options.comment or "#"
end

local function is_record(line, comment)
  return line:find("%S") ~= nil and line:sub(1, #comment) ~= comment
end

local function field(text)
  local value = { text = text, kind = "plain", data = text }
  return { key = "line", parts = { value }, value = value }
end

-- One scan for both forms: the CST, or the values only.
local function scan(text, ctx, want_cst)
  local comment = prefix(ctx)
  local records, rows, pending = {}, {}, {}
  local eol
  for _, l in ipairs(lines(text)) do
    eol = eol or (l[2] ~= "" and l[2]) or nil
    if not is_record(l[1], comment) then
      pending[#pending + 1] = l[1] .. l[2]
    elseif want_cst then
      local rec = { lead = table.concat(pending), parts = { field(l[1]) }, sep = l[2], trail = "" }
      records[#records + 1] = rec
      pending = {}
    else
      rows[#rows + 1] = { line = l[1] }
    end
  end
  if not want_cst then
    return { columns = { "line" }, rows = rows }
  end
  for _, rec in ipairs(records) do
    rec.fields, rec.by_name = { rec.parts[1] }, { line = rec.parts[1] }
  end
  return {
    head = "",
    records = records,
    tail = table.concat(pending),
    eol = eol or "\n",
    comment = comment,
    columns = { "line" },
  }
end

local function serialize(doc)
  local out = { doc.head }
  for _, rec in ipairs(doc.records) do
    out[#out + 1] = rec.lead
    out[#out + 1] = rec.parts[1].value.text
    out[#out + 1] = rec.sep
  end
  out[#out + 1] = doc.tail
  return table.concat(out)
end

return {
  level = "cst",
  infer = "text",
  options = { comment = { type = "TEXT", default = "#" } },
  -- Every line is text.
  classify = function(tok)
    return "string", tok.data
  end,
  nonfinite = "text",
  decode = function(text, ctx)
    return scan(text, ctx, false)
  end,
  parse = function(text, ctx)
    return scan(text, ctx, true)
  end,
  serialize = serialize,
  -- A line holds any text but what would not read back as this line: NULL, a line
  -- break, a blank line, a comment.
  encode_value = function(doc, kind, data)
    if kind == "null" then
      error("a line cannot be NULL")
    end
    local s = tostring(data)
    if kind == "true" or kind == "false" then
      s = kind
    elseif kind == "tree" then
      s = require("flatql.jsonvalue").encode(data)
    end
    if s:find("[\r\n]") then
      error("a line cannot hold a line break")
    elseif not is_record(s, doc and doc.comment or "#") then
      error(("a line cannot be blank nor start with %q: %q"):format(doc.comment, s))
    end
    return s, "plain", s
  end,
  -- A new line goes after the comments at the end of the file, in the file's line ending.
  prepare_append = function(doc)
    local last = doc.records[#doc.records]
    local ending
    if doc.tail ~= "" then
      if not doc.tail:find("\n$") then
        doc.tail, ending = doc.tail .. doc.eol, ""
      end
    elseif last and last.sep == "" then
      last.sep, ending = doc.eol, ""
    end
    doc.next_sep = ending
  end,
  new_record = function(doc, _, literals)
    local v = literals[1]
    local rec = { lead = doc.tail, parts = { field(v.text) }, sep = doc.next_sep or doc.eol }
    rec.trail = ""
    doc.tail, doc.next_sep = "", nil
    return rec
  end,
  new_field = function()
    error("a txt table has one column, line")
  end,
  new_document = function(columns, ctx)
    if #columns ~= 1 or columns[1] ~= "line" then
      error("a txt table has one column, line")
    end
    return {
      head = "",
      records = {},
      tail = "",
      eol = "\n",
      comment = prefix(ctx),
      columns = { "line" },
    }
  end,
}
