-- SQL/JSON (ISO/IEC 9075-2:2023 6.33 to 6.37, 8.23, 10.14): what the standard's syntax calls
-- (parsejson.lua makes the nodes, their std naming a descriptor here, their clauses in
-- ctx.opts). The results are PostgreSQL's (json.c, jsonfuncs.c, execExprInterp.c), written
-- as flatql writes JSON.
--
-- Clauses (opts): fmt { [argument] = true } its text is JSON (FORMAT JSON), not a string;
-- absent (ABSENT ON NULL), unique (WITH UNIQUE KEYS), type (IS JSON's); the query
-- functions': build, below. Their paths are run by jsonpath.lua.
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

-- Query functions -----------------------------------------------------------------------

local jsonpath = require("flatql.jsonpath")

-- The document of a query function: a tree, or nil for a text that is not JSON. The last
-- texts' trees are kept: a row's several functions read the same one.
local texts, trees, at = {}, {}, 0
local function document(v)
  if T.is_json(v) then
    return T.json_tree(v)
  elseif type(v) == "string" or T.is_blob(v) then
    local text = type(v) == "string" and v or v.s
    for i = 1, 4 do
      if texts[i] == text then
        return trees[i]
      end
    end
    local tree = jsonvalue.parse(text)
    if tree then
      at = at % 4 + 1
      texts[at], trees[at] = text, tree
    end
    return tree
  end
  return T.json_tree(T.coerce(v, "JSON"))
end

-- An SQL value as an item: what PASSING gives a path (JsonItemFromDatum).
local function item_of(v)
  if v == NULL then
    return { t = "z" }
  elseif T.is_json(v) then
    return T.json_tree(v)
  elseif type(v) == "string" then
    return { t = "s", v = v }
  elseif T.is_datetime(v) and v.k ~= "interval" and v.d ~= math.huge and v.d ~= -math.huge then
    return jsonpath.datetime_item(v)
  end
  return jsonvalue.parse(json.value_text(v)) --[[@as table]]
end

local function cannot(what, conv)
  E.raise("MISMATCH", "cannot convert %s to the type %s", what, conv.name)
end

-- A scalar item (or a text) as a value of the RETURNING type: read from its text.
local function scalar(item, conv)
  local decl = conv.decl
  local v = jsonpath.text(item)
  if item.t == "b" and decl ~= "BOOLEAN" then
    v = item.v and "t" or "f" -- (PostgreSQL's boolout)
  end
  ---@cast v string
  local out
  if decl == "BOOLEAN" then
    out = jsonpath.parse_boolean(v)
  elseif decl == "BLOB" then
    out = T.blob(v)
  else
    out = T.coerce(v, decl)
  end
  if out == nil then
    cannot('"' .. v .. '"', conv)
  end
  return conv.finish(out)
end

-- The items as JSON has them: a date or time is a string.
local function plain(items)
  for i = 1, items.n do
    if items[i].t == "d" then
      items[i] = { t = "s", v = jsonpath.datetime_json(items[i]) }
    end
  end
  return items
end

-- JSON_VALUE's one item as a value.
local function value_result(items, conv, _, column)
  local item = conv.decl == "JSON" and plain(items)[1] or items[1]
  if items.n > 1 or item.t == "a" or item.t == "o" then
    E.raise(
      "ERROR",
      "the JSON path %s must give a single scalar item",
      column and ('of column "%s"'):format(column) or "in JSON_VALUE"
    )
  elseif item.t == "z" then
    return conv.finish(NULL)
  elseif conv.decl == "JSON" then
    return conv.finish(T.json(jsonvalue.encode(item), item))
  end
  return scalar(item, conv)
end

-- JSON_QUERY's items as a value: one, or an array of them (WITH WRAPPER).
local function query_result(items, conv, o, column)
  local item = plain(items)[1]
  if o.wrapper == "with" or (o.wrapper == "conditional" and items.n > 1) then
    item = { t = "a", n = items.n }
    for i = 1, items.n do
      item[i] = items[i]
    end
  elseif items.n > 1 then
    E.raise(
      "ERROR",
      "the JSON path %s must give a single item when no wrapper is requested",
      column and ('of column "%s"'):format(column) or "in JSON_QUERY"
    )
  end
  local decl = conv.decl
  local bare = o.omit_quotes and item.t == "s"
  if decl == "JSON" then
    return conv.finish(bare and read_json(item.v) or T.json(jsonvalue.encode(item), item))
  elseif decl == "TEXT" or decl == "BLOB" then
    local text = bare and item.v or jsonvalue.encode(item)
    return conv.finish(decl == "BLOB" and T.blob(text) or text)
  elseif item.t == "z" then
    return conv.finish(NULL)
  elseif item.t == "a" or item.t == "o" then
    cannot(item.t == "a" and "a JSON array" or "a JSON object", conv)
  elseif item.t == "s" and not bare then
    cannot("the JSON string " .. jsonvalue.encode(item), conv) -- (its quotes are kept)
  end
  return scalar(item, conv)
end

-- A value a clause gives (NULL | EMPTY ... | DEFAULT v ON ...), of the RETURNING type.
local function given(behavior, fs, row, conv, clause)
  local kind = behavior.kind
  local v = NULL ---@type any
  if kind == "default" then
    v = fs[behavior.arg](row)
  elseif kind == "empty" then
    v = "[]"
  elseif kind == "empty object" then
    v = "{}"
  end
  if v == NULL then
    return conv.finish(NULL)
  end
  local out
  if conv.decl == "BLOB" and type(v) == "string" then
    out = T.blob(v)
  elseif conv.decl == "ANY" then
    out = v
  else
    local ok, r = pcall(T.coerce, v, conv.decl)
    out = ok and r or nil
    if ok and r == false then
      out = false
    end
  end
  if out == nil then
    E.raise("MISMATCH", "could not coerce the %s expression to the type %s", clause, conv.name)
  end
  return conv.finish(out)
end

local NULL_ON = { kind = "null" }

---What a query function computes for a row (ExecEvalJsonExprPath): fs its arguments (the
---document, the path, PASSING's values, the DEFAULTs), o its clauses (parsejson.lua): names,
---on_empty, on_error { kind, arg? }, wrapper, omit_quotes, column (JSON_TABLE's); conv the
---RETURNING type (planner.lua returning).
---@param result function? the items as a value; nil for JSON_EXISTS
local function build(result)
  return function(fs, o, conv)
    local names = o.names or {}
    local on_error, on_empty = o.on_error, o.on_empty
    -- The PASSING value a path's name is: as written, else an unquoted one in any case.
    local function find(name)
      for i, n in ipairs(names) do
        if n.name == name then
          return i
        end
      end
      for i, n in ipairs(names) do
        if not n.quoted and n.name:lower() == name:lower() then
          return i
        end
      end
      return nil
    end
    local checked
    local function failed(row)
      if not result then
        local kind = on_error and on_error.kind or "false"
        return kind == "true" and 1 or kind == "false" and 0 or NULL
      end
      return given(on_error or NULL_ON, fs, row, conv, "ON ERROR")
    end
    local throw = on_error ~= nil and on_error.kind == "error"
    return function(row)
      local doc, text = fs[1](row), fs[2](row)
      if doc == NULL or text == NULL then
        return result and conv.finish(NULL) or NULL
      end
      local path = jsonpath.parse(T.totext(text) --[[@as string]])
      if path ~= checked then
        for _, name in ipairs(path.vars) do
          if not find(name) then
            E.raise("ERROR", 'could not find the JSON path variable "%s"', name)
          end
        end
        checked = path
      end
      local tree = document(doc)
      if not tree then
        if throw then
          E.raise("ERROR", "invalid input syntax for type json")
        end
        return failed(row)
      end
      local values = {}
      local function vars(name)
        local i = find(name) --[[@as integer]]
        values[i] = values[i] or item_of(fs[i + 2](row))
        return values[i]
      end
      local found = jsonpath.run(path, tree, vars, throw, result ~= nil)
      if found == nil then
        return failed(row)
      elseif not result then
        return found and 1 or 0
      end
      ---@cast found table
      if found.n == 0 then
        local clause = on_empty or NULL_ON
        if clause.kind == "error" then
          E.raise(
            "ERROR",
            "no SQL/JSON item found for the path%s",
            o.column and (' of column "%s"'):format(o.column) or ""
          )
        end
        return given(clause, fs, row, conv, "ON EMPTY")
      elseif throw then
        return result(found, conv, o, o.column)
      end
      local ok, v = pcall(result, found, conv, o, o.column)
      if ok then
        return v
      elseif not E.is(v) then
        error(v, 0)
      end
      return failed(row)
    end
  end
end

local function query(name, result)
  return { name = name, nargs = -1, deterministic = true, trusted = true, build = build(result) }
end

-- JSON_EXISTS(json, path [PASSING ...] [b ON ERROR]): 1 or 0, as flatql's predicates.
M.json_exists = query("json_exists", nil)
-- JSON_VALUE(json, path [PASSING ...] [RETURNING t] [b ON EMPTY] [b ON ERROR]): a scalar as
-- text, or as t.
M.json_value = query("json_value", value_result)
-- JSON_QUERY(json, path [PASSING ...] [RETURNING t] [wrapper] [quotes] [b ON EMPTY]
-- [b ON ERROR]): JSON.
M.json_query = query("json_query", query_result)

-- The aggregates' (aggregates/json_objectagg.lua, json_arrayagg.lua).
M.key_text, M.value_text, M.duplicate = key_text, value_text, duplicate

return M
