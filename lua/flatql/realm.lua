-- The realm (ARCHITECTURE.md#functions-and-collations): functions, aggregates and
-- collations by name, and the command line's output modes. Each one is a descriptor table
-- in its own file (design 16.12): functions/<name>.lua, aggregates/<name>.lua,
-- collations/<name>.lua, cli/modes/<name>.lua, named by the file.
-- Phase 1 has the built-in ones; extensions add theirs to the same lookup in phase 2.
local M = {}

local E = require("flatql.error")
local T = require("flatql.types")

local NULL = T.NULL
local unpack = rawget(_G, "unpack") or rawget(table, "unpack")

-- The built-in names (a module per name; listed so that a missing one is not a typo).
M.BUILTIN = {
  functions = {
    "abs",
    "char",
    "coalesce",
    "concat",
    "concat_ws",
    "current_date",
    "current_time",
    "current_timestamp",
    "date",
    "datetime",
    "format",
    "glob",
    "hex",
    "ifnull",
    "instr",
    "json",
    "json_array",
    "json_array_insert",
    "json_array_length",
    "json_error_position",
    "json_extract",
    "json_insert",
    "json_object",
    "json_patch",
    "json_pretty",
    "json_quote",
    "json_remove",
    "json_replace",
    "json_set",
    "json_type",
    "json_valid",
    "julianday",
    "length",
    "like",
    "likelihood",
    "likely",
    "lower",
    "ltrim",
    "max",
    "min",
    "nullif",
    "octet_length",
    "printf",
    "quote",
    "random",
    "randomblob",
    "replace",
    "round",
    "rtrim",
    "sign",
    "strftime",
    "substr",
    "substring",
    "time",
    "timediff",
    "trim",
    "typeof",
    "unhex",
    "unicode",
    "unistr",
    "unistr_quote",
    "unixepoch",
    "unlikely",
    "upper",
    "zeroblob",
  },
  aggregates = {
    "avg",
    "count",
    "group_concat",
    "json_group_array",
    "json_group_object",
    "max",
    "min",
    "string_agg",
    "sum",
    "total",
  },
  collations = { "binary", "nocase", "rtrim" },
  ["cli.modes"] = { "csv", "json", "line", "list", "table", "yaml" },
}

local function load(kind)
  local out = {}
  for _, name in ipairs(M.BUILTIN[kind]) do
    local d = require("flatql." .. kind .. "." .. name)
    d.name, d.trusted = name, true
    out[name] = d
  end
  return out
end

local Realm = {}
Realm.__index = Realm

---A realm with the built-in functions, aggregates and collations.
---@return table
function M.new()
  return setmetatable({
    functions = load("functions"),
    aggregates = load("aggregates"),
    collations = load("collations"),
    modes = load("cli.modes"),
  }, Realm)
end

-- Whether a descriptor takes n arguments: nargs is a count, -1 (any number, at least
-- min_nargs) or a list of counts.
local function takes(d, n)
  local a = d.nargs
  if type(a) == "table" then
    for _, k in ipairs(a) do
      if k == n then
        return true
      end
    end
    return false
  elseif a == -1 then
    return n >= (d.min_nargs or 0)
  end
  return a == n
end

---The function a call names, with n arguments: "aggregate" or "scalar" and its descriptor.
---An aggregate wins over a function of the same name (min(x) and min(x, y), as SQLite).
---@param name string as written
---@param n integer
---@return "aggregate"|"scalar", table
function Realm:find_function(name, n)
  local key = name:lower()
  local agg, fn = self.aggregates[key], self.functions[key]
  if agg and takes(agg, n) then
    return "aggregate", agg
  elseif fn and takes(fn, n) then
    return "scalar", fn
  elseif agg or fn then
    E.raise("ERROR", "wrong number of arguments to function %s()", name)
  end
  ---@diagnostic disable-next-line: missing-return (E.raise does not return)
  E.raise("ERROR", "no such function: %s", name)
end

---A collation by name (case-insensitive).
---@param name string
---@return table
function Realm:collation(name)
  local c = self.collations[name:lower()]
  if not c then
    E.raise("ERROR", "no such collation sequence: %s", name)
  end
  return c
end

---A command-line output mode (design 16.12: header, row, footer), or nil.
---@param name string
---@return table?
function Realm:mode(name)
  return self.modes[name:lower()]
end

-- An error raised by a function becomes an SQL error named after it (design 16.12).
local function rethrow(d, err)
  if type(err) == "table" then
    error(err, 0) -- already a flatql.Error
  end
  local msg = tostring(err):gsub("^[^:\n]*:%d+: ", "")
  E.raise("ERROR", "%s: %s", d.name, msg)
end

-- A value a function returned: built-in ones return flatql values, others Lua values
-- read as bound parameters are (design 13.7).
local function result(d, v)
  if v == nil then
    return NULL
  elseif d.trusted then
    return v
  end
  return T.fromlua(v)
end

---Call a scalar function with n arguments.
---@param d table the descriptor
---@param ctx table { types, name, collate? }
---@param args table
---@param n integer
---@return flatql.Value
function M.call(d, ctx, args, n)
  if d.returns_null_on_null then
    for i = 1, n do
      if args[i] == NULL then
        return NULL
      end
    end
  end
  if d.trusted then
    return result(d, d.fn(ctx, unpack(args, 1, n)))
  end
  local ok, v = pcall(d.fn, ctx, unpack(args, 1, n))
  if not ok then
    rethrow(d, v)
  end
  return result(d, v)
end

---Start an aggregate: its first state.
function M.init(d, ctx)
  if d.trusted then
    return d.init(ctx)
  end
  local ok, s = pcall(d.init, ctx)
  if not ok then
    rethrow(d, s)
  end
  return s
end

---One row of an aggregate: the new state, and whether this row is the one the aggregate
---chose (min and max: the row bare columns are read from, select.c).
function M.step(d, ctx, state, args, n)
  if d.trusted then
    return d.step(ctx, state, unpack(args, 1, n))
  end
  local ok, s = pcall(d.step, ctx, state, unpack(args, 1, n))
  if not ok then
    rethrow(d, s)
  end
  return s, false
end

---The result of an aggregate.
function M.final(d, ctx, state)
  if d.trusted then
    return result(d, d.final(ctx, state))
  end
  local ok, v = pcall(d.final, ctx, state)
  if not ok then
    rethrow(d, v)
  end
  return result(d, v)
end

return M
