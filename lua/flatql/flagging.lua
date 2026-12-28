-- Flagging (the standard's F812): with PRAGMA flagging on (or open's flagging option), a
-- statement that uses what is not the standard's SQL gives a warning event for each such
-- thing, "non-standard SQL: LIMIT". The parser finds most (s.nonstandard: tokens and
-- clauses); here, the calls of built-in functions the standard does not have (a routine
-- of the database's, or an extension's function, is the user's own: not flagged); the
-- planner, a double-quoted name taken as a string.

local declare = require("flatql.declare")

local M = {}

-- The standard's functions (ISO/IEC 9075-2:2023 6.28 to 6.33, 10.9, the window
-- functions; 9075-2's JSON functions), as flatql calls them.
local STANDARD = {}
for name in
  ([[
  abs mod ln exp power sqrt floor ceil ceiling width_bucket log log10 sin cos tan asin acos
  atan sinh cosh tanh greatest least
  char_length character_length octet_length position substring upper lower trim ltrim
  rtrim btrim lpad rpad overlay normalize translate
  like_regex occurrences_regex position_regex substring_regex translate_regex
  coalesce nullif
  cardinality array_max_cardinality trim_array element
  current_date current_time current_timestamp localtime localtimestamp extract
  count sum avg min max every any some stddev_pop stddev_samp var_pop var_samp covar_pop
  covar_samp corr regr_slope regr_intercept regr_count regr_r2 regr_avgx regr_avgy
  regr_sxx regr_syy regr_sxy percentile_cont percentile_disc listagg array_agg collect fusion
  intersection any_value
  grouping rank dense_rank percent_rank cume_dist row_number ntile lead lag first_value
  last_value nth_value
  json_object json_array json_objectagg json_arrayagg json_value json_query json_exists
  json_table json_serialize json_scalar json xmlagg xmltable
]]):gmatch("%S+")
do
  STANDARD[name] = true
end
M.STANDARD = STANDARD

-- Each label once a statement (the planner may compile an expression twice).
local function warn(session, label)
  local seen = session.flagged
  if seen then
    if seen[label] then
      return
    end
    seen[label] = true
  end
  declare.notify(session, "warning", "non-standard SQL: %s", label)
end

-- The built-in functions a statement calls that are not the standard's, in order.
local function calls(session, node, out, seen)
  if type(node) ~= "table" or seen[node] then
    return
  end
  seen[node] = true
  if
    node.kind == "call"
    and type(node.name) == "string"
    and not node.syntax
    and not node.std
    and not node.schema
  then
    local key = node.name:lower()
    if not STANDARD[key] and not out[key] then
      local realm = session.realm
      local d = realm:descriptor("functions", key) or realm:descriptor("aggregates", key)
      if
        d
        and not d.extension
        and not (session.dbs and require("flatql.routine").find(session, key, node.home))
      then
        out[key] = true
        out[#out + 1] = key .. "()"
      end
    end
  end
  for k, v in pairs(node) do
    if type(v) == "table" and k ~= "tok" and k ~= "ttok" then
      calls(session, v, out, seen)
    end
  end
end

---The warnings of a statement about to run, when flagging is on.
---@param session table
---@param s table the parsed statement
function M.statement(session, s)
  session.flagged = {}
  for _, label in ipairs(s.nonstandard or {}) do
    warn(session, label)
  end
  local out, seen = {}, {}
  calls(session, s, out, seen)
  M.write(session, seen)
  for _, label in ipairs(out) do
    warn(session, label)
  end
end

M.warn = warn

---Nodes (a set) that are of a statement as it was written: typeflag.lua looks at them. Kept while
---the statement is: a prepared one's plan is made once, maybe after others ran.
---@param session table
---@param set table
function M.write(session, set)
  local nodes = session.flag_nodes or setmetatable({}, { __mode = "k" })
  session.flag_nodes = nodes
  for node in pairs(set) do
    nodes[node] = true
  end
end

---Whether a node is of a statement as it was written, not of a view's query or the planner's.
---@param session table
---@param node table?
---@return boolean
function M.written(session, node)
  return node ~= nil and session.flag_nodes ~= nil and session.flag_nodes[node] == true
end

return M
