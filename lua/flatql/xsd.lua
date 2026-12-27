-- XML Schema documents to components (W3C XML Schema 1.0 Part 1). A schema is
--   target      its namespace, "" for none
--   elements, types, attributes, groups, attribute_groups    the global ones, by key(uri, name)
--   members     of a head of a substitution group, by its key: the declarations, all below it
--   namespaces  { [uri] = true }, those of its global elements and of its target
-- An element declaration: { name, uri, global, type, nillable, abstract, default, fixed, block,
-- constraints = { { kind, name, selector, fields, refer } } }. A simple type is xsdtype.lua's. A
-- complex one: { complex, name, uri, base, method = "extension" or "restriction", mixed, abstract,
-- block, final, attributes = { [key] = { decl, required, default, fixed } }, any (a wildcard),
-- content = the simple type of its content, particle = { kind, min, max, ... } }, the kinds being
-- "element" (decl), "any" (wild), "sequence", "choice" and "all" (items). A wildcard: { process
-- } with any = true, no = uri (all but it and none) or set = { [uri] = true }.
--
-- Nothing is fetched: an import or an include is of a schema registered before. xs:redefine is not
-- supported. A document is taken to be valid against the schema for schemas (xsdcheck.lua looks).
local T = require("flatql.xsdtype")
local model = require("flatql.xsdmodel")

local M = {}

local NS = T.NS
local wrong = T.wrong
local collapsed = require("flatql.xmlatomic").collapsed

M.XSI_NS = "http://www.w3.org/2001/XMLSchema-instance"

local MAX = 4294967295 -- of an occurrence, as many as one can ask for

---The key of a global component.
---@param uri string?
---@param name string
---@return string
local function key(uri, name)
  return (uri or "") .. "}" .. name
end
M.key = key

-- The tree of the document --------------------------------------------------------------------

local function attr(node, name)
  for _, a in ipairs(node.attrs) do
    if a.name == name and not a.uri then
      return a.value
    end
  end
end

local function word(node, name)
  local v = attr(node, name)
  return v and collapsed(v)
end

local function truth(node, name)
  local v = word(node, name)
  return v == "true" or v == "1"
end

