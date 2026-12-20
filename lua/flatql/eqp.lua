-- EXPLAIN QUERY PLAN (design 14.4; SQLite's where.c sqlite3WhereExplainOneScan and
-- select.c explainTempTable): the lines the planner notes while it plans a statement, as
-- SQLite's columns id, parent, notused, detail. session.eqp is the recorder while such a
-- statement is planned, nil otherwise (no hook then costs more than a test).
--
-- flatql compiles some expressions twice (a join's terms, a query planned again for an
-- aggregate of a subquery's), so a line is noted once for its parent, its node and its
-- tag: noted again, it is the same line. A query planned again drops what its first try
-- noted (mark, truncate).
local M = {}

---A recorder.
---@return table
function M.new()
  return { lines = {}, stack = { 0 }, n = 0, seen = {}, subqueries = 0 }
end

---Note a line under the current parent: the line ({ id, parent, detail }), noted once for
---(parent, node, tag); nil without a recorder. at: its place among the lines (default:
---last).
---@param session table
---@param detail string
---@param node any
---@param tag string?
---@param at integer?
---@return table?
function M.add(session, detail, node, tag, at)
  local q = session.eqp
  if not q then
    return nil
  end
  local parent = q.stack[#q.stack]
  local by_parent = q.seen[parent]
  if not by_parent then
    by_parent = setmetatable({}, { __mode = "k" })
    q.seen[parent] = by_parent
  end
  local by_node = node ~= nil and by_parent[node] or nil
  local key = tag or ""
  if by_node and by_node[key] then
    local line = by_node[key]
    line.detail = detail
    return line
  end
  q.n = q.n + 1
  local line = { id = q.n, parent = parent, detail = detail }
  if node ~= nil then
    by_node = by_node or {}
    by_parent[node] = by_node
    by_node[key] = line
    line.node, line.tag = node, key
  end
  if at then
    table.insert(q.lines, at, line)
  else
    q.lines[#q.lines + 1] = line
  end
  return line
end

---Make a line the parent of the lines noted until pop.
function M.push(session, line)
  local q = session.eqp
  if q and line then
    q.stack[#q.stack + 1] = line.id
  end
end

function M.pop(session, line)
  local q = session.eqp
  if q and line then
    q.stack[#q.stack] = nil
  end
end

---Where the recorder is (the lines noted, the parents open), for truncate; nil without one.
---@return table?
function M.mark(session)
  local q = session.eqp
  return q and { n = #q.lines, depth = #q.stack, subqueries = q.subqueries }
end

---The place of the next line (after those noted so far).
---@return integer?
function M.position(session)
  local q = session.eqp
  return q and #q.lines
end

---Drop the lines noted after mark, and close the parents opened since.
function M.truncate(session, mark)
  local q = session.eqp
  if not (q and mark) then
    return
  end
  for i = #q.stack, mark.depth + 1, -1 do
    q.stack[i] = nil
  end
  q.subqueries = mark.subqueries
  for i = #q.lines, mark.n + 1, -1 do
    local line = q.lines[i]
    q.lines[i] = nil
    local by_parent = line.node ~= nil and q.seen[line.parent]
    local by_node = by_parent and by_parent[line.node]
    if by_node then
      by_node[line.tag] = nil
    end
  end
end

---The number of the next subquery (SQLite's "SCALAR SUBQUERY n").
---@return integer
function M.next_subquery(session)
  local q = session.eqp
  q.subqueries = q.subqueries + 1
  return q.subqueries
end

---The result: SQLite's columns, the lines in their order, numbered in it (a line put
---before others noted earlier takes its place's number).
---@param q table
---@return table
function M.result(q)
  local rows, number = {}, { [0] = 0 }
  for i, line in ipairs(q.lines) do
    number[line.id] = i
    rows[i] = { i, number[line.parent] or 0, 0, line.detail }
  end
  return { names = { "id", "parent", "notused", "detail" }, rows = rows }
end

return M
