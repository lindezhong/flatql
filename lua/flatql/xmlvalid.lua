-- XMLVALIDATE (9075-14 6.20) and IS VALID (8.5): a value against a registered schema, the one
-- ACCORDING TO names (11.6) or, without it, the one of each element's namespace. What is wrong ends
-- both: with an error the first, with false the second.
local E = require("flatql.error")
local check = require("flatql.xsdcheck")
local map = require("flatql.xmlmap")
local registered = require("flatql.xmlschema")
local values = require("flatql.xmlvalue")

local M = {}

-- What each failure is as an error.
local ERRORS = {
  document = "invalid XML document: it is not one element, with only comments and processing "
    .. "instructions beside it",
  content = "invalid XML content: the value is a sequence, not a document node",
  sequence = "XQuery sequence cannot be validated: it has a value, a text or an attribute",
  node = "XQuery document node cannot be validated: it has a text beside its elements",
  schema = 'no XML schema found for the namespace "%s"',
  name = 'no XML element with the specified QName: it is "%s"',
  namespace = 'no XML element with the specified namespace: it is of "%s"',
  invalid = "validation failure: %s",
}

-- What the clause a, of the schema found, adds to a plan.
local function clause(out, a, found)
  out.found, out.S = found, registered.components(found)
  out.name, out.uri = a.element, a.namespace
  if a.element and not a.namespace then
    out.uri = out.S.target
  end
end

---What a clause ACCORDING TO XMLSCHEMA means (11.6), looked up when a statement is planned: with
---the options of a call.
---@param session table
---@param o { what: string, according: table?, negated: boolean? }
---@param home string? the database of the object the call is in
---@return table
function M.plan(session, o, home)
  local out = { session = session, home = home, what = o.what, negated = o.negated }
  if o.according then
    clause(out, o.according, registered.need(session, o.according, home))
  end
  return out
end

-- 11.6 GR 1, once.
local function declared(p)
  if p.uri and not p.looked then
    if not p.S.namespaces[p.uri] then
      E.raise("ERROR", 'element namespace not declared: "%s"', p.uri)
    elseif p.name and not p.S.elements[require("flatql.xsd").key(p.uri, p.name)] then
      E.raise("ERROR", 'global element not declared: "%s"', p.name)
    end
    p.looked = true
  end
end

-- A value's items validated: a list of them, new ones where validation adds something; or nil and
-- what is wrong, with what its text names; "schema" only when nothing else is.
local function validated(p, v)
  declared(p)
  if p.what == "document" and not values.is_document(v) then
    return nil, "document"
  elseif p.what == "content" and not values.is_content(v) then
    return nil, "content"
  end
  local items, out, unknown = values.items(v), {}, nil
  for _, x in ipairs(items) do
    if x.kind == "atomic" or x.kind == "attribute" or x.kind == "text" then
      return nil, "sequence"
    end
  end
  -- An element, or the document that has it.
  local function one(e, node)
    local uri = e.uri or ""
    if p.uri and p.name and (e.name:match("[^:]*$") ~= p.name or uri ~= p.uri) then
      return nil, "name", e.name
    elseif p.uri and uri ~= p.uri then
      return nil, "namespace", uri
    end
    local S = p.S
    if not S then
      local x = registered.find(p.session, { uri = uri }, p.home)
      if not x then
        unknown = unknown or uri
        return node
      end
      S = registered.components(x)
    end
    local made, why = check.validate(S, node)
    if not made then
      return nil, "invalid", why
    end
    return made
  end
  for i, x in ipairs(items) do
    out[i] = x
    if x.kind == "element" then
      local made, how, why = one(x, x)
      if not made then
        return nil, how, why
      end
      out[i] = made
    elseif x.kind == "document" then
      local doc = { kind = "document", version = x.version, children = {} }
      for k, c in ipairs(x.children) do
        local made, how, why = c, nil, nil
        if c.kind == "text" then
          return nil, "node"
        elseif c.kind == "element" then
          made, how, why = one(c, p.what == "document" and x or c)
        end
        if not made then
          return nil, how, why
        elseif made.kind == "document" then
          doc = made
          break
        end
        doc.children[k] = made
      end
      for k, c in ipairs(doc ~= x and doc.children or {}) do
        if c ~= x.children[k] then
          out[i] = doc
        end
      end
    end
  end
  if unknown then
    return nil, "schema", unknown
  end
  return out
end

---XMLVALIDATE of a value.
---@param p table M.plan's
---@param v table
---@return table
function M.validate(p, v)
  local out, how, why = validated(p, v)
  if not out then
    E.raise("ERROR", ERRORS[how], why)
  end
  ---@cast out table
  local items, same = values.items(v), true
  for i, x in ipairs(out) do
    same = same and x == items[i]
  end
  if same and values.is_content(v) then
    return v -- (its text as it was written)
  end
  for i, x in ipairs(out) do
    if x.kind == "document" and x ~= items[i] then
      -- (the children that are as they were are another node's still)
      local doc = { kind = "document", version = x.version, children = {} }
      for _, c in ipairs(x.children) do
        map.adopt(doc, c)
      end
      out[i] = doc
    else
      out[i] = map.detached(x)
    end
  end
  return values.of_items(out)
end

---The plan of a type of a schema, kept with it; an error when its schema is none, or has not the
---element it names.
---@param x table a domain's xmlschema (xmlschema.lua domain)
---@return table
function M.of_type(x)
  if not x.plan then
    local p = { what = x.what }
    clause(p, x.ref, x.found or registered.missing(x.ref))
    declared(p)
    x.plan = p
  end
  return x.plan
end

---An error when a value is none of a type of a schema.
---@param x table
---@param v table
function M.check(x, v)
  local out, how, why = validated(M.of_type(x), v)
  if not out then
    E.raise("ERROR", ERRORS[how], why)
  end
end

---x IS VALID: nil when no schema is found and nothing else is wrong.
---@param p table M.plan's
---@param v table
---@return boolean?
function M.is_valid(p, v)
  local out, how = validated(p, v)
  if not out and how == "schema" then
    return nil
  end
  return out ~= nil
end

return M
