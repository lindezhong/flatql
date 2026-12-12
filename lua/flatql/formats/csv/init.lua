-- The csv format (design 16.13): RFC 4180 (codec/csv.lua), lossless (cst), every value
-- text until a declared type or inference (text) says otherwise. WITH (delimiter = ';')
-- picks the delimiter (a tab for TSV).
local csv = require("flatql.codec.csv")

local function with_delimiter(ctx)
  local opts = ctx and ctx.options or {}
  local c = {}
  for k, v in pairs(ctx or {}) do
    c[k] = v
  end
  c.delimiter = opts.delimiter or ","
  return c
end

return {
  level = "cst",
  infer = "text",
  options = { delimiter = { type = "TEXT", default = "," } },
  -- Every field is text; an empty unquoted one is NULL. NaN and infinities are written as
  -- text, JSON as its text.
  classify = function(tok)
    if tok.kind == "empty" then
      return "null"
    end
    return "string", tok.data
  end,
  nonfinite = "text",
  decode = function(text, ctx)
    return csv.decode(text, with_delimiter(ctx))
  end,
  parse = function(text, ctx)
    return csv.parse(text, with_delimiter(ctx))
  end,
  serialize = csv.serialize,
  encode_value = function(doc, kind, data)
    return csv.encode_value(kind, data, doc and doc.delimiter)
  end,
  new_record = csv.new_record,
  new_field = csv.new_field,
  alter = csv.alter,
  vacuum = function(doc, columns, ctx)
    return csv.vacuum(doc, columns, with_delimiter(ctx).delimiter)
  end,
  prepare_append = csv.prepare_append,
  new_document = function(columns, ctx)
    return csv.new_document(columns, with_delimiter(ctx).delimiter)
  end,
}
