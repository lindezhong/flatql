-- Transactions (ARCHITECTURE.md#commit). Phase 1 so far: atomicity in memory. Every change
-- to tables or the catalog pushes a closure that undoes it; a failed statement undoes back
-- to where it started, a failed transaction back to its beginning. The commit protocol
-- that writes files (journal, renames) joins this module with storage (milestones 6, 7).
local M = {}

local Journal = {}
Journal.__index = Journal

---An empty journal.
function M.new()
  return setmetatable({ n = 0, depth = 0 }, Journal)
end

---Record how to undo a change just made.
---@param undo fun()
function Journal:push(undo)
  self.n = self.n + 1
  self[self.n] = undo
end

---A point to roll back to.
---@return integer
function Journal:mark()
  return self.n
end

---Undo every change after mark, the latest first.
---@param mark integer
function Journal:rollback(mark)
  if self.n > mark then
    self.undone = (self.undone or 0) + 1 -- what a family of tables checks (subtable.lua)
  end
  for i = self.n, mark + 1, -1 do
    local undo = self[i]
    self[i] = nil
    self.n = i - 1
    undo()
  end
end

---Keep the changes after mark. Outside any transaction nothing can undo them any more.
---@param mark integer
function Journal:release(mark) -- luacheck: ignore 212 (mark: kept for the file commit)
  if self.depth == 0 then
    for i = self.n, 1, -1 do
      self[i] = nil
    end
    self.n = 0
  end
end

return M
