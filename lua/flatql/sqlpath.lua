-- SQL paths (the standard's S071; 9075-2 4.29, 10.4, 19.8): the databases a call without
-- one is looked up in, in order. SET PATH sets the session's; a database has its own (CREATE
-- SCHEMA ... PATH), of the names its objects keep; without one: the database, then temp.
local E = require("flatql.error")
local T = require("flatql.types")

local NULL = T.NULL
local lower = string.lower
local M = {}

---A <schema name list>'s names, in lower case; nil when it is none, or names one twice.
---@param text string
---@return string[]?
function M.parse(text)
  local out, seen, i = {}, {}, 1
  -- An identifier at i, or nil.
  local function name()
    i = text:match("^%s*()", i)
    local stop
    if text:sub(i, i) == '"' then
      local k = i + 1
      while true do
        local q = text:find('"', k, true)
        if not q then
          return nil
        elseif text:sub(q + 1, q + 1) ~= '"' then
          stop = q
          break
        end
        k = q + 2
      end
      local s = text:sub(i + 1, stop - 1):gsub('""', '"')
      i = text:match("^%s*()", stop + 1)
      return s ~= "" and s or nil
    end
    local s, e = text:match("^([%a_\128-\255][%w_$\128-\255]*)%s*()", i)
    i = e or i
    return s
  end
  repeat
    local n = name()
    if n and text:sub(i, i) == "." then
      i = i + 1
      n = lower(n) == "flatql" and name() or nil
    end
    n = n and lower(n)
    if not n or seen[n] then
      return nil
    end
    out[#out + 1], seen[n] = n, true
    local more = text:sub(i, i) == ","
    i = more and i + 1 or i
  until not more
  return i > #text and out or nil
end

---Names as CURRENT_PATH gives them (9075-2 6.4 GR 12): each with its catalog, delimited.
---@param list string[]
---@return string
function M.format(list)
  local out = {}
  for k, n in ipairs(list) do
    out[k] = '"flatql"."' .. n:gsub('"', '""') .. '"'
  end
  return table.concat(out, ",")
end

---The path of the names a database's objects keep.
---@param dbs table
---@param schema string the session's name of the database
---@return string[]
function M.of(dbs, schema)
  local ok, d, sc = pcall(dbs.unit_of, dbs, schema)
  for _, x in ipairs(ok and d.catalog and d.catalog:databases() or {}) do
    if x.path and lower(x.name) == lower(sc) then
      return assert(M.parse(x.path))
    end
  end
  return { schema, "temp" }
end

---The session's path: SET PATH's, or the current database and temp.
---@param session table
---@return string[]
function M.current(session)
  return session.path or { session.dbs.current, "temp" }
end

---SET PATH (9075-2 19.8).
---@param session table
---@param text string
function M.set(session, text)
  local list = M.parse(text)
  if not list then
    E.raise("ERROR", "invalid schema name list specification: %s", text)
  end
  session.path = list
  session.dbs.gen = (session.dbs.gen or 0) + 1 -- prepared statements plan again
end

---fn() without the session's path: what CREATE SCHEMA's elements and a routine's body
---make has the path of its database.
---@param session table
---@param fn function
---@return any
function M.without(session, fn)
  local saved = session.path
  session.path = nil
  local ok, res = pcall(fn)
  session.path = saved
  if not ok then
    error(res, 0)
  end
  return res
end

-- The statements that keep a text with calls in it.
local KEEPS = {
  create_table = true,
  create_view = true,
  create_matview = true,
  create_index = true,
  create_trigger = true,
  create_routine = true,
  create_domain = true,
  create_assertion = true,
  alter_table = true,
  alter_domain = true,
}

---A statement that makes an object, its calls bound: the function a call names is the one
---found when the object is made (9075-2 10.4), so that one which the object's own path would
---not find, or find another for, is written with its database's name. An object other than
---temp's names those of its own unit only, as it does tables.
---@param session table
---@param s table
---@return table s
function M.bind(session, s)
  if not KEEPS[s.kind] or s.bound or not session.dbs then
    return s
  end
  local distinct = require("flatql.distinct")
  local typed = distinct.any(session)
  local collated = session.path and require("flatql.collation").any(session)
  if s.sql and (session.path or typed) then -- (none: a statement CASCADE makes)
    s = require("flatql.parser").parse(s.sql)[1] -- (its tokens' places in its own text)
  end
  s.bound = true
  local dbs, fitting = session.dbs, require("flatql.routine").fitting
  local home = not (s.temp or s.temporary) and (s.schema and dbs:database(s.schema) or dbs.current)
    or "temp"
  if s.kind == "create_trigger" and not s.schema and s.table_schema then
    home = dbs:database(s.table_schema) or home
  end
  local own = home ~= "temp" and home or nil
  local unit = own and dbs:unit_of(own)
  local toks, seen = {}, {}
  -- The routines a call may be of; without one its arguments fit, the first of its name.
  local function may_be(node, at)
    local kind = node.syntax == "CALL" and "procedure" or "function"
    local list, all = fitting(session, node, at, kind)
    local out = {}
    for k, c in ipairs(list) do
      out[k] = c.r
    end
    out[1] = out[1] or all[1]
    return out
  end
  local function call(node, tok)
    local name, schema = node.name, node.schema
    local list = may_be(node, nil)
    local r = list[1]
    local dom = typed and not r and distinct.called(session, node, nil)
    if dom and tok and own then
      local mine = distinct.called(session, node, own)
      if not schema and not (mine and mine.key == dom.key) then
        local at = require("flatql.catalog").quote_name(distinct.home(session, dom))
        toks[#toks + 1] = { tok, at .. "." }
      end
      return
    end
    for _, x in ipairs(schema and {} or list) do
      if x.schema ~= r.schema and session.path then
        E.raise(
          "ERROR",
          "function %s is not unique: write its database, %s.%s",
          name,
          x.schema,
          name
        )
      end
    end
    if r and unit and r.d ~= unit then
      local what = s.kind:gsub("^%l+_", "") .. " " .. tostring(s.name or s.table)
      E.raise("ERROR", "%s cannot reference objects in database %s", what, r.schema)
    elseif schema or not session.path then
      return
    end
    local theirs = may_be(node, own)
    local mine, same = theirs[1], #theirs == #list
    for k, x in ipairs(theirs) do
      same = same and list[k] ~= nil and list[k].row == x.row
    end
    if r and tok and not (mine and same and own) then
      toks[#toks + 1] = { tok, require("flatql.catalog").quote_name(r.schema) .. "." }
    elseif not r and mine and not (s.kind == "create_routine" and lower(s.name) == lower(name)) then
      E.raise("ERROR", "no such function: %s", name)
    end
  end
  -- The distinct types a text names, as its calls: the one found now is the one it keeps.
  local domain = require("flatql.domain")
  local function types(node)
    for at, field in pairs(domain.NAMES) do
      local name = node[at] and node[field]
      local dom = type(name) == "string" and domain.of_cast(session, name)
      if dom and dom.key and not name:find(".", 1, true) then
        local mine
        if own and node.kind == nil and s.kind ~= "create_routine" then
          local d, sc = dbs:unit_of(own)
          mine = d.catalog and d.catalog:domain(sc, name) -- (a column's)
        elseif own then
          mine = domain.of_cast(session, name, own)
        end
        if not (mine and mine.key == dom.key) and own then
          local db = require("flatql.catalog").quote_name(distinct.home(session, dom)) .. "."
          local ref = require("flatql.types").ref_type(name)
          if ref then -- (REF(t): the name in it)
            local whole = require("flatql.types").make_ref_type(db .. ref.of, ref.scope)
            toks[#toks + 1] = { node[at], whole, true }
          else
            toks[#toks + 1] = { node[at], db }
          end
        end
      end
    end
  end
  -- The registered XML schemas and the character sets its types name, and its strings.
  local registered, usercharset = require("flatql.xmlschema"), require("flatql.usercharset")
  local function xml_types(node)
    for at, field in pairs(domain.NAMES) do
      local whole = own
        and node[at]
        and (
          registered.bound_type(session, node[field], own)
          or usercharset.bound_type(session, node[field], own)
        )
      if whole then
        toks[#toks + 1] = { node[at], whole, true }
      end
    end
  end
  local function walk(node)
    if seen[node] then
      return
    end
    seen[node] = true
    if session.path then
      xml_types(node)
      local at = own and node.introduced and usercharset.bound(session, node.introduced, own)
      if at then
        local db = require("flatql.catalog").quote_name(at)
        toks[#toks + 1] = { node.itok, "_" .. db .. "." .. node.introduced, true }
      end
    end
    if typed then
      types(node)
    end
    if collated and own and node.kind == "collate" and node.ctok then
      local at = require("flatql.collation").bound(session, node.collation, own)
      if at then
        toks[#toks + 1] = { node.ctok, require("flatql.catalog").quote_name(at) .. "." }
      end
    end
    local according = session.path and node.std and (node.opts or {}).according
    if according and own then
      local at = require("flatql.xmlschema").bound(session, according, own)
      if at then
        toks[#toks + 1] = { according.tok, require("flatql.catalog").quote_name(at) .. "." }
      end
    end
    if session.path and own and node.kind == "call" and node.std == "translate" then
      local using = node.opts.using
      local at = usercharset.bound(session, using.name, own, "translations")
      if at then
        toks[#toks + 1] = { using.tok, require("flatql.catalog").quote_name(at) .. "." }
      end
    end
    if node.kind == "call" and type(node.name) == "string" and not node.std then
      call(node, node.tok)
    end
    for _, f in ipairs(type(node.from) == "table" and node.from or {}) do
      if f.args and f.name then
        call(f, f.ntok)
      end
    end
    for _, v in pairs(node) do
      if type(v) == "table" and getmetatable(v) == nil then
        walk(v)
      end
    end
  end
  walk(s)
  if #toks == 0 then
    return s
  end
  local text = require("flatql.alter").qualified(s, toks)
  local made = require("flatql.parser").parse(text)[1]
  made.bound = true
  return made
end

---A database's path as flatql.databases keeps it, NULL without one.
---@param list string[]?
---@return any
function M.kept(list)
  if not list then
    return NULL
  end
  local out = {}
  for k, n in ipairs(list) do
    out[k] = '"' .. n:gsub('"', '""') .. '"'
  end
  return table.concat(out, ", ")
end

return M
