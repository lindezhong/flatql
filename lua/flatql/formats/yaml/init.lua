-- The yaml format (design 16.13): the YAML subset of codec/yaml.lua, lossless (cst), types
-- from the core schema (typed). .yml is the same format.
local yaml = require("flatql.codec.yaml")

return {
  level = "cst",
  infer = "typed",
  options = {},
  decode = yaml.decode,
  parse = yaml.parse,
  serialize = yaml.serialize,
  encode_value = function(doc, kind, data, old)
    return yaml.encode_value(kind, data, old, doc and doc.eol)
  end,
  new_record = yaml.new_record,
  new_field = yaml.new_field,
  prepare_append = yaml.prepare_append,
  new_document = function()
    return yaml.new_document()
  end,
}
