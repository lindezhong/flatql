-- XML validated against a schema (W3C XML Schema 1.0 Part 1; XQuery 1.0 3.13, "validate strict"):
-- xsd.lua's components, xsdmodel.lua's contents, xsdtype.lua's values. The tree is not changed:
-- what validation adds, default attributes and texts and the spaces a type takes away, is in the
-- result, a copy. The types it finds are not kept: XQuery sees untyped data afterwards.
local T = require("flatql.xsdtype")
local xsd = require("flatql.xsd")
local model = require("flatql.xsdmodel")

local M = {}

local key, uri_at = xsd.key, xsd.uri_at
local XSI = xsd.XSI_NS
local collapsed = require("flatql.xmlatomic").collapsed

-- Paths of identity constraints (3.11.6) ----------------------------------------------------------

---The steps of a selector's or a field's path: { { deep, { uri, name, attribute }, ... }, ... },
---one list for each part between "|"; name nil for *, uri nil for any namespace.
---@param path table { text, uri_of }
---@param field boolean? it may end in an attribute
---@return table[]
function M.path(path, field)
  local function wrong()
    T.wrong('"%s" is no path of a %s', path.text, field and "field" or "selector")
  end
  local out = {}
  for part in (path.text .. "|"):gmatch("([^|]*)|") do
    local steps = {}
    part = part:gsub("%s+", "")
    local rest = part:match("^%.//(.*)$")
    if rest then
      steps.deep, part = true, rest
    end
    if part == "" or part:find("//") or part:sub(-1) == "/" or part:sub(1, 1) == "/" then
      wrong()
    end
    for step in part:gmatch("[^/]+") do
      if #steps > 0 and steps[#steps].attribute then
        wrong()
      end
      local name = step:gsub("^child::", ""):gsub("^attribute::", "@")
      local attribute = name:sub(1, 1) == "@"
      name = attribute and name:sub(2) or name
      if attribute and not field then
        wrong()
      elseif name ~= "." or attribute then
        local prefix, own = name:match("^([^:]+):([^:]+)$")
        own = own or name
        local x = { attribute = attribute or nil, uri = "" }
        local ncname = require("flatql.xmlparse").ncname
        if own ~= "*" then
          x.name = own
        elseif not prefix then
          x.uri = nil
        end
        if own ~= "*" and not ncname(own) or prefix and not ncname(prefix) then
          wrong()
        elseif prefix then
          x.uri = path.uri_of(prefix)
          if not x.uri then
            wrong()
          end
        end
        steps[#steps + 1] = x
      end
    end
    out[#out + 1] = steps
  end
  return out
end

-- Validation --------------------------------------------------------------------------------------

local function fail(fmt, ...)
  error({ invalid = select("#", ...) > 0 and fmt:format(...) or fmt }, 0)
end

local function text_of(node)
  local out = {}
  for _, c in ipairs(node.children) do
    if c.kind == "text" then
      out[#out + 1] = c.value
    end
  end
  return table.concat(out)
end

local function xsi(node, name)
  for _, a in ipairs(node.attrs) do
    if a.uri == XSI and a.name == name then
      return a.value
    end
  end
end

local XSI_NAMES = {
  type = true,
  ["nil"] = true,
  schemaLocation = true,
  noNamespaceSchemaLocation = true,
}

-- A text as a value of a type, its ID and references to others noted.
local function value(cx, node, t, s, what)
  local v, why = T.read(t, s, function(prefix)
    return uri_at(node, prefix)
  end)
  if not v then
    fail("%s: %s", what, why)
  end
  ---@cast v -nil
  for _, x in ipairs(v.kind == "list" and v or { v }) do
    if T.is(x, "ID") then
      if cx.ids[x.v] then
        cx.twice = cx.twice or x.v
      end
      cx.ids[x.v] = true
    elseif T.is(x, "IDREF") then
      cx.refs[#cx.refs + 1] = x.v
    end
  end
  return v
end

-- What the spaces of a text become by its type: noted when that changes it.
local function spaces(t, s)
  if t.space == "collapse" then
    return collapsed(s)
  elseif t.space == "replace" then
    return (s:gsub("[\t\r\n]", " "))
  end
  return s
end

local function same(t, v, fixed, uri_of)
  local w = T.read(t, fixed, uri_of)
  return w ~= nil and T.key(v) == T.key(w)
end

local element -- below

local function attributes(cx, node, t)
  local seen = {}
  local uses = t.attributes or {}
  for _, a in ipairs(node.attrs) do
    local uri = a.uri or ""
    if not (uri == XSI and XSI_NAMES[a.name]) then
      local k = key(uri, a.name)
      local what = ('attribute "%s" of the element "%s"'):format(a.name, node.name)
      local use, decl = uses[k], nil
      seen[k] = true
      if use then
        decl = use.decl
      elseif t.any and xsd.allows(t.any, uri) then
        decl = cx.S.attributes[k]
        if t.any.process == "skip" then
          decl = nil
        elseif not decl and t.any.process == "strict" then
          fail("%s: it is not declared", what)
        end
      else
        fail("%s: it is not allowed", what)
      end
      if decl then
        local v = value(cx, node, decl.type, a.value, what)
        local by = use or decl
        if by.fixed and not same(decl.type, v, by.fixed, by.uri_of) then
          fail('%s: its value is fixed as "%s"', what, by.fixed)
        end
        cx.values[a] = T.key(v)
        local s = spaces(decl.type, a.value)
        if s ~= a.value then
          cx.texts[a], cx.changed = s, true
        end
      end
    end
  end
  for k, use in pairs(uses) do
    if use and not seen[k] then
      local s = use.default or use.fixed
      if use.required then
        fail('element "%s": it has no attribute "%s"', node.name, use.decl.name)
      elseif s then
        local a = { kind = "attribute", name = use.decl.name, value = s, parent = node }
        a.uri = use.decl.uri ~= "" and use.decl.uri or nil
        a.value = spaces(use.decl.type, s)
        local v = T.read(use.decl.type, s, use.uri_of)
        cx.values[a] = v and T.key(v)
        cx.added[node] = cx.added[node] or {}
        table.insert(cx.added[node], a)
        cx.changed = true
      end
    end
  end
  if cx.added[node] then
    table.sort(cx.added[node], function(a, b)
      return key(a.uri, a.name) < key(b.uri, b.name)
    end)
  end
end

-- The nodes a path leads to from an element.
local function select_nodes(cx, node, paths)
  local out, seen = {}, {}
  local function matches(step, x)
    return (not step.name or step.name == x.name) and (not step.uri or step.uri == (x.uri or ""))
  end
  local function walk(x, steps, i)
    local step = steps[i]
    if not step then
      if not seen[x] then
        seen[x] = true
        out[#out + 1] = x
      end
    elseif step.attribute then
      for _, list in ipairs({ x.attrs, cx.added[x] or {} }) do
        for _, a in ipairs(list) do
          if matches(step, a) then
            walk(a, steps, i + 1)
          end
        end
      end
    else
      for _, c in ipairs(x.children) do
        if c.kind == "element" and matches(step, c) then
          walk(c, steps, i + 1)
        end
      end
    end
  end
  local function deep(x, steps)
    walk(x, steps, 1)
    for _, c in ipairs(x.children) do
      if c.kind == "element" then
        deep(c, steps)
      end
    end
  end
  for _, steps in ipairs(paths) do
    if steps.deep then
      deep(node, steps)
    else
      walk(node, steps, 1)
    end
  end
  return out
end

-- An element's keys: tables = { [constraint] = { [values] = true } }, with those of what is in it.
local function constraints(cx, node, decl, tables)
  for _, k in ipairs(decl.constraints) do
    local own = {}
    for _, x in ipairs(select_nodes(cx, node, k.selector.steps)) do
      local parts = {}
      for i, f in ipairs(k.fields) do
        local found = select_nodes(cx, x, f.steps)
        if #found > 1 then
          fail('constraint "%s": the field "%s" has several nodes', k.name, f.text)
        end
        local v = found[1] and cx.values[found[1]]
        if not v and found[1] and not cx.nils[found[1]] then
          fail('constraint "%s": the field "%s" has no simple type', k.name, f.text)
        end
        parts[i] = v and #v .. ":" .. v
      end
      local whole = true
      for i = 1, #k.fields do
        whole = whole and parts[i] ~= nil
      end
      if whole then
        local s = table.concat(parts, " ")
        if k.kind ~= "keyref" and own[s] then
          fail('constraint "%s": two elements "%s" have the same value', k.name, x.name)
        end
        own[s] = x
      elseif k.kind == "key" then
        fail('constraint "%s": an element "%s" has no value', k.name, x.name)
      end
    end
    if k.kind == "keyref" then
      own.check = k
      tables.refs = tables.refs or {}
      table.insert(tables.refs, own)
    else
      tables[k] = own
    end
  end
  for _, own in ipairs(tables.refs or {}) do
    local k = own.check
    own.check = nil
    for s, x in pairs(own) do
      if not (tables[k.refer] and tables[k.refer][s]) then
        fail('constraint "%s": an element "%s" refers to nothing', k.name, x.name)
      end
    end
  end
  tables.refs = nil
end

local function machine_of(cx, t)
  if not t.machine then
    t.machine = model.compile(t.particle, cx.S)
  end
  return t.machine
end

local function content(cx, node, t, tables)
  local m = machine_of(cx, t)
  local state = "start"
  for _, c in ipairs(node.children) do
    if c.kind == "text" and not t.mixed and c.value:find("[^ \t\r\n]") then
      fail('element "%s": it has a text, but only elements are allowed', node.name)
    elseif c.kind == "element" then
      local next_state, decl, wild = model.step(m, state, c.uri or "", c.name)
      if not next_state then
        local names = model.expected(m, state)
        fail(
          'element "%s": "%s" cannot be there%s',
          node.name,
          c.name,
          #names > 0 and ", but: " .. table.concat(names, ", ") or ""
        )
      end
      state = next_state
      if decl then
        element(cx, c, decl, tables)
      elseif wild and wild.process ~= "skip" then
        decl = cx.S.elements[key(c.uri, c.name)]
        if decl or wild.process == "strict" or xsi(c, "type") then
          element(cx, c, decl, tables)
        else
          element(cx, c, nil, tables, true)
        end
      end
    end
  end
  if not model.final(m, state) then
    fail(
      'element "%s": its content ends before: %s',
      node.name,
      table.concat(model.expected(m, state), ", ")
    )
  end
end

local function type_named(cx, node, s)
  s = collapsed(s)
  local prefix, name = s:match("^([^:]*):(.*)$")
  local uri = uri_at(node, prefix or "")
  name = name or s
  local t = cx.S.types[key(uri, name)]
  if not t and uri == T.NS and not (prefix and not uri) then
    t = name == "anyType" and xsd.ANY_TYPE or T.BUILTIN[name]
  end
  if not t then
    fail('element "%s": there is no type "%s"', node.name, s)
  end
  return t
end

local NONE = {}

-- lax: an element without a declaration is taken as one of any type.
function element(cx, node, decl, up, lax)
  if not decl and not lax and not xsi(node, "type") then
    fail('element "%s": it is not declared', node.name)
  elseif decl and decl.abstract then
    fail('element "%s": it is abstract', node.name)
  end
  local t = decl and decl.type or xsd.ANY_TYPE
  local named = xsi(node, "type")
  if named then
    local other = type_named(cx, node, named)
    local blocked = {}
    for _, set in ipairs({ decl and decl.block or NONE, t.block or NONE }) do
      for how in pairs(set) do
        blocked[how] = true
      end
    end
    if not xsd.derives(other, t, blocked) then
      fail('element "%s": the type "%s" is not derived from its own', node.name, collapsed(named))
    end
    t = other
  end
  if t.abstract then
    fail('element "%s": its type is abstract', node.name)
  end
  local tables = {}
  local empty = true
  for _, c in ipairs(node.children) do
    empty = empty and c.kind ~= "text" and c.kind ~= "element"
  end
  local is_nil = xsi(node, "nil")
  if is_nil then
    is_nil = collapsed(is_nil)
    if decl and not decl.nillable then
      fail('element "%s": it cannot be nil', node.name)
    elseif is_nil ~= "true" and is_nil ~= "1" and is_nil ~= "false" and is_nil ~= "0" then
      fail('element "%s": xsi:nil is no boolean', node.name)
    end
    is_nil = is_nil == "true" or is_nil == "1"
  end
  attributes(cx, node, t)
  local simple = t.simple and t or t.content
  if is_nil then
    if not empty then
      fail('element "%s": it is nil, but not empty', node.name)
    elseif decl and decl.fixed then
      fail('element "%s": it is nil, but its value is fixed', node.name)
    end
    cx.nils[node] = true
  else
    local given = decl and (decl.default or decl.fixed)
    if empty and given and (simple or t.mixed) then
      cx.changed = true
      cx.texts[node] = simple and spaces(simple, given) or given
      if simple then
        local v = T.read(simple, given, decl.uri_of)
        if not v then
          fail('element "%s": its default is no value of its type', node.name)
        end
        ---@cast v -nil
        cx.values[node] = T.key(v)
      end
    elseif simple then
      for _, c in ipairs(node.children) do
        if c.kind == "element" then
          fail('element "%s": its content is a value, but it has elements', node.name)
        end
      end
      local s = text_of(node)
      local v = value(cx, node, simple, s, ('element "%s"'):format(node.name))
      if decl and decl.fixed and not same(simple, v, decl.fixed, decl.uri_of) then
        fail('element "%s": its value is fixed as "%s"', node.name, decl.fixed)
      end
      cx.values[node] = T.key(v)
      local short = spaces(simple, s)
      if short ~= s then
        cx.texts[node], cx.changed = short, true
      end
    else
      content(cx, node, t, tables)
      if decl and decl.fixed then
        for _, c in ipairs(node.children) do
          if c.kind == "element" then
            fail('element "%s": its value is fixed as "%s"', node.name, decl.fixed)
          end
        end
        if text_of(node) ~= decl.fixed then
          fail('element "%s": its value is fixed as "%s"', node.name, decl.fixed)
        end
      end
    end
  end
  if decl then
    constraints(cx, node, decl, tables)
  end
  if up then
    for k, own in pairs(tables) do
      up[k] = up[k] or {}
      for s, x in pairs(own) do
        up[k][s] = up[k][s] or x
      end
    end
  end
end

-- A copy with what validation adds.
local function changed(cx, node, parent)
  local x = {}
  for k, v in pairs(node) do
    x[k] = v
  end
  x.parent = parent
  if node.attrs then
    x.attrs = {}
    for _, list in ipairs({ node.attrs, cx.added[node] or {} }) do
      for _, a in ipairs(list) do
        local b = {}
        for k, v in pairs(a) do
          b[k] = v
        end
        b.parent, b.value = x, cx.texts[a] or a.value
        x.attrs[#x.attrs + 1] = b
      end
    end
  end
  if node.children then
    x.children = {}
    local s = cx.texts[node]
    if s and s ~= "" then
      x.children[1] = { kind = "text", value = s, parent = x }
    end
    for _, c in ipairs(node.children) do
      if not (s and c.kind == "text") then
        x.children[#x.children + 1] = changed(cx, c, x)
      end
    end
  end
  return x
end

---An element, or a document with one, against a schema: the node as it was, or a copy with what
---validation adds; nil and why when it is not valid. Only a document's IDs are looked at.
---@param S table
---@param node table
---@return table?, string?
function M.validate(S, node)
  local cx = {
    S = S,
    ids = {},
    refs = {},
    values = {},
    nils = {},
    texts = {},
    added = {},
  }
  local ok, e = pcall(function()
    if node.kind == "element" then
      return element(cx, node, S.elements[key(node.uri, node.name)])
    end
    for _, c in ipairs(node.children) do
      if c.kind == "element" then
        element(cx, c, S.elements[key(c.uri, c.name)])
      end
    end
    if cx.twice then
      fail('the ID "%s" is there twice', cx.twice)
    end
    for _, id in ipairs(cx.refs) do
      if not cx.ids[id] then
        fail('there is no ID "%s"', id)
      end
    end
  end)
  if not ok then
    if type(e) == "table" and e.invalid then
      return nil, e.invalid
    end
    error(e, 0)
  end
  return cx.changed and changed(cx, node, nil) or node
end

return M
