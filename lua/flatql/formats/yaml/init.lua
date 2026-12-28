-- The yaml format (design 16.13): the YAML subset of codec/yaml.lua, lossless (cst), types
-- from the core schema (typed). .yml is the same format.
local yaml = require("flatql.codec.yaml")

-- A plain scalar reads by its core schema type; quoted and block scalars are strings; a
-- flow or block collection is JSON, as a tree.
local PLAIN = { null = "null", int = "number", float = "number" }

return {
  level = "cst",
  infer = "typed",
  -- WITH (schema = 'none'): a new file is only its records, without $schema.
  options = { schema = { type = "TEXT", default = "self", values = { "self", "none" } } },
  classify = function(tok)
    local k = tok.kind
    if k == "flow" or k == "nested" then
      return "tree", tok.data
    elseif k == "plain" then
      local t = tok.type
      if t == "bool" then
        return tok.data and "true" or "false"
      end
      return PLAIN[t] or "string", tok.data
    end
    return "string", tok.data
  end,
  nonfinite = "literal", -- .nan, .inf, -.inf
  nested = "tree", -- written in YAML's own style
  decode = yaml.decode,
  parse = yaml.parse,
  serialize = yaml.serialize,
  encode_value = function(doc, kind, data, old)
    return yaml.encode_value(kind, data, old, doc and doc.eol)
  end,
  new_record = yaml.new_record,
  new_field = yaml.new_field,
  alter = yaml.alter,
  vacuum = yaml.vacuum,
  prepare_append = yaml.prepare_append,
  new_document = function(_, ctx)
    return yaml.new_document(ctx.options.schema ~= "none" and ctx.itself or nil)
  end,
  describe = yaml.describe,
}
