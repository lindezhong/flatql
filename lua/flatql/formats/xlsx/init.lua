-- The xlsx format: a sheet of a workbook is a table, the workbook a database (container;
-- workbook.lua). Read from a file's bytes alone (file_fdw), it is the option sheet's table, or
-- the first sheet that is one.
local E = require("flatql.error")
local book = require("flatql.codec.xlsx.book")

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

return {
  container = true,
  level = "readonly",
  infer = "typed",
  options = { sheet = { type = "TEXT" } },
  decode = function(text, ctx)
    local b = ctx.book or book.open(text, ctx.file)
    local s = ctx.sheet or pick(b, ctx.options and ctx.options.sheet)
    local t, why = b:decode(s, true)
    if not t then
      E.raise_at("CORRUPT", { file = b.file }, "sheet %s is no table: %s", s.name, why)
    end
    t.place = function(r)
      return ("sheet %s, row %d: "):format(s.name, t.at[r])
    end
    return t
  end,
}
