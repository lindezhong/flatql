-- The package's own module: what its objects share (require("textkit.text")).
local M = {}

---Lowercase ASCII letters and digits joined by '-': "Hello, World!" -> "hello-world".
function M.slug(s)
  return (s:lower():gsub("[^%w]+", "-"):gsub("^%-+", ""):gsub("%-+$", ""))
end

---The sort key of natural order: case folded (ASCII), each run of digits as its length
---and its digits without leading zeros, so "a2" < "a10" and "a02" == "a2".
function M.natural_key(s)
  return (s:lower():gsub("%d+", function(d)
    d = d:gsub("^0+", "")
    if d == "" then
      d = "0"
    end
    return ("%03d"):format(#d) .. d
  end))
end

return M
