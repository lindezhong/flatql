-- The xlsx format: a sheet of a workbook is a table, the workbook a database (container;
-- workbook.lua). Read from a file's bytes alone (file_fdw), it is the option sheet's table, or
-- the first sheet that is one.
local E = require("flatql.error")
local book = require("flatql.codec.xlsx.book")
local noteschema = require("flatql.noteschema")
local rows = require("flatql.codec.xlsx.rows")

-- The sheet to read when the workbook is no database of ours: named, or the first table.
local function pick(b, name)
  if name then
    local s = b.by_name[name:lower()]
    if not s then
      E.raise_at("CORRUPT", { file = b.file }, "the workbook has no sheet %s", name)
    end
    return s
  end
  for _, s in ipairs(b.sheets) do
    if b:check(s) then
      return s
    end
  end
  E.raise_at("CORRUPT", { file = b.file }, "no sheet of the workbook is a table")
end

local function no_table(b, s, why)
  E.raise_at("CORRUPT", { file = b.file }, "sheet %s is no table: %s", s.name, why)
end

-- What the sheet's notes say of its table (noteschema.lua); nil when none is a definition.
local function said(b, s, layout, ctx)
  local notes = b:notes(s, layout)
  if ctx.options and ctx.options.schema == "self" or noteschema.defines(notes) then
    return { notes = notes, columns = layout.names }
  end
  return nil
end

return {
  container = true,
  level = "cst",
  infer = "typed",
  nested = "text",
  blank = true,
  -- WITH (schema = 'none'): no notes on a new sheet; 'self': notes on one that has none.
  options = {
    sheet = { type = "TEXT" },
    schema = { type = "TEXT", values = { "self", "none" } },
  },
  notes = true, -- what a table's file says of it are notes (noteschema.lua)
  decode = function(text, ctx)
    local b = ctx.book or book.open(text, ctx.file)
    local s = ctx.sheet or pick(b, ctx.options and ctx.options.sheet)
    local t, why = b:decode(s, true)
    if not t then
      no_table(b, s, why)
    end
    ---@cast t -nil
    t.schema = said(b, s, t.layout, ctx)
    t.place = function(r)
      return ("sheet %s, row %d: "):format(s.name, t.at[r])
    end
    return t
  end,
  -- Its records (codec/xlsx/rows.lua); serialize gives the sheet's part, which goes into the
  -- workbook with the others' (workbook.lua).
  parse = function(text, ctx)
    local b = ctx.book or book.open(text, ctx.file)
    local s = ctx.sheet or pick(b, ctx.options and ctx.options.sheet)
    local doc, why = rows.parse(b, s)
    if not doc then
      no_table(b, s, why)
    end
    ---@cast doc -nil
    doc.schema = said(b, s, doc.layout, ctx)
    return doc
  end,
  new_document = function(columns, ctx)
    local doc = rows.new(ctx.book, ctx.sheet, columns, ctx.def)
    if ctx.options.schema ~= "none" then
      doc.schema = { notes = {}, columns = doc.layout.names }
    end
    return doc
  end,
  alter = rows.alter,
  retype = rows.retype,
  tidy = rows.tidy,
  serialize = rows.serialize,
  encode_value = rows.encode_value,
  new_field = rows.new_field,
  new_record = rows.new_record,
  guard = rows.guard,
  delete = rows.delete,
  guard_delete = rows.guard_delete,
}
