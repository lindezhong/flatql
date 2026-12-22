-- flatql.Error: every error a caller of flatql sees (ARCHITECTURE.md#interfaces). It is a
-- table with a code (one of M.codes), a message and, when the error is about some text (a
-- statement, a data file), where in it: file, line, col. Errors are raised with error(e, 0)
-- so that no "file.lua:12:" is prepended; tostring(e) gives the full text.
local M = {}

---The codes, as SQLite's result codes where there is one (sqlite.h.in), else flatql's.
M.codes = {
  ERROR = true, -- a generic error (SQLITE_ERROR)
  CONSTRAINT = true, -- a NOT NULL, UNIQUE or PRIMARY KEY constraint failed
  MISMATCH = true, -- a value does not fit its column's declared type (STRICT tables)
  RANGE = true, -- a bound parameter index is out of range
  BUSY = true, -- a lock was not obtained, or another process is committing
  BUSY_SNAPSHOT = true, -- data read by the transaction was changed by another process
  READONLY = true, -- a write on a read-only handle
  READONLY_RECOVERY = true, -- a read-only handle found an unfinished commit
  CANTOPEN = true, -- a database path cannot be opened
  IOERR = true, -- reading or writing a file failed
  CORRUPT = true, -- a data or metadata file cannot be understood
  SYNTAX = true, -- a statement does not parse
  UNSUPPORTED = true, -- valid SQL that this version of flatql does not support yet
  MISUSE = true, -- the API was used wrongly (a closed handle, a bad argument)
  TOOBIG = true, -- a string or blob would be too large (SQLITE_TOOBIG)
}

---@class flatql.Error
---@field code string one of M.codes
---@field message string
---@field sqlstate string five characters (sqlstate.lua): the standard's, or PostgreSQL's
---@field file string? the file (or "<sql>") the error is about
---@field line integer? 1-based
---@field col integer? 1-based
---@field constraint_name string? a constraint's error (constraint.lua): its name
---@field schema_name string? the database
---@field table_name string? the table, or the view (WITH CHECK OPTION)
---@field column_name string? a NOT NULL's column
---@field datatype_name string? the domain of a domain's constraint
---@field about flatql.About? what those are made from, until they are
---@field resolve string? a constraint's conflict algorithm when it is FAIL or ROLLBACK
local Error = {}

function Error:__index(k)
  if k == "sqlstate" then
    local state = require("flatql.sqlstate").of(self.code, self.message)
    rawset(self, k, state)
    return state
  end
  return Error[k]
end

function Error:__tostring()
  local where = ""
  if self.file then
    where = self.file
    if self.line then
      where = where .. ":" .. self.line
      if self.col then
        where = where .. ":" .. self.col
      end
    end
    where = where .. ": "
  end
  return ("flatql: %s%s (%s)"):format(where, self.message, self.code)
end

---A new error value.
---@param code string
---@param message string
---@param at { file: string?, line: integer?, col: integer? }?
---@return flatql.Error
function M.new(code, message, at)
  assert(M.codes[code], "unknown error code " .. tostring(code))
  local e = setmetatable({ code = code, message = message }, Error)
  if at then
    e.file, e.line, e.col = at.file, at.line, at.col
  end
  return e
end

---Raise an error: M.raise(code, fmt, ...) formats the message with string.format when
---arguments follow, else takes fmt as it is.
---@param code string
---@param fmt string
---@param ... any
function M.raise(code, fmt, ...)
  local message = select("#", ...) > 0 and fmt:format(...) or fmt
  error(M.new(code, message), 0)
end

---Raise an error whose SQLSTATE its code and message do not tell (sqlstate.lua).
---@param code string
---@param sqlstate string
---@param fmt string
---@param ... any
function M.raise_state(code, sqlstate, fmt, ...)
  local e = M.new(code, select("#", ...) > 0 and fmt:format(...) or fmt)
  e.sqlstate = sqlstate
  error(e, 0)
end

---Raise an error about a place in some text.
---@param code string
---@param at { file: string?, line: integer?, col: integer? }
---@param fmt string
---@param ... any
function M.raise_at(code, at, fmt, ...)
  local message = select("#", ...) > 0 and fmt:format(...) or fmt
  error(M.new(code, message, at), 0)
end

---Whether a value is a flatql.Error (of the given code, if one is given).
---@param e any
---@param code string?
---@return boolean
function M.is(e, code)
  return getmetatable(e) == Error and (code == nil or e.code == code)
end

local function finish(ok, ...)
  if ok or M.is((...)) then
    return ok, ...
  end
  local e = M.new("ERROR", tostring((...)))
  e.sqlstate = "XX000" -- PostgreSQL's internal_error
  return false, e
end

---Call f(...) and turn a failure into a flatql.Error: one raised by flatql is kept, any
---other (a Lua error in flatql or in an extension's code) becomes an ERROR with its text.
---@return boolean ok, any ... f's results, or the error
function M.pcall(f, ...)
  return finish(pcall(f, ...))
end

return M
