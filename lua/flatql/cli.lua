-- The command line: REPL, dot commands, output modes (ARCHITECTURE.md#cli). Planned for
-- phase 1; for now it only says so.
local M = {}

---Run the command line with its arguments; returns the exit status.
---@param _args string[]
---@return integer
function M.main(_args)
  io.stderr:write("flatql: the command line is not implemented yet\n")
  return 1
end

return M
