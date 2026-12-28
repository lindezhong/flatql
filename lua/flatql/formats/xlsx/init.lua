-- The xlsx format: a sheet of a workbook is a table, the workbook a database (container;
-- workbook.lua). Read from a file's bytes alone (file_fdw), it is the option sheet's table, or
-- the first sheet that is one.
local E = require("flatql.error")
local book = require("flatql.codec.xlsx.book")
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

return {
  container = true,
  level = "cst",
  infer = "typed",
  nested = "text",
  blank = true,
  options = { sheet = { type = "TEXT" } },
  decode = function(text, ctx)
    local b = ctx.book or book.open(text, ctx.file)
    local s = ctx.sheet or pick(b, ctx.options and ctx.options.sheet)
    local t, why = b:decode(s, true)
    if not t then
      no_table(b, s, why)
    end
    ---@cast t -nil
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
    return doc
  end,
  serialize = rows.serialize,
  encode_value = rows.encode_value,
  new_field = rows.new_field,
  new_record = rows.new_record,
  guard = rows.guard,
  delete = function(doc)
    E.raise("UNSUPPORTED", "DELETE from a sheet (%s) is not there yet", doc.sheet.name)
  end,
}
