-- Data types from extensions (design 16.10, 16.13; ARCHITECTURE.md#data-types): a column
-- declared with one (`v semver`, `price decimal(10, 2)`) stores its type's storage values,
-- each one checked and made canonical by the type's input when it is written or read; its
-- compare and key, when it has them, order and group its values as a collation does (one
-- named "type:<name>", which an index on the column records).
local M = {}

local E = require("flatql.error")
local T = require("flatql.types")

local NULL = T.NULL

-- "decimal(10, 2)" -> "decimal", { 10, 2 }; nil for a name that is not one identifier with
-- optional arguments (numbers or bare words).
local function parse(typename)
  local base, rest = typename:match("^%s*([%a_][%w_]*)%s*(.-)%s*$")
  if not base then
    return nil
  end
  local args = {}
  if rest ~= "" then
    local inner = rest:match("^%((.*)%)$")
    if not inner then
      return nil
    end
    for a in (inner .. ","):gmatch("%s*(.-)%s*,") do
      args[#args + 1] = tonumber(a) or a
    end
  end
  return base:lower(), args
end
M.parse = parse

-- The value input gave, as its storage type holds it.
local function stored(xt, v, raw)
  v = T.fromlua(v)
  local c = v == NULL and NULL or T.coerce(v, xt.affinity)
  if c == nil then
    E.raise(
      "MISMATCH",
      "%s: input gave %s value %s for %s, not %s",
      xt.name,
      T.typeof(v):upper(),
      tostring(T.totext(v)),
      tostring(T.totext(raw)),
      xt.affinity
    )
  end
  return c
end

-- An error from an extension's callback: "semver: message" (a flatql.Error as it is).
local function rethrow(xt, err, code)
  if type(err) == "table" then
    error(err, 0)
  end
  local msg = tostring(err):gsub("^[^:\n]*:%d+: ", "")
  E.raise(code or "MISMATCH", "%s: %s", xt.name, msg)
end

---The data type a declared type name names, or nil (not an enabled extension's type):
---{ name, d, params, affinity (its storage), coll (when it orders its values) }; with
---input(v) and to_text(v). Errors in its parameters are raised.
---@param realm table
---@param typename string?
---@return table?
function M.resolve(realm, typename)
  if not typename then
    return nil
  end
  local cache = realm.xtypes
  if not cache or cache.generation ~= realm.generation then
    cache = { generation = realm.generation, by = {} }
    realm.xtypes = cache
  end
  local xt = cache.by[typename]
  if xt ~= nil then
    return xt or nil
  end
  local base, args = parse(typename)
  local d = base and realm:type(base)
  if not d then
    cache.by[typename] = false
    return nil
  end
  ---@cast args -nil
  ---@cast base string
  local params = args
  if d.params then
    local ok, p = pcall(d.params, args)
    if not ok then
      rethrow({ name = base }, p, "ERROR")
    end
    params = p
  elseif #args > 0 then
    E.raise("ERROR", "type %s takes no parameters: %s", base, typename)
  end
  xt = { name = base, d = d, params = params, affinity = d.storage }
  if d.compare then
    xt.coll = M.collation(d, base)
  end
  local input, to_text = d.input, d.to_text
  function xt.input(v)
    if v == NULL then
      return NULL
    end
    local ok, r = pcall(input, v, params, {})
    if not ok then
      rethrow(xt, r)
    end
    if r == nil then
      E.raise("MISMATCH", "%s: not a value of the type: %s", base, tostring(T.totext(v)))
    end
    return stored(xt, r, v)
  end
  if to_text then
    function xt.to_text(v)
      if v == NULL then
        return NULL
      end
      local ok, r = pcall(to_text, v, params)
      if not ok then
        rethrow(xt, r, "ERROR")
      end
      return T.fromlua(r)
    end
  end
  cache.by[typename] = xt
  return xt
end

---A type's ordering as a collation, named "type:<name>" (for TEXT values, as collations
---are): its compare and key.
---@param d table
---@param name string
---@return table
function M.collation(d, name)
  local c = d.as_collation
  if not c then
    c = { name = "type:" .. name, compare = d.compare, key = d.key }
    d.as_collation = c
  end
  return c
end

---Whether a collation name is a type's ("type:semver"): the type's name.
---@param name string
---@return string?
function M.collation_type(name)
  return name:lower():match("^type:([%w_]+)$")
end

return M
