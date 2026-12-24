-- The yaml output mode: a sequence of mappings, one per row, written as flatql writes YAML
-- files (codec/yaml.lua): text plain when it reads back as the same text, else in double
-- quotes; NULL as null; JSON values and arrays in flow style; BLOBs as !!binary.
local T = require("flatql.types")
local Y = require("flatql.codec.yaml")
local base64 = require("flatql.storage.base64")

local function text(s)
  return Y.plain_ok(s) and s or Y.dquote(s)
end

-- flow: in a sequence in flow style, whose texts are quoted.
local function value(v, flow)
  local ty = T.typeof(v)
  if ty == "null" then
    return "null"
  elseif ty == "text" then
    return flow and Y.dquote(v) or text(v)
  elseif ty == "json" then
    return v.s:find("\n") and require("flatql.jsonvalue").encode(T.json_tree(v), true) or v.s
  elseif ty == "blob" then
    return "!!binary " .. base64.encode(v.s)
  elseif T.is_datetime(v) then
    local s = require("flatql.datetime").xsd(v)
    return flow and Y.dquote(s) or text(s)
  elseif ty == "array" or ty == "multiset" then
    local t = {}
    for i = 1, v.n do
      t[i] = value(v[i], true)
    end
    return "[" .. table.concat(t, ", ") .. "]"
  elseif ty == "row" then
    local t = {}
    for i, name in ipairs(v.ty.names) do
      t[i] = Y.dquote(name) .. ": " .. value(v[i], true)
    end
    return "{" .. table.concat(t, ", ") .. "}"
  end
  return T.totext(v)
end

return {
  row = function(values, opts)
    local t = {}
    for i, name in ipairs(opts.names) do
      t[i] = (i == 1 and "- " or "  ") .. text(name) .. ": " .. value(values[i]) .. "\n"
    end
    return table.concat(t)
  end,
}
