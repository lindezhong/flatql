-- The json format (design 16.13): JSON with comments (codec/json.lua), lossless (cst),
-- types inferred from the literals (typed). .jsonc is the same format.
local json = require("flatql.codec.json")

-- A token reads as its kind (string, number, null, true, false); an object or array is
-- JSON, kept as its text.
local NESTED = { object = true, array = true }

return {
  level = "cst",
  infer = "typed",
  options = {},
  classify = function(tok)
    if NESTED[tok.kind] then
      return "json", tok.text
    elseif tok.kind == "number" then
      return "number", tok.text
    end
    return tok.kind, tok.data
  end,
  decode = json.decode,
  parse = json.parse,
  serialize = json.serialize,
  encode_value = function(_, kind, data)
    return json.encode_value(kind, data)
  end,
  new_record = json.new_record,
  new_field = json.new_field,
  alter = json.alter,
  vacuum = json.vacuum,
  prepare_append = json.prepare_append,
  new_document = function()
    return json.new_document()
  end,
}
