-- Shared by the codec specs: run edits on a parsed document and show each result, for the
-- golden files of spec/golden/codec/.
local cst = require("flatql.codec.cst")
local jsonvalue = require("flatql.jsonvalue")

local M = {}

---A literal from a format for a value: { text, kind, data }.
function M.lit(fmt, doc, kind, data, old)
  if kind == "tree" and type(data) == "string" then
    data = assert(jsonvalue.parse(data))
  end
  local t, k, d, extra = fmt.encode_value(doc, kind, data, old)
  local lit = { text = t, kind = k, data = d, extra = extra }
  if extra then
    lit.reindent, lit.indent = extra.reindent, extra.indent
  end
  return lit
end

---Apply edits to a text and describe each step: the input, then after each edit what it
---was and the whole text.
---  { "set", record, field, kind, data }   { "add", record, key, kind, data }
---  { "delete", record }                   { "append", { { kind, data } ... }, columns? }
--- kind "tree" takes JSON text as its data (parsed here into a tree).
---@return string
function M.script(fmt, title, text, edits)
  local out = { "=== " .. title, text, "" }
  local doc = fmt.parse(text, { file = title })
  assert(fmt.serialize(doc) == text, title .. ": the text does not come back as it was")
  for _, e in ipairs(edits) do
    local op = e[1]
    if op == "set" then
      local f = doc.records[e[2]].by_name[e[3]]
      local v = M.lit(fmt, doc, e[4], e[5], f.value)
      cst.set_value(f, v.text, v.kind, v.data, v.extra)
      out[#out + 1] = ("--- set record %d %s = %s"):format(e[2], e[3], v.text)
    elseif op == "add" then
      local v = M.lit(fmt, doc, e[4], e[5])
      cst.add_field(fmt, doc, doc.records[e[2]], e[3], v.text, v.kind, v.data, v.extra)
      out[#out + 1] = ("--- add to record %d %s = %s"):format(e[2], e[3], v.text)
    elseif op == "delete" then
      cst.delete(doc, e[2])
      out[#out + 1] = ("--- delete record %d"):format(e[2])
    elseif op == "append" then
      local lits = {}
      for i, v in ipairs(e[2]) do
        lits[i] = M.lit(fmt, doc, v[1], v[2])
      end
      cst.append(fmt, doc, e[3] or doc.columns, lits)
      out[#out + 1] = "--- append"
    end
    out[#out + 1] = fmt.serialize(doc)
    out[#out + 1] = ""
  end
  return table.concat(out, "\n")
end

---The error a call raises, as "line:col message".
function M.err(f, ...)
  local ok, e = pcall(f, ...)
  assert(not ok, "no error")
  ---@cast e flatql.Error
  return ("%s %d:%d %s"):format(e.code, e.line or 0, e.col or 0, e.message)
end

return M
