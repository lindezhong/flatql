-- Running the examples (example/README.md): a .sql file is statements, each followed by its
-- expected result as comments directly under it (a header, then a row per line, cells
-- separated by " | ", padded), or `-- error: message`. A statement without rows has no
-- such block; prose comments are separated from a statement by a blank line.
-- spec/examples_spec.lua compares; scripts/example.lua (make example) shows; with
-- UPDATE_GOLDEN=1 the spec writes the blocks from what flatql gives.
local M = {}

local T = require("flatql.types")

---A value as the examples show it: text as it is, NULL, numbers as SQL writes them,
---true / false, blobs as x'..'.
function M.show(v)
  local t = T.typeof(v)
  if t == "null" then
    return "NULL"
  elseif t == "blob" then
    return "x'" .. T.hex(v.s) .. "'"
  end
  return T.totext(v) --[[@as string]]
end

---The statements of an example file with their blocks: { sql, line, block = { lines },
---from, to } (from / to: the lines of the block, or where it would go).
---@param lines string[]
---@return table[]
function M.statements(lines)
  local out = {}
  local i = 1
  while i <= #lines do
    local line = lines[i]
    if line:match("^%s*$") or line:match("^%s*%-%-") then
      i = i + 1
    else
      -- To a line ending with ";" where the statement is complete (CREATE TRIGGER's ends
      -- with END;), as the command line reads it.
      local first, sql = i, {}
      local complete = require("flatql.complete").complete
      while i <= #lines do
        sql[#sql + 1] = lines[i]
        if lines[i]:match(";%s*$") and complete(table.concat(sql, "\n")) then
          break
        end
        i = i + 1
      end
      local s = { sql = table.concat(sql, "\n"), line = first, block = {} }
      i = i + 1
      s.from = i
      while i <= #lines and lines[i]:match("^%-%-") do
        s.block[#s.block + 1] = lines[i]
        i = i + 1
      end
      s.to = i - 1
      out[#out + 1] = s
    end
  end
  return out
end

---A result as block lines: header and rows, padded to the widths of the columns.
---@param names string[]
---@param rows flatql.Value[][]
---@return string[]
function M.render(names, rows)
  local cells, widths = { names }, {}
  for _, r in ipairs(rows) do
    local c = {}
    for j = 1, #names do
      c[j] = M.show(r[j])
    end
    cells[#cells + 1] = c
  end
  for _, c in ipairs(cells) do
    for j, s in ipairs(c) do
      local w = require("flatql.utf8util").length(s)
      if w > (widths[j] or 0) then
        widths[j] = w
      end
    end
  end
  local out = {}
  for _, c in ipairs(cells) do
    local parts = {}
    for j, s in ipairs(c) do
      parts[j] = j < #c and s .. (" "):rep(widths[j] - require("flatql.utf8util").length(s)) or s
    end
    out[#out + 1] = ("-- " .. table.concat(parts, " | ")):gsub("%s+$", "")
  end
  return out
end

---The block a statement gives on a database (flatql's internal handle: rows with types).
function M.result(db, sql)
  local executor = require("flatql.executor")
  local parser = require("flatql.parser")
  local ok, res = require("flatql.error").pcall(function()
    local last
    for _, s in ipairs(parser.parse(sql)) do
      last = executor.program(db, s, function()
        return T.NULL
      end)
    end
    return last
  end)
  if not ok then
    return { "-- error: " .. res.message }
  elseif res.names then
    return M.render(res.names, res.rows)
  end
  return {}
end

---The cells of a block line, trimmed.
function M.cells(line)
  local out = {}
  for c in (line:gsub("^%-%- ?", "") .. " | "):gmatch("(.-) | ") do
    out[#out + 1] = c:match("^%s*(.-)%s*$")
  end
  return out
end

return M