-- The next of the elements in one, annotations left out.
local function parts(node)
  local out = {}
  for _, c in ipairs(node.children) do
    if c.kind == "element" and c.uri == NS and c.name ~= "annotation" then
      out[#out + 1] = c
    end
  end
  return out
end

---The namespace of a prefix where a node is: "" the default one's; nil when it has none.
---@param node table
---@param prefix string
---@return string?
local function uri_at(node, prefix)
  if prefix == "xml" then
    return require("flatql.xmlparse").XML_NS
  end
  while node do
    for _, d in ipairs(node.decls or {}) do
      if (d[1] or "") == prefix then
        return d[2] ~= "" and d[2] or nil
      end
    end
    node = node.parent
  end
  return nil
end
M.uri_at = uri_at

-- Wildcards -------------------------------------------------------------------------------------

---Whether a wildcard takes a namespace, "" being none.
---@param w table
---@param uri string
---@return boolean
function M.allows(w, uri)
  if w.any then
    return true
  elseif w.set then
    return w.set[uri] == true
  end
  return uri ~= "" and uri ~= w.no
end
local allows = M.allows

local function set_of(a, test)
  local set = {}
  for uri in pairs(a) do
    set[uri] = test(uri) or nil
  end
  return set
end

-- Both of two wildcards (3.10.6), with the process of the first.
local function both(a, b)
  if a.any then
    return { process = a.process, any = b.any, no = b.no, set = b.set }
  elseif b.any then
    return a
  elseif a.set or b.set then
    local one, other = a.set and a or b, a.set and b or a
    return {
      process = a.process,
      set = set_of(one.set, function(uri)
        return allows(other, uri)
      end),
    }
  elseif a.no == b.no or b.no == "" then
    return a
  elseif a.no == "" then
    return { process = a.process, no = b.no }
  end
  return wrong("the wildcards of attributes have no common part that can be said")
end

-- Either of two wildcards (3.10.6), with the process of the first.
local function either(a, b)
  if a.any or b.any then
    return { process = a.process, any = true }
  elseif a.set and b.set then
    local set = set_of(a.set, function()
      return true
    end)
    for uri in pairs(b.set) do
      set[uri] = true
    end
    return { process = a.process, set = set }
  elseif a.no and b.no then
    return { process = a.process, no = a.no == b.no and a.no or "" }
  end
  local no, set = a.no or b.no, a.set or b.set
  if no ~= "" and set[no] and set[""] then
    return { process = a.process, any = true }
  elseif no ~= "" and set[""] then
    return wrong("the wildcards of attributes cannot be put together")
  elseif set[no] or no == "" and set[""] then
    return no == "" and { process = a.process, any = true } or { process = a.process, no = "" }
  end
  return { process = a.process, no = no }
end

-- Whether a wildcard is within another (3.10.6).
local function within(a, b)
  if b.any then
    return true
  elseif a.any then
    return false
  elseif a.set then
    for uri in pairs(a.set) do
      if not allows(b, uri) then
        return false
      end
    end
    return true
  end
  return b.no ~= nil and (b.no == a.no or b.no == "")
end
M.within = within

-- Reading -----------------------------------------------------------------------------------------

local STRENGTH = { skip = 1, lax = 2, strict = 3 }

-- xs:anyType: anything.
local ANY_WILD = { process = "lax", any = true }
local any_type = {
  complex = true,
  name = "anyType",
  uri = NS,
  mixed = true,
  method = "restriction",
  attributes = {},
  any = ANY_WILD,
  particle = {
    kind = "sequence",
    min = 1,
    max = 1,
    items = { { kind = "any", wild = ANY_WILD, min = 0, max = MAX } },
  },
}
any_type.base = any_type
M.ANY_TYPE = any_type

-- What a block or a final attribute has: { [what] = true }.
local function derivations(node, name, default)
  local v = word(node, name) or default or ""
  local out = {}
  for w in v:gmatch("%S+") do
    if w == "#all" then
      out = { extension = true, restriction = true, substitution = true, list = true, union = true }
    else
      out[w] = true
    end
  end
  return out
end

---Whether a type is another one or derived from it, by nothing a set forbids (3.4.6, 3.14.6).
---@param t table
---@param from table
---@param blocked table<string, boolean>?
---@return boolean
function M.derives(t, from, blocked)
  if t == from then
    return true
  elseif t.simple then
    if blocked and blocked.restriction then
      return false
    end
    return from == any_type or from.simple == true and T.derived(t, from)
  elseif t == any_type or blocked and blocked[t.method] then
    return false
  end
  return M.derives(t.base, from, blocked)
end

---A schema document as components.
---@param doc table its tree
---@param known fun(uri: string?, location: string?): table? a registered schema, of a namespace
---  (an import's), else of a location (an include's)
---@param permanent boolean? it is one that is always registered
---@return table
function M.read(doc, known, permanent)
  local root
  for _, c in ipairs(doc.children) do
    root = c.kind == "element" and c or root
  end
  if root.uri ~= NS or root.name ~= "schema" then
    wrong("the document is no xs:schema")
  end
  local target = word(root, "targetNamespace") or ""
  local S = {
    target = target,
    elements = {},
    types = {},
    attributes = {},
    groups = {},
    attribute_groups = {},
    members = {},
    namespaces = { [target] = true },
    uses = {},
  }
  local visible = { [target] = true, [NS] = true }
  local qualified = {
    element = word(root, "elementFormDefault") == "qualified",
    attribute = word(root, "attributeFormDefault") == "qualified",
  }
  local block_default, final_default = word(root, "blockDefault"), word(root, "finalDefault")
  local raw = { elements = {}, types = {}, attributes = {}, groups = {}, attribute_groups = {} }
  local todo, checks = {}, {}

  local function later(f)
    todo[#todo + 1] = f
  end
  local function check(f)
    checks[#checks + 1] = f
  end

  local function uri_of(node)
    return function(prefix)
      return uri_at(node, prefix)
    end
  end

  local function builtin(name)
    return name == "anyType" and any_type or T.BUILTIN[name]
  end

  local read -- by kind: a global component of a node
  -- The global component an attribute's QName is of; more: the built-in types.
  local function resolve(node, name, what)
    local v = word(node, name)
    local prefix, simple = v:match("^([^:]*):(.*)$")
    local uri = uri_at(node, prefix or "")
    if prefix and not uri then
      wrong('the prefix of "%s" is not declared', v)
    end
    simple, uri = simple or v, uri or ""
    if uri == NS and what == "types" and target ~= NS and builtin(simple) then
      return builtin(simple)
    end
    local k = key(uri, simple)
    if S[what][k] then
      if not visible[uri] then
        wrong('the namespace "%s" is not imported', uri)
      end
      return S[what][k]
    elseif raw[what][k] then
      return read[what](raw[what][k], k)
    elseif uri == NS and what == "types" and builtin(simple) then
      return builtin(simple)
    end
    return wrong('"%s" is not declared', v)
  end

  -- Simple types ------------------------------------------------------------------------------

  local simple_type

  local function no_final(base, how)
    if base.final and base.final[how] then
      wrong("the type %s is final for %s", T.title(base), how)
    end
    return base
  end

  local function simple_base(node, name)
    local t = resolve(node, name, "types")
    if not t.simple then
      wrong("the type %s is not simple", T.title(t))
    end
    return t
  end

  local function facets_of(list, from)
    local out = {}
    for i = from, #list do
      local f = list[i]
      if f.name ~= "attribute" and f.name ~= "attributeGroup" and f.name ~= "anyAttribute" then
        out[#out + 1] =
          { f.name, attr(f, "value"), uri_of = uri_of(f), fixed = truth(f, "fixed") or nil }
      end
    end
    return out
  end

  function simple_type(node)
    local how = parts(node)[1]
    local inside = parts(how)
    local t
    if how.name == "restriction" then
      local at = attr(how, "base")
      if (inside[1] and inside[1].name == "simpleType") == (at ~= nil) then
        wrong("a restriction has a base attribute or a simpleType")
      end
      local base = at and simple_base(how, "base") or simple_type(inside[1])
      t = T.restrict(no_final(base, "restriction"), facets_of(inside, at and 1 or 2))
    elseif how.name == "list" then
      local at = attr(how, "itemType")
      if (#inside > 0) == (at ~= nil) then
        wrong("a list has an itemType attribute or a simpleType")
      end
      t = T.list(no_final(at and simple_base(how, "itemType") or simple_type(inside[1]), "list"))
    else
      local members = {}
      for w in (word(how, "memberTypes") or ""):gmatch("%S+") do
        local at = { attrs = { { name = "type", value = w } }, parent = how }
        members[#members + 1] = no_final(simple_base(at, "type"), "union")
      end
      for _, m in ipairs(inside) do
        members[#members + 1] = simple_type(m)
      end
      if #members == 0 then
        wrong("a union has no members")
      end
      t = T.union(members)
    end
    t.final = derivations(node, "final", final_default)
    return t
  end

  -- A local declaration has a name, or refers to a global one and says nothing else of it.
  local function one_of(node, others)
    if (attr(node, "name") == nil) == (attr(node, "ref") == nil) then
      wrong("an %s has either a name or a ref", node.name)
    elseif attr(node, "ref") then
      for name in others:gmatch("%S+") do
        if attr(node, name) then
          wrong('the reference to "%s" has %s', attr(node, "ref"), name)
        end
      end
      if #parts(node) > 0 then
        wrong('the reference to "%s" has a type or a constraint of its own', attr(node, "ref"))
      end
    end
  end

  -- Attributes --------------------------------------------------------------------------------

  -- A default or fixed value of a type, looked at when all types are there.
  local function valued(x, node, type_of)
    x.default, x.fixed = attr(node, "default"), attr(node, "fixed")
    local s = x.default or x.fixed
    if x.default and x.fixed then
      wrong('"%s" has both a default and a fixed value', attr(node, "name") or attr(node, "ref"))
    elseif s then
      x.uri_of = uri_of(node)
      check(function()
        local t = type_of()
        if t.complex and not t.content then
          if not t.mixed or not model.empty(t.particle) then
            wrong('"%s" has a value, but its type no text', attr(node, "name"))
          end
          return
        end
        local v, why = T.read(t.content or t, s, x.uri_of)
        if not v then
          wrong("%s", why)
        elseif T.is(v, "ID") then
          wrong("an ID has no default and no fixed value")
        end
      end)
    end
    return x
  end

  local function attribute(node, global)
    local name = word(node, "name")
    if name == "xmlns" then
      wrong("an attribute cannot be named xmlns")
    end
    local form = word(node, "form")
    local own = global or (form and form == "qualified" or not form and qualified.attribute)
    local decl = { name = name, uri = own and target or "", type = T.BUILTIN.anySimpleType }
    if decl.uri == M.XSI_NS and not permanent then
      wrong("attributes cannot be declared in the namespace of xsi")
    end
    local inside = parts(node)[1]
    if inside and attr(node, "type") then
      wrong('the attribute "%s" has two types', name)
    elseif attr(node, "type") then
      decl.type = simple_base(node, "type")
    elseif inside then
      decl.type = simple_type(inside)
    end
    if global then
      valued(decl, node, function()
        return decl.type
      end)
    end
    return decl
  end

  local function wildcard(node)
    local w = { process = word(node, "processContents") or "strict" }
    local v = word(node, "namespace") or "##any"
    if v == "##any" then
      w.any = true
    elseif v == "##other" then
      w.no = target
    else
      w.set = {}
      for uri in v:gmatch("%S+") do
        w.set[uri == "##local" and "" or uri == "##targetNamespace" and target or uri] = true
      end
    end
    return w
  end

  -- The attributes a list of nodes has, from the i-th: uses by key, prohibited ones false, and
  -- the wildcard.
  local function attributes_of(list, i)
    local out, wild = {}, nil
    local id = false
    local function add(k, use)
      if out[k] ~= nil then
        wrong('the attribute "%s" is there twice', k:match("}(.*)$"))
      end
      if use then
        local v = use.decl.type
        while v do
          if v == T.BUILTIN.ID then
            if id then
              wrong("a type has two attributes that are an ID")
            end
            id = true
          end
          v = v.base
        end
      end
      out[k] = use
    end
    for n = i, #list do
      local node = list[n]
      if node.name == "attribute" then
        one_of(node, "form type")
        local use = word(node, "use") or "optional"
        local decl = attr(node, "ref") and resolve(node, "ref", "attributes") or attribute(node)
        local x = valued({ decl = decl, required = use == "required" or nil }, node, function()
          return decl.type
        end)
        if x.default and use ~= "optional" then
          wrong('the attribute "%s" has a default, so it is optional', decl.name)
        elseif decl.fixed and attr(node, "ref") then
          if x.fixed and x.fixed ~= decl.fixed or x.default then
            wrong('the attribute "%s" has another fixed value', decl.name)
          end
        end
        if not x.default and not x.fixed then
          x.default, x.fixed, x.uri_of = decl.default, decl.fixed, decl.uri_of
        end
        add(key(decl.uri, decl.name), use ~= "prohibited" and x)
      elseif node.name == "attributeGroup" then
        local g = resolve(node, "ref", "attribute_groups")
        for k, use in pairs(g.attributes) do
          add(k, use)
        end
        wild = wild and g.any and both(wild, g.any) or wild or g.any
      elseif node.name == "anyAttribute" then
        local own = wildcard(node)
        wild = wild and both(own, wild) or own
      end
    end
    return out, wild
  end

  -- Particles -----------------------------------------------------------------------------------

  local complex_type, element

  local function occurs(node, x)
    local least, most = word(node, "minOccurs"), word(node, "maxOccurs")
    x.min = tonumber(least or "1")
    x.max = most == "unbounded" and MAX or tonumber(most or "1")
    if x.min > x.max then
      wrong("minOccurs is more than maxOccurs")
    end
    return x
  end

  local MODEL = { sequence = true, choice = true, all = true, group = true }

  local particle
  function particle(node, inner)
    local x
    if node.name == "element" then
      one_of(node, "nillable default fixed form block type")
      local decl = attr(node, "ref") and resolve(node, "ref", "elements") or element(node)
      x = { kind = "element", decl = decl }
    elseif node.name == "any" then
      x = { kind = "any", wild = wildcard(node) }
    elseif node.name == "group" then
      local g = resolve(node, "ref", "groups")
      x = { kind = g.kind, items = g.items }
      if g.kind == "all" and inner then
        wrong("xs:all is inside of another group")
      end
    else
      if node.name == "all" and inner then
        wrong("xs:all is inside of another group")
      end
      x = { kind = node.name, items = {} }
      for _, c in ipairs(parts(node)) do
        local p = particle(c, true)
        if p.max > 0 then
          x.items[#x.items + 1] = p
        end
        if x.kind == "all" and p.max > 1 then
          wrong("an element of xs:all is there once at most")
        end
      end
    end
    occurs(node, x)
    if x.kind == "all" and x.max > 1 then
      wrong("xs:all is there once at most")
    end
    return x
  end

  local function type_of(node, x)
    local inside = parts(node)
    local own = inside[1]
    if own and own.name ~= "simpleType" and own.name ~= "complexType" then
      own = nil
    end
    if own and attr(node, "type") then
      wrong('the element "%s" has two types', x.name)
    elseif attr(node, "type") then
      return resolve(node, "type", "types")
    elseif own then
      return own.name == "simpleType" and simple_type(own) or complex_type(own)
    end
  end

  function element(node, global)
    local form = word(node, "form")
    local own = global or (form and form == "qualified" or not form and qualified.element)
    local x = {
      name = word(node, "name"),
      uri = own and target or "",
      global = global,
      type = any_type,
      nillable = truth(node, "nillable") or nil,
      abstract = truth(node, "abstract") or nil,
      block = derivations(node, "block", block_default),
      final = derivations(node, "final", final_default),
      constraints = {},
    }
    valued(x, node, function()
      return x.type
    end)
    -- (a type may have the element that has it)
    later(function()
      local head = attr(node, "substitutionGroup")
        and resolve(node, "substitutionGroup", "elements")
      x.head = head or nil
      x.type = type_of(node, x) or x.type
      x.untyped = x.type == any_type and head and not attr(node, "type") or nil
    end)
    for _, c in ipairs(parts(node)) do
      if c.name == "unique" or c.name == "key" or c.name == "keyref" then
        local k = { kind = c.name, name = word(c, "name"), uri = target, fields = {} }
        for _, p in ipairs(parts(c)) do
          local path = { text = word(p, "xpath"), uri_of = uri_of(p) }
          if p.name == "selector" then
            k.selector = path
          else
            k.fields[#k.fields + 1] = path
          end
        end
        k.at = c
        S.keys = S.keys or {}
        if S.keys[key(target, k.name)] then
          wrong('there are two constraints "%s"', k.name)
        end
        S.keys[key(target, k.name)] = k
        x.constraints[#x.constraints + 1] = k
      end
    end
    return x
  end

  -- Complex types -------------------------------------------------------------------------------

  local EMPTY = { kind = "sequence", items = {}, min = 1, max = 1 }

  local function no_text(p)
    return p.max == 0 or p.items ~= nil and #p.items == 0 and (p.kind ~= "choice" or p.min == 0)
  end

  -- The attributes of a type: its own and those of its base (3.4.2).
  local function with_attributes(t, own, wild)
    local base = t.base
    for k, use in pairs(base.attributes or {}) do
      t.attributes[k] = use
    end
    for k, use in pairs(own) do
      if t.method == "extension" then
        if t.attributes[k] and use then
          wrong('the attribute "%s" is there twice', k:match("}(.*)$"))
        end
        t.attributes[k] = use or t.attributes[k]
      else
        local old = t.attributes[k]
        if not use then
          if old and old.required then
            wrong('the attribute "%s" is required', k:match("}(.*)$"))
          end
          t.attributes[k] = nil
        elseif base ~= any_type then
          if old and old.required and not use.required then
            wrong('the attribute "%s" is required', k:match("}(.*)$"))
          elseif old and not T.derived(use.decl.type, old.decl.type) then
            wrong(
              'the type of the attribute "%s" is not derived from that of the base',
              use.decl.name
            )
          elseif old and old.fixed and use.fixed ~= old.fixed then
            wrong('the attribute "%s" has another fixed value', use.decl.name)
          elseif not old and not (base.any and allows(base.any, use.decl.uri)) then
            wrong('the base has no attribute "%s"', use.decl.name)
          end
          t.attributes[k] = use
        else
          t.attributes[k] = use
        end
      end
    end
    if t.method == "extension" then
      t.any = wild and base.any and either(wild, base.any) or wild or base.any
    else
      t.any = wild
      if wild and base ~= any_type then
        if not base.any or not within(wild, base.any) then
          wrong("the wildcard of attributes is not within that of the base")
        elseif STRENGTH[wild.process] < STRENGTH[base.any.process] then
          wrong("the wildcard of attributes checks less than that of the base")
        end
      end
    end
  end

  local function simple_content(t, how)
    local base, inside = t.base, parts(how)
    local content = base.simple and base or base.content
    if t.method == "extension" then
      if not content then
        wrong("the content of the type %s is not simple", T.title(base))
      end
      t.content = content
      return attributes_of(inside, 1)
    end
    if base.simple then
      wrong("a complex type is no restriction of a simple one")
    end
    local own = inside[1] and inside[1].name == "simpleType" and simple_type(inside[1])
    if not content then
      if not (base.mixed and model.empty(base.particle)) or not own then
        wrong("the content of the type %s is not simple", T.title(base))
      end
    elseif own and not T.derived(own, content) then
      wrong("the content is not derived from that of the type %s", T.title(base))
    end
    local facets = facets_of(inside, own and 2 or 1)
    t.content = own or content
    if #facets > 0 then
      t.content = T.restrict(t.content, facets)
    end
    return attributes_of(inside, 1)
  end

  local function complex_content(t, list)
    local i = 1
    local own = EMPTY
    if list[1] and MODEL[list[1].name] then
      own, i = particle(list[1]), 2
    end
    local base = t.base
    if t.method == "extension" then
      if base.simple or base.content then
        if not no_text(own) then
          wrong("the content of the type %s is simple", T.title(base))
        end
        t.content = base.simple and base or base.content
      else
        local before = base.particle
        if no_text(own) then
          t.particle = before
          t.mixed = base.mixed or t.mixed and no_text(before) or nil
        elseif no_text(before) then
          t.particle = own
        else
          if (t.mixed or false) ~= (base.mixed or false) then
            wrong("a type and its base are both mixed or neither")
          elseif before.kind == "all" or own.kind == "all" then
            wrong("xs:all cannot be extended")
          end
          t.particle = { kind = "sequence", min = 1, max = 1, items = { before, own } }
        end
      end
    else
      if base.simple or base.content and not no_text(own) then
        wrong("the content of the type %s is simple", T.title(base))
      elseif t.mixed and not base.mixed then
        wrong("a mixed type is no restriction of one that is not")
      end
      t.particle = own
      if base ~= any_type then
        check(function()
          if base.particle and not model.restricts(own, base.particle, S) then
            wrong("the content of the type %s is not within that of its base", T.title(t))
          end
        end)
      end
    end
    return attributes_of(list, i)
  end

  -- The base is whole before what is derived from it.
  local function fill(t, node)
    t.state = "busy"
    local list = parts(node)
    local first = list[1]
    local how = node
    t.mixed = truth(node, "mixed") or nil
    t.base, t.method = any_type, "restriction"
    local simple = first and first.name == "simpleContent"
    if simple or first and first.name == "complexContent" then
      how = parts(first)[1]
      if attr(first, "mixed") then
        t.mixed = truth(first, "mixed") or nil
      end
      t.method, t.base = how.name, resolve(how, "base", "types")
      if t.base.state == "busy" then
        wrong("the type %s is derived from itself", T.title(t))
      end
      no_final(t.base, t.method)
      if not simple and t.base.simple then
        wrong("the type %s is simple", T.title(t.base))
      end
    end
    local own, wild
    if simple then
      own, wild = simple_content(t, how)
    else
      own, wild = complex_content(t, parts(how))
    end
    with_attributes(t, own, wild)
    if t.particle then
      check(function()
        t.machine = model.compile(t.particle, S)
      end)
    end
    t.state = nil
  end

  function complex_type(node, k)
    local t = {
      complex = true,
      name = word(node, "name"),
      uri = target,
      abstract = truth(node, "abstract") or nil,
      block = derivations(node, "block", block_default),
      final = derivations(node, "final", final_default),
      attributes = {},
    }
    if k then
      S.types[k] = t
    end
    fill(t, node)
    return t
  end

  -- The global components ------------------------------------------------------------------------

  local function once(what, make)
    local busy = {}
    return function(node, k)
      if busy[k] then
        wrong('"%s" is defined by itself', word(node, "name"))
      end
      busy[k] = true
      local x = make(node, k)
      busy[k] = nil
      S[what][k] = x
      return x
    end
  end

  read = {
    types = once("types", function(node, k)
      if node.name == "complexType" then
        return complex_type(node, k)
      end
      local t = simple_type(node)
      t.name, t.uri = word(node, "name"), target
      return t
    end),
    elements = once("elements", function(node)
      return element(node, true)
    end),
    attributes = once("attributes", function(node)
      return attribute(node, true)
    end),
    groups = once("groups", function(node)
      return particle(parts(node)[1])
    end),
    attribute_groups = once("attribute_groups", function(node)
      local own, wild = attributes_of(parts(node), 1)
      return { attributes = own, any = wild }
    end),
  }

  -- What another schema has is had here too.
  local function take(other)
    for _, what in ipairs({ "elements", "types", "attributes", "groups", "attribute_groups" }) do
      for k, x in pairs(other[what]) do
        S[what][k] = S[what][k] or x
      end
    end
    for k, x in pairs(other.keys or {}) do
      S.keys = S.keys or {}
      S.keys[k] = S.keys[k] or x
    end
    for uri in pairs(other.namespaces) do
      S.namespaces[uri] = true
    end
    S.uses[#S.uses + 1] = other
  end

  local PLACES = {
    element = "elements",
    simpleType = "types",
    complexType = "types",
    attribute = "attributes",
    group = "groups",
    attributeGroup = "attribute_groups",
  }

  for _, node in ipairs(parts(root)) do
    if node.name == "redefine" then
      wrong("xs:redefine is not supported")
    elseif node.name == "import" then
      local uri = word(node, "namespace") or ""
      if uri == target then
        wrong("a schema cannot import its own namespace")
      end
      visible[uri] = true
      local other = known(uri, word(node, "schemaLocation"))
      if other then
        take(other)
      end
    elseif node.name == "include" then
      local location = word(node, "schemaLocation")
      local other = known(nil, location)
      if not other then
        wrong('no schema with the location "%s" is registered', location)
      elseif other.target ~= target then
        wrong('the schema with the location "%s" has another namespace', location)
      end
      take(other)
    elseif PLACES[node.name] then
      local what, k = PLACES[node.name], key(target, word(node, "name"))
      if raw[what][k] or S[what][k] then
        wrong('"%s" is defined twice', word(node, "name"))
      end
      raw[what][k] = node
      raw[#raw + 1] = { what, k, node }
    end
  end
  for _, x in ipairs(raw) do
    if not S[x[1]][x[2]] then
      read[x[1]](x[3], x[2])
    end
  end
  local i = 1
  while todo[i] do
    todo[i]()
    i = i + 1
  end

  -- Substitution groups: a type not said is the head's.
  local all = {}
  for _, x in pairs(S.elements) do
    all[#all + 1] = x
  end
  local function typed(x, seen)
    if seen[x] then
      wrong('the element "%s" is in its own substitution group', x.name)
    end
    seen[x] = true
    if x.head then
      typed(x.head, seen)
      if x.untyped then
        x.type, x.untyped = x.head.type, nil
      end
      if not M.derives(x.type, x.head.type, x.head.final) then
        wrong('the type of the element "%s" is not derived from that of "%s"', x.name, x.head.name)
      end
    end
  end
  table.sort(all, function(a, b)
    return key(a.uri, a.name) < key(b.uri, b.name)
  end)
  for _, x in ipairs(all) do
    typed(x, {})
    S.namespaces[x.uri] = true
    local head = x.head
    while head do
      local k = key(head.uri, head.name)
      S.members[k] = S.members[k] or {}
      table.insert(S.members[k], x)
      head = head.head
    end
  end
  for _, k in pairs(S.keys or {}) do
    if k.kind == "keyref" and not k.refer then
      local v = word(k.at, "refer")
      local prefix, name = v:match("^([^:]*):(.*)$")
      local other = S.keys[key(uri_at(k.at, prefix or ""), name or v)]
      if not other or other.kind == "keyref" then
        wrong('there is no key "%s"', v)
      elseif #other.fields ~= #k.fields then
        wrong('"%s" has another number of fields than "%s"', k.name, other.name)
      end
      k.refer = other
    end
    k.at = nil
    k.selector.steps = k.selector.steps or require("flatql.xsdcheck").path(k.selector)
    for _, f in ipairs(k.fields) do
      f.steps = f.steps or require("flatql.xsdcheck").path(f, true)
    end
  end
  for _, f in ipairs(checks) do
    f()
  end
  return S
end

-- Determinism -----------------------------------------------------------------------------------

---Whether an element declaration is non-deterministic (9075-14 4.2.6): what it has, or refers to,
---has a wildcard for any namespace or for others that is not skipped.
---@param decl table
---@return boolean
function M.is_open(decl)
  local seen = {}
  local function open(w)
    return w ~= nil and not w.set and w.process ~= "skip"
  end
  local walk
  local function in_type(t)
    if seen[t] or t.simple then
      return false
    end
    seen[t] = true
    return open(t.any) or t.particle ~= nil and walk(t.particle)
  end
  function walk(p)
    if p.kind == "any" then
      return open(p.wild)
    elseif p.kind == "element" then
      return in_type(p.decl.type)
    end
    for _, x in ipairs(p.items) do
      if walk(x) then
        return true
      end
    end
    return false
  end
  return in_type(decl.type)
end

return M
