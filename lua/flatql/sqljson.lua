-- SQL/JSON (ISO/IEC 9075-2:2023 6.33 to 6.37, 8.23, 10.14): what the standard's syntax calls
-- (parsejson.lua makes the nodes, their std naming a descriptor here, their clauses in
-- ctx.opts). The results are PostgreSQL's (json.c, jsonfuncs.c, execExprInterp.c), written
-- as flatql writes JSON.
--
-- Clauses (opts): fmt { [argument] = true } its text is JSON (FORMAT JSON), not a string;
-- absent (ABSENT ON NULL), unique (WITH UNIQUE KEYS), type (IS JSON's).
local E = require("flatql.error")
local T = require("flatql.types")
local json = require("flatql.json")
local jsonvalue = require("flatql.jsonvalue")

local NULL = T.NULL

local M = {}

-- A text (or a blob's bytes) read as JSON, as a JSON value; another value as it is.
local function read_json(v)
  if type(v) == "string" or T.is_blob(v) then
    local j = T.parse_json(type(v) == "string" and v or v.s)
    if not j then
      E.raise("ERROR", "invalid input syntax for type json")
    end
    return j
  end
  return v
end
M.read_json = read_json

-- A value as JSON text: NULL is null, with format its text read as JSON.
local function value_text(v, format)
  return json.value_text(format and read_json(v) or v)
end

---A key's text (json.c datum_to_json_internal, key_scalar).
---@param k flatql.Value
---@return string
local function key_text(k)
  if k == NULL then
    E.raise("ERROR", "null value not allowed for object key")
  elseif T.is_json(k) then
    E.raise("ERROR", "key value must be scalar, not array, composite, or json")
  elseif type(k) == "boolean" then
    return k and "true" or "false"
  end
  return T.totext(k) --[[@as string]]
end

local function duplicate(k)
  E.raise("ERROR", "duplicate JSON object key value: %s", json.quote(k))
end

-- JSON_OBJECT(k VALUE v, ... [NULL | ABSENT ON NULL] [WITH | WITHOUT UNIQUE KEYS]). A key
-- whose value is left out counts among the unique ones (json_build_object_worker).
M.json_object = {
  name = "json_object",
  nargs = -1,
  deterministic = true,
  trusted = true,
  affinity = "json",
  fn = function(ctx, ...)
    local o, args = ctx.opts, { ... }
    local out, seen = {}, {}
    for i = 1, select("#", ...), 2 do
      local k, v = key_text(args[i]), args[i + 1]
      if o.unique and seen[k] then
        duplicate(k)
      end
      seen[k] = true
      if not (o.absent and v == NULL) then
        out[#out + 1] = json.quote(k) .. ":" .. value_text(v, o.fmt and o.fmt[i + 1])
      end
    end
    return T.json("{" .. table.concat(out, ",") .. "}")
  end,
}

-- JSON_ARRAY(v, ... [NULL | ABSENT ON NULL]) with one of its clauses (functions/json_array.lua
-- without).
M.json_array = {
  name = "json_array",
  nargs = -1,
  deterministic = true,
  trusted = true,
  affinity = "json",
  fn = function(ctx, ...)
    local o, out = ctx.opts, {}
    for i = 1, select("#", ...) do
      local v = (select(i, ...))
      if not (o.absent and v == NULL) then
        out[#out + 1] = value_text(v, o.fmt and o.fmt[i])
      end
    end
    return T.json("[" .. table.concat(out, ",") .. "]")
  end,
}

-- JSON(x [FORMAT JSON] [WITH | WITHOUT UNIQUE KEYS]) with one of its clauses (json(x), the
-- function, without).
M.json = {
  name = "json",
  nargs = 1,
  deterministic = true,
  returns_null_on_null = true,
  trusted = true,
  affinity = "json",
  fn = function(ctx, x)
    if ctx.opts.unique then
      local text = T.is_blob(x) and x.s or T.totext(x) --[[@as string]]
      local tree, _, dup = jsonvalue.parse(text)
      if tree and dup then
        duplicate(dup)
      end
    end
    return json.remove(read_json(x))
  end,
}

-- JSON_SCALAR(x): an SQL value as a JSON one, NULL for NULL.
M.json_scalar = {
  name = "json_scalar",
  nargs = 1,
  deterministic = true,
  returns_null_on_null = true,
  trusted = true,
  affinity = "json",
  fn = function(_, x)
    return T.json(json.value_text(x))
  end,
}

-- JSON_SERIALIZE(x [FORMAT JSON] [RETURNING t]): the text of JSON, as written.
M.json_serialize = {
  name = "json_serialize",
  nargs = 1,
  deterministic = true,
  returns_null_on_null = true,
  trusted = true,
  fn = function(_, x)
    local v = read_json(x)
    return T.is_json(v) and v.s or json.value_text(v)
  end,
}

local KIND = { object = { o = true }, array = { a = true } }
KIND.scalar = { s = true, n = true, b = true, z = true }

-- x IS [NOT] JSON [VALUE | OBJECT | ARRAY | SCALAR] [WITH | WITHOUT UNIQUE KEYS]
-- (execExprInterp.c ExecEvalJsonIsPredicate): text by RFC 8259's grammar, without the
-- comments and trailing commas a JSON value's text may have; NULL for NULL.
M.is_json = {
  name = "is json",
  nargs = 1,
  deterministic = true,
  returns_null_on_null = true,
  trusted = true,
  fn = function(ctx, x)
    local o = ctx.opts
    local tree, dup, _
    if T.is_json(x) then
      tree = T.json_tree(x)
      if o.unique then
        _, _, dup = jsonvalue.parse(x.s)
      end
    elseif type(x) == "string" or T.is_blob(x) then
      tree, _, dup = jsonvalue.parse(type(x) == "string" and x or x.s, true)
    else
      E.raise("ERROR", "cannot use type %s in IS JSON predicate", T.type_name(x))
    end
    local yes = tree ~= nil
      and (not o.type or KIND[o.type][tree.t] == true)
      and not (o.unique and dup ~= nil)
    return yes ~= (o.negated == true) and 1 or 0
  end,
}

-- The aggregates' (aggregates/json_objectagg.lua, json_arrayagg.lua).
M.key_text, M.value_text, M.duplicate = key_text, value_text, duplicate

return M
