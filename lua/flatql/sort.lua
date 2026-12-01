-- A stable merge sort (ARCHITECTURE.md#a-statement, design 14.5): equal elements keep their
-- order, so ORDER BY gives the same rows in the same order on every Lua (table.sort is not
-- stable and differs between 5.1, LuaJIT and 5.4).
local M = {}

---Sort list in place with cmp(a, b) returning a number < 0, 0 or > 0.
---@param list any[]
---@param cmp fun(a: any, b: any): number
---@return any[] list
function M.sort(list, cmp)
  local n = #list
  if n < 2 then
    return list
  end
  -- Insertion sort for runs of 8, then bottom-up merges between list and a buffer.
  local RUN = 8
  for lo = 1, n, RUN do
    local hi = lo + RUN - 1 > n and n or lo + RUN - 1
    for i = lo + 1, hi do
      local v = list[i]
      local j = i - 1
      while j >= lo and cmp(list[j], v) > 0 do
        list[j + 1] = list[j]
        j = j - 1
      end
      list[j + 1] = v
    end
  end
  local src, dst = list, {}
  local width = RUN
  while width < n do
    for lo = 1, n, 2 * width do
      local mid = lo + width - 1 > n and n or lo + width - 1
      local hi = lo + 2 * width - 1 > n and n or lo + 2 * width - 1
      local i, j, k = lo, mid + 1, lo
      while i <= mid and j <= hi do
        if cmp(src[i], src[j]) <= 0 then
          dst[k], i = src[i], i + 1
        else
          dst[k], j = src[j], j + 1
        end
        k = k + 1
      end
      while i <= mid do
        dst[k], i, k = src[i], i + 1, k + 1
      end
      while j <= hi do
        dst[k], j, k = src[j], j + 1, k + 1
      end
    end
    src, dst = dst, src
    width = width * 2
  end
  if src ~= list then
    for i = 1, n do
      list[i] = src[i]
    end
  end
  return list
end

return M
