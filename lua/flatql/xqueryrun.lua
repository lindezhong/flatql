-- XQuery evaluated (xquery.lua has the subset): each node of its tree becomes a function of a
-- context, which gives a sequence, a list of items: nodes of trees (xmlparse.lua) and atomic values
-- (xmlatomic.lua). A context is { env = the variables' sequences by slot, item, pos, size, o }.
-- An error is SQL/XML's XQuery error (10000) with the code of the W3C's.
local A = require("flatql.xmlatomic")
local D = require("flatql.decimal")
local E = require("flatql.error")
local T = require("flatql.types")
local U8 = require("flatql.utf8util")
local dt = require("flatql.datetime")

local M = {}

local floor, huge = math.floor, math.huge
local unpack = rawget(_G, "unpack") or rawget(table, "unpack") -- 5.1 / 5.2+
local US_DAY, US_SEC = dt.US_DAY, dt.US_SEC
local new = A.new

local function err(code, what, ...)
  E.raise("ERROR", "XQuery error: %s (%s)", what:format(...), code)
end
M.err = err

local EMPTY = {}
local TRUE, FALSE = new("boolean", true), new("boolean", false)

local function bool(x)
  return { x and TRUE or FALSE }
end

local function type_name(x)
  return x.kind == "atomic" and "xs:" .. x.type
    or x.kind == "pi" and "processing-instruction"
    or x.kind
end

-- Nodes -----------------------------------------------------------------------------------

---A node's string value.
---@param node table
---@return string
local function string_value(node)
  if node.kind ~= "element" and node.kind ~= "document" then
    return node.value
  end
  local list = node.children
  if not list[2] and (not list[1] or list[1].kind == "text") then
    return list[1] and list[1].value or ""
  end
  local out = {}
  local function walk(n)
    for _, c in ipairs(n.children) do
      if c.kind == "text" then
        out[#out + 1] = c.value
      elseif c.kind == "element" then
        walk(c)
      end
    end
  end
  walk(node)
  return table.concat(out)
end
M.string_value = string_value

---The atomic values of an item (fn:data): a node's typed value.
local function atoms_of(x, out)
  if x.kind == "atomic" then
    out[#out + 1] = x
  elseif x.typed then -- (a validated one's)
    for _, a in ipairs(x.typed) do
      out[#out + 1] = a
    end
  elseif x.typed == false then
    err("FOTY0012", "the element %s has only elements in it, and no typed value", x.name)
  else
    local s = string_value(x)
    out[#out + 1] = new((x.kind == "comment" or x.kind == "pi") and "string" or "untypedAtomic", s)
  end
end

local function atomize(seq)
  if not seq[2] and (not seq[1] or seq[1].kind == "atomic") then
    return seq
  end
  local out = {}
  for _, x in ipairs(seq) do
    atoms_of(x, out)
  end
  return out
end
M.atomize = atomize

local function root_of(node)
  while node.parent do
    node = node.parent
  end
  return node
end

-- Each tree's nodes by their places in it (document order), and the trees by when they were first
-- met: which of two is first is the implementation's.
local places, trees = setmetatable({}, { __mode = "k" }), 0

local function places_of(root)
  local at = places[root]
  if at then
    return at
  end
  trees = trees + 1
  at = { tree = trees }
  local n = 0
  local function walk(node)
    n = n + 1
    at[node] = n
    for _, a in ipairs(node.attrs or {}) do
      n = n + 1
      at[a] = n
    end
    for _, c in ipairs(node.children or {}) do
      walk(c)
    end
  end
  walk(root)
  places[root] = at
  return at
end

local function node_order(a, b)
  if a == b then
    return 0
  end
  local p, q = places_of(root_of(a)), places_of(root_of(b))
  if p ~= q then
    return p.tree < q.tree and -1 or 1
  end
  return p[a] < q[b] and -1 or 1
end

-- Nodes in document order, each once.
local function in_order(list)
  if not list[2] then
    return list
  end
  local seen, out, tree, place = {}, {}, {}, {}
  local root, at
  for _, x in ipairs(list) do
    if not seen[x] then
      local r = root_of(x)
      if r ~= root then
        root, at = r, places_of(r)
      end
      seen[x], tree[x], place[x] = true, at.tree, at[x]
      out[#out + 1] = x
    end
  end
  table.sort(out, function(a, b)
    if tree[a] ~= tree[b] then
      return tree[a] < tree[b]
    end
    return place[a] < place[b]
  end)
  return out
end

-- What an axis gives of a node, in the axis's order, into out.
local AXIS = {}

function AXIS.child(node, out)
  for _, c in ipairs(node.children or EMPTY) do
    out[#out + 1] = c
  end
end

function AXIS.attribute(node, out)
  for _, a in ipairs(node.attrs or EMPTY) do
    out[#out + 1] = a
  end
end

function AXIS.self(node, out)
  out[#out + 1] = node
end

function AXIS.parent(node, out)
  out[#out + 1] = node.parent
end

local function descendant(node, out)
  for _, c in ipairs(node.children or EMPTY) do
    out[#out + 1] = c
    if c.children then
      descendant(c, out)
    end
  end
end
AXIS.descendant = descendant

AXIS["descendant-or-self"] = function(node, out)
  out[#out + 1] = node
  descendant(node, out)
end

function AXIS.ancestor(node, out)
  node = node.parent
  while node do
    out[#out + 1] = node
    node = node.parent
  end
end

AXIS["ancestor-or-self"] = function(node, out)
  out[#out + 1] = node
  AXIS.ancestor(node, out)
end

-- A node's place among its parent's children; nil for an attribute and one without a parent.
local function sibling_place(node)
  if node.kind ~= "attribute" and node.parent then
    for i, c in ipairs(node.parent.children) do
      if c == node then
        return i, node.parent.children
      end
    end
  end
  return nil, EMPTY
end

AXIS["following-sibling"] = function(node, out)
  local i, list = sibling_place(node)
  for k = (i or 0) + 1, i and #list or 0 do
    out[#out + 1] = list[k]
  end
end

AXIS["preceding-sibling"] = function(node, out)
  local i, list = sibling_place(node)
  for k = (i or 1) - 1, 1, -1 do
    out[#out + 1] = list[k]
  end
end

function AXIS.following(node, out)
  if node.kind == "attribute" then
    descendant(node.parent or EMPTY, out)
    node = node.parent
  end
  while node do
    local i, list = sibling_place(node)
    for k = (i or 0) + 1, i and #list or 0 do
      out[#out + 1] = list[k]
      descendant(list[k], out)
    end
    node = node.parent
  end
end

function AXIS.preceding(node, out)
  if node.kind == "attribute" then
    node = node.parent
  end
  while node do
    local i, list = sibling_place(node)
    for k = (i or 1) - 1, 1, -1 do
      local below = {}
      descendant(list[k], below)
      for j = #below, 1, -1 do
        out[#out + 1] = below[j]
      end
      out[#out + 1] = list[k]
    end
    node = node.parent
  end
end

local function typed_as(node, want, default)
  local t = node.xtype or default
  return want == "anyType"
    or t == want
    or want == "anySimpleType" and t ~= "untyped"
    or A.PARENT[t] ~= nil and A.PARENT[want] ~= nil and A.is(t, want)
end

-- Whether a node passes a test, as a function.
local function tester(test)
  local kind, name, uri = test.kind, test.name, test.uri
  if kind == "node" then
    return nil
  end
  local want = test.type
  local inner = test.element and tester(test.element)
  return function(node)
    if node.kind ~= kind or name and node.name ~= name then
      return false
    elseif uri ~= nil and (node.uri or "") ~= (uri or "") then
      return false
    elseif
      want and not typed_as(node, want, kind == "element" and "untyped" or "untypedAtomic")
    then
      return false
    elseif inner then
      local n = 0
      for _, c in ipairs(node.children) do
        if c.kind == "text" or c.kind == "element" and not inner(c) then
          return false
        end
        n = n + (c.kind == "element" and 1 or 0)
      end
      return n == 1
    end
    return true
  end
end

-- Values ----------------------------------------------------------------------------------

-- At most one atomic value; nil for none.
local function single(seq, what)
  local list = atomize(seq)
  if list[2] then
    err("XPTY0004", "%s takes one value, not %d", what, #list)
  end
  return list[1]
end

---The effective boolean value.
local function truth(seq)
  local x = seq[1]
  if not x then
    return false
  elseif x.kind ~= "atomic" then
    return true
  elseif not seq[2] then
    local v = x.v
    if type(v) == "boolean" then
      return v
    elseif A.is_number(x) then
      local n = A.number(x)
      return n == n and n ~= 0
    elseif A.PRIMITIVE[x.type] == "string" or x.type == "untypedAtomic" or x.type == "anyURI" then
      return v ~= ""
    end
  end
  err("FORG0006", "a sequence of %s is neither true nor false", type_name(x))
end
M.truth = truth

local function cast(a, t)
  local x, why = A.cast(a, t)
  if x then
    return x
  elseif why == "type" then
    err("XPTY0004", "there is no cast from xs:%s to xs:%s", a.type, t)
  end
  err("FORG0001", '"%s" is no xs:%s', A.text(a), t)
end
M.cast = cast

local TESTS = {
  ["="] = function(c)
    return c == 0
  end,
  ["!="] = function(c)
    return c ~= 0
  end,
  ["<"] = function(c)
    return c == -1
  end,
  ["<="] = function(c)
    return c == -1 or c == 0
  end,
  [">"] = function(c)
    return c == 1
  end,
  [">="] = function(c)
    return c == 1 or c == 0
  end,
}

local function compared(a, b, sign)
  local c = A.compare(a, b, sign == "=" or sign == "!=")
  if c == false then
    err("XPTY0004", "xs:%s and xs:%s cannot be compared", a.type, b.type)
  end
  return TESTS[sign](c)
end

-- One pair of a general comparison: what is untyped becomes what the other is.
local function general(a, b, sign)
  local u, w = a.type == "untypedAtomic", b.type == "untypedAtomic"
  if u and not w then
    a = cast(
      a,
      A.is_number(b) and "double"
        or A.PRIMITIVE[b.type] == "duration" and b.type
        or A.PRIMITIVE[b.type]
    )
  elseif w and not u then
    b = cast(
      b,
      A.is_number(a) and "double"
        or A.PRIMITIVE[a.type] == "duration" and a.type
        or A.PRIMITIVE[a.type]
    )
  end
  return compared(a, b, sign)
end

local function decimal(v, t)
  return new(t, v)
end

local function trimmed(v)
  return D.new(A.text(new("decimal", v)))
end

-- Numbers -------------------------------------------------------------------------------

local RANK = { decimal = 1, float = 2, double = 3 }

local function numeric_arith(sign, a, b)
  local p, q = A.PRIMITIVE[a.type], A.PRIMITIVE[b.type]
  if p == "decimal" and q == "decimal" then
    local v, w = a.v, b.v
    local whole = A.is(a.type, "integer") and A.is(b.type, "integer")
    local t = whole and "integer" or "decimal"
    if sign == "+" then
      return decimal(D.add(v, w), t)
    elseif sign == "-" then
      return decimal(D.sub(v, w), t)
    elseif sign == "*" then
      return decimal(D.mul(v, w), t)
    elseif D.is_zero(w) then
      err("FOAR0001", "division by zero")
    elseif sign == "div" then
      return decimal(trimmed(D.div(v, w)), "decimal")
    elseif sign == "mod" then
      return decimal(D.mod(v, w), t)
    end
    local rest = D.mod(v, w)
    return decimal(D.round(D.div(D.sub(v, rest), w), 0), "integer")
  end
  local x, y = A.number(a), A.number(b)
  local t = (RANK[p] > RANK[q] and p or q)
  local r
  if sign == "+" then
    r = x + y
  elseif sign == "-" then
    r = x - y
  elseif sign == "*" then
    r = x * y
  elseif sign == "div" then
    r = x / y
  elseif sign == "mod" then
    if y == 0 or x == huge or x == -huge or x ~= x or y ~= y then
      r = 0 / 0
    elseif y == huge or y == -huge then
      r = x
    else
      r = math.fmod(x, y)
    end
  else
    if y == 0 then
      err("FOAR0001", "division by zero")
    elseif x ~= x or y ~= y or x == huge or x == -huge then
      err("FOAR0002", "a number is too large for idiv")
    end
    local n = x / y
    return cast(new("double", n < 0 and math.ceil(n) or floor(n)), "integer")
  end
  return new(t, t == "float" and A.single(r) or r)
end

-- Dates and durations -------------------------------------------------------------------

local function duration(t, m, us)
  if m > T.MAXINT or m < -T.MAXINT or us > T.MAXINT or us < -T.MAXINT then
    err("FODT0002", "a duration is too large")
  end
  return new(t, { m = m, us = us })
end

local function scaled(a, x)
  if x ~= x then
    err("FOCA0005", "a duration cannot be multiplied by NaN")
  end
  local n = floor((a.type == "yearMonthDuration" and a.v.m or a.v.us) * x + 0.5)
  if a.type == "yearMonthDuration" then
    return duration(a.type, n, 0)
  end
  return duration(a.type, 0, n)
end

-- A date, time or dateTime with a duration added, times sign.
local function moved(a, d, sign)
  local v = a.v
  if a.type == "time" then
    return new(a.type, { d = 0, us = (v.us + sign * d.us) % US_DAY, tz = v.tz })
  end
  local day = v.d
  if d.m ~= 0 then
    local y, m, dd = dt.civil(day)
    local n = y * 12 + m - 1 + sign * d.m
    y, m = floor(n / 12), n % 12 + 1
    day = dt.days(y, m, math.min(dd, dt.days_in_month(y, m)))
  end
  local us = v.us + sign * d.us
  day = day + floor(us / US_DAY)
  return new(a.type, { d = day, us = a.type == "date" and 0 or us % US_DAY, tz = v.tz })
end

local MOMENT = { dateTime = true, date = true, time = true }
local SPAN = { yearMonthDuration = true, dayTimeDuration = true }

local function arith(sign, a, b)
  if a.type == "untypedAtomic" then
    a = cast(a, "double")
  end
  if b.type == "untypedAtomic" then
    b = cast(b, "double")
  end
  local x, y = A.is_number(a), A.is_number(b)
  if x and y then
    return numeric_arith(sign, a, b)
  elseif SPAN[a.type] and y and (sign == "*" or sign == "div") then
    if sign == "div" and A.number(b) == 0 then
      err("FODT0002", "a duration divided by zero")
    end
    return scaled(a, sign == "*" and A.number(b) or 1 / A.number(b))
  elseif x and SPAN[b.type] and sign == "*" then
    return scaled(b, A.number(a))
  elseif SPAN[a.type] and a.type == b.type then
    if sign == "+" or sign == "-" then
      local n = sign == "+" and 1 or -1
      return duration(a.type, a.v.m + n * b.v.m, a.v.us + n * b.v.us)
    elseif sign == "div" then
      local k = a.type == "yearMonthDuration" and "m" or "us"
      return numeric_arith("div", cast(A.integer(a.v[k]), "decimal"), A.integer(b.v[k]))
    end
  elseif MOMENT[a.type] and SPAN[b.type] and (sign == "+" or sign == "-") then
    if a.type ~= "time" or b.type == "dayTimeDuration" then
      return moved(a, b.v, sign == "+" and 1 or -1)
    end
  elseif SPAN[a.type] and MOMENT[b.type] and sign == "+" then
    if b.type ~= "time" or a.type == "dayTimeDuration" then
      return moved(b, a.v, 1)
    end
  elseif MOMENT[a.type] and a.type == b.type and sign == "-" then
    local d1, u1 = A.instant(a.v)
    local d2, u2 = A.instant(b.v)
    return duration("dayTimeDuration", 0, (d1 - d2) * US_DAY + u1 - u2)
  end
  err("XPTY0004", 'the operator "%s" does not take xs:%s and xs:%s', sign, a.type, b.type)
end

-- Sequence types ------------------------------------------------------------------------

local function matcher(ty)
  local test
  if ty.empty then
    return function(seq)
      return not seq[1]
    end
  elseif ty.item then
    test = function()
      return true
    end
  elseif ty.atomic then
    test = function(x)
      return x.kind == "atomic" and A.is(x.type, ty.atomic)
    end
  else
    local passes = tester(ty)
    test = function(x)
      return x.kind ~= "atomic" and (not passes or passes(x))
    end
  end
  local many = ty.many
  return function(seq)
    local n = #seq
    if n == 0 and (many == "" or many == "+") or n > 1 and (many == "" or many == "?") then
      return false
    end
    for _, x in ipairs(seq) do
      if not test(x) then
        return false
      end
    end
    return true
  end
end

-- Functions -----------------------------------------------------------------------------

-- Each is { least, most arguments, function (cx, sequences ...) }.
local F = {}
M.FUNCTIONS = F
M.UNSUPPORTED = {}
for name in
  ([[id idref doc doc-available collection resolve-uri resolve-QName base-uri document-uri
  static-base-uri namespace-uri-for-prefix in-scope-prefixes iri-to-uri escape-html-uri trace]]):gmatch(
    "%S+"
  )
do
  M.UNSUPPORTED[name] = true
end

local function str(s)
  return { new("string", s) }
end

local function int(n)
  return { A.integer(n) }
end

-- An argument that is a string or nothing (then nil).
local function string_arg(seq, name)
  local a = single(seq, "fn:" .. name)
  if not a then
    return nil
  elseif A.PRIMITIVE[a.type] ~= "string" and a.type ~= "untypedAtomic" and a.type ~= "anyURI" then
    err("XPTY0004", "fn:%s takes a string, not xs:%s", name, a.type)
  end
  return a.v
end

local function number_arg(seq, name)
  local a = single(seq, "fn:" .. name)
  if a and a.type == "untypedAtomic" then
    a = cast(a, "double")
  elseif a and not A.is_number(a) then
    err("XPTY0004", "fn:%s takes a number, not xs:%s", name, a.type)
  end
  return a
end

local function integer_arg(seq, name)
  local a = number_arg(seq, name)
  if not a or not A.is(a.type, "integer") then
    if a and a.type == "double" and atomize(seq)[1].type == "untypedAtomic" then
      return A.number(cast(atomize(seq)[1], "integer"))
    end
    err("XPTY0004", "fn:%s takes an integer", name)
  end
  return A.number(a)
end

local CODEPOINT = "http://www.w3.org/2005/xpath-functions/collation/codepoint"
local function collation(seq, name)
  if seq and string_arg(seq, name) ~= CODEPOINT then
    err("FOCH0002", "there is only the codepoint collation")
  end
end

local function context(cx)
  if not cx.item then
    err("XPDY0002", "there is no context item")
  end
  return cx.item
end

local function node_arg(cx, seq, name)
  local x
  if seq then
    x = seq[1]
  else
    x = context(cx)
  end
  if seq and seq[2] or x and x.kind == "atomic" then
    err("XPTY0004", "fn:%s takes a node", name)
  end
  return x
end

local function text_of(x)
  return x.kind == "atomic" and A.text(x) or string_value(x)
end
M.text_of = text_of

F["true"] = {
  0,
  0,
  function()
    return { TRUE }
  end,
}
F["false"] = {
  0,
  0,
  function()
    return { FALSE }
  end,
}
F["not"] = {
  1,
  1,
  function(_, a)
    return bool(not truth(a))
  end,
}
F.boolean = {
  1,
  1,
  function(_, a)
    return bool(truth(a))
  end,
}
F.position = {
  0,
  0,
  function(cx)
    context(cx)
    return int(cx.pos)
  end,
}
F.last = {
  0,
  0,
  function(cx)
    context(cx)
    return int(cx.size)
  end,
}
F.count = {
  1,
  1,
  function(_, a)
    return int(#a)
  end,
}
F.empty = {
  1,
  1,
  function(_, a)
    return bool(not a[1])
  end,
}
F.exists = {
  1,
  1,
  function(_, a)
    return bool(a[1])
  end,
}
F.data = {
  1,
  1,
  function(_, a)
    return atomize(a)
  end,
}
F.string = {
  0,
  1,
  function(cx, a)
    if a and a[2] then
      err("XPTY0004", "fn:string takes one item, not %d", #a)
    end
    local x = a and a[1] or not a and context(cx) or nil
    return str(x and text_of(x) or "")
  end,
}
F.number = {
  0,
  1,
  function(cx, a)
    local x = single(a or { context(cx) }, "fn:number")
    local n = x and A.cast(x, "double")
    return { n or new("double", 0 / 0) }
  end,
}
F["string-length"] = {
  0,
  1,
  function(cx, a)
    local s = a and string_arg(a, "string-length") or not a and text_of(context(cx)) or ""
    return int(U8.length(s))
  end,
}
F["normalize-space"] = {
  0,
  1,
  function(cx, a)
    local s = a and string_arg(a, "normalize-space") or not a and text_of(context(cx)) or ""
    return str(A.collapsed(s))
  end,
}
F.concat = {
  2,
  huge,
  function(_, ...)
    local out = {}
    for i = 1, select("#", ...) do
      local a = single((select(i, ...)), "fn:concat")
      out[i] = a and A.text(a) or ""
    end
    return str(table.concat(out))
  end,
}
F["string-join"] = {
  2,
  2,
  function(_, a, sep)
    local out = {}
    for i, x in ipairs(atomize(a)) do
      out[i] = string_arg({ x }, "string-join")
    end
    return str(table.concat(out, string_arg(sep, "string-join") or ""))
  end,
}

-- The nearest whole number, a half upwards.
local function round_half(x)
  return (x ~= x or x == huge or x == -huge) and x or floor(x + 0.5)
end

F.substring = {
  2,
  3,
  function(_, a, from, len)
    local s = string_arg(a, "substring") or ""
    local first = number_arg(from, "substring")
    local count = len and number_arg(len, "substring")
    if not first or len and not count then
      err("XPTY0004", "fn:substring takes numbers")
    end
    local lo = round_half(A.number(first))
    local hi = count and lo + round_half(A.number(count)) or huge
    if lo ~= lo or hi ~= hi then
      return str("")
    end
    local i, n = 1, 1
    while n < lo and i <= #s do
      i, n = U8.skip(s, i), n + 1
    end
    local first_byte = i
    while n < hi and i <= #s do
      i, n = U8.skip(s, i), n + 1
    end
    return str(s:sub(first_byte, i - 1))
  end,
}
F["substring-before"] = {
  2,
  3,
  function(_, a, b, c)
    collation(c, "substring-before")
    local s, t = string_arg(a, "substring-before") or "", string_arg(b, "substring-before") or ""
    local i = t ~= "" and s:find(t, 1, true)
    return str(i and s:sub(1, i - 1) or "")
  end,
}
F["substring-after"] = {
  2,
  3,
  function(_, a, b, c)
    collation(c, "substring-after")
    local s, t = string_arg(a, "substring-after") or "", string_arg(b, "substring-after") or ""
    if t == "" then
      return str(s)
    end
    local _, j = s:find(t, 1, true)
    return str(j and s:sub(j + 1) or "")
  end,
}

local function test_strings(name, fn)
  F[name] = {
    2,
    3,
    function(_, a, b, c)
      collation(c, name)
      return bool(fn(string_arg(a, name) or "", string_arg(b, name) or ""))
    end,
  }
end
test_strings("contains", function(s, t)
  return s:find(t, 1, true) ~= nil
end)
test_strings("starts-with", function(s, t)
  return s:sub(1, #t) == t
end)
test_strings("ends-with", function(s, t)
  return t == "" or s:sub(-#t) == t
end)

F["upper-case"] = {
  1,
  1,
  function(_, a)
    return str(require("flatql.unicode").to_upper(string_arg(a, "upper-case") or ""))
  end,
}
F["lower-case"] = {
  1,
  1,
  function(_, a)
    return str(require("flatql.unicode").to_lower(string_arg(a, "lower-case") or ""))
  end,
}

local CHARACTER = "[^\128-\191][\128-\191]*"
F.translate = {
  3,
  3,
  function(_, a, from, to)
    local s = string_arg(a, "translate") or ""
    local map, list = {}, {}
    for c in (string_arg(to, "translate") or ""):gmatch(CHARACTER) do
      list[#list + 1] = c
    end
    local i = 0
    for c in (string_arg(from, "translate") or ""):gmatch(CHARACTER) do
      i = i + 1
      map[c] = map[c] or list[i] or ""
    end
    return str((s:gsub(CHARACTER, map)))
  end,
}
F.compare = {
  2,
  3,
  function(_, a, b, c)
    collation(c, "compare")
    local s, t = string_arg(a, "compare"), string_arg(b, "compare")
    if not s or not t then
      return EMPTY
    end
    return int(s < t and -1 or s > t and 1 or 0)
  end,
}
F["codepoint-equal"] = {
  2,
  2,
  function(_, a, b)
    local s, t = string_arg(a, "codepoint-equal"), string_arg(b, "codepoint-equal")
    return s and t and bool(s == t) or EMPTY
  end,
}
F["codepoints-to-string"] = {
  1,
  1,
  function(_, a)
    local out = {}
    for i, x in ipairs(atomize(a)) do
      local n = integer_arg({ x }, "codepoints-to-string")
      if n < 1 or n > 0x10FFFF or n >= 0xD800 and n < 0xE000 then
        err("FOCH0001", "%d is no character", n)
      end
      out[i] = U8.encode(n)
    end
    return str(table.concat(out))
  end,
}
F["string-to-codepoints"] = {
  1,
  1,
  function(_, a)
    local s, out, i = string_arg(a, "string-to-codepoints") or "", {}, 1
    while i <= #s do
      local cp, after = U8.read(s, i)
      out[#out + 1], i = A.integer(cp), after
    end
    return out
  end,
}
F["normalize-unicode"] = {
  1,
  2,
  function(_, a, form)
    local s = string_arg(a, "normalize-unicode") or ""
    local f = form and (string_arg(form, "normalize-unicode") or ""):upper():match("^%s*(.-)%s*$")
      or "NFC"
    if f == "" then
      return str(s)
    elseif f ~= "NFC" and f ~= "NFD" and f ~= "NFKC" and f ~= "NFKD" then
      err("FOCH0003", "there is no normalization form %s", f)
    end
    return str(require("flatql.normalize").normalize(s, f))
  end,
}
F["encode-for-uri"] = {
  1,
  1,
  function(_, a)
    local s = string_arg(a, "encode-for-uri") or ""
    return str((s:gsub("[^%w%-_%.~]", function(c)
      return ("%%%02X"):format(c:byte())
    end)))
  end,
}

-- A pattern (F&O 7.6.1), which may not match an empty text where parts are cut out by it.
local function pattern(a, flags, name, cuts)
  local regex = require("flatql.regex")
  local p, f = string_arg(a, name), flags and string_arg(flags, name) or ""
  if not p then
    err("XPTY0004", "fn:%s takes a pattern", name)
  end
  local ok, re = pcall(regex.compile, p, f)
  if not ok then
    err("FORX0002", "%s", type(re) == "table" and re.message or tostring(re))
  elseif cuts and regex.test(re, "") then
    err("FORX0003", "the pattern of fn:%s matches an empty text", name)
  end
  return re, regex
end

F.matches = {
  2,
  3,
  function(_, a, p, flags)
    local re, regex = pattern(p, flags, "matches")
    return bool(regex.test(re, string_arg(a, "matches") or ""))
  end,
}
F.tokenize = {
  2,
  3,
  function(_, a, p, flags)
    local re, regex = pattern(p, flags, "tokenize", true)
    local s, out, i = string_arg(a, "tokenize") or "", {}, 1
    if s == "" then
      return EMPTY
    end
    while true do
      local from, after = regex.find(re, s, i)
      if not from then
        out[#out + 1] = new("string", s:sub(i))
        return out
      end
      out[#out + 1] = new("string", s:sub(i, from - 1))
      i = after --[[@as integer]]
    end
  end,
}
F.replace = {
  3,
  4,
  function(_, a, p, with, flags)
    local re, regex = pattern(p, flags, "replace", true)
    local s, r = string_arg(a, "replace") or "", string_arg(with, "replace") or ""
    local literal = flags and (string_arg(flags, "replace") or ""):find("q", 1, true)
    local parts, k = {}, 1 -- texts, and groups' numbers
    while k <= #r do
      local plain = literal and r or r:match("^[^\\$]+", k)
      local digits = not plain and r:match("^%$(%d+)", k)
      if plain then
        parts[#parts + 1], k = plain, k + #plain
      elseif digits then
        while #digits > 1 and tonumber(digits) > re.groups do
          digits = digits:sub(1, -2)
        end
        parts[#parts + 1], k = tonumber(digits), k + 1 + #digits
      elseif r:find("^\\[\\$]", k) then
        parts[#parts + 1], k = r:sub(k + 1, k + 1), k + 2
      else
        err("FORX0004", 'the replacement "%s" has \\ or $ where it cannot be', r)
      end
    end
    local out, i = {}, 1
    while true do
      local from, after, groups = regex.find(re, s, i, true)
      if not from then
        out[#out + 1] = s:sub(i)
        return str(table.concat(out))
      end
      ---@cast groups table
      out[#out + 1] = s:sub(i, from - 1)
      for _, x in ipairs(parts) do
        if type(x) == "string" then
          out[#out + 1] = x
        elseif x == 0 then
          out[#out + 1] = s:sub(from, after - 1)
        elseif groups[2 * x] and groups[2 * x + 1] then
          out[#out + 1] = s:sub(groups[2 * x], groups[2 * x + 1] - 1)
        end
      end
      i = after --[[@as integer]]
    end
  end,
}

-- Names ...
local function qualified(x)
  if not x or not x.name then
    return nil
  end
  return new("QName", { x.prefix or nil, x.name, x.uri or nil })
end
F.name = {
  0,
  1,
  function(cx, a)
    local q = qualified(node_arg(cx, a, "name"))
    return str(q and A.text(q) or "")
  end,
}
F["local-name"] = {
  0,
  1,
  function(cx, a)
    local x = node_arg(cx, a, "local-name")
    return str(x and x.name or "")
  end,
}
F["namespace-uri"] = {
  0,
  1,
  function(cx, a)
    local x = node_arg(cx, a, "namespace-uri")
    return { new("anyURI", x and x.uri or "") }
  end,
}
F["node-name"] = {
  1,
  1,
  function(cx, a)
    return { qualified(node_arg(cx, a, "node-name")) }
  end,
}
F.nilled = {
  1,
  1,
  function(cx, a)
    local x = node_arg(cx, a, "nilled")
    return x and x.kind == "element" and bool(x.nilled == true) or EMPTY
  end,
}
F.root = {
  0,
  1,
  function(cx, a)
    local x = node_arg(cx, a, "root")
    return { x and root_of(x) }
  end,
}
F.lang = {
  1,
  2,
  function(cx, a, b)
    local want = (string_arg(a, "lang") or ""):lower()
    local x = node_arg(cx, b, "lang")
    while x do
      for _, at in ipairs(x.attrs or EMPTY) do
        if at.name == "lang" and at.prefix == "xml" then
          local has = at.value:lower()
          return bool(has == want or has:sub(1, #want + 1) == want .. "-")
        end
      end
      x = x.parent
    end
    return { FALSE }
  end,
}
F.QName = {
  2,
  2,
  function(_, a, b)
    local uri, s = string_arg(a, "QName") or "", string_arg(b, "QName") or ""
    local prefix, name = require("flatql.xmlparse").qname(s)
    if not name or prefix and uri == "" then
      err("FOCA0002", '"%s" is no name', s)
    end
    return { new("QName", { prefix, name, uri ~= "" and uri or nil }) }
  end,
}
local function qname_part(name, t, k)
  F[name] = {
    1,
    1,
    function(_, a)
      local x = single(a, "fn:" .. name)
      if x and x.type ~= "QName" then
        err("XPTY0004", "fn:%s takes an xs:QName", name)
      end
      local v = x and (x.v[k] or t == "anyURI" and "") or nil
      return { v and new(t, v) or nil }
    end,
  }
end
qname_part("prefix-from-QName", "NCName", 1)
qname_part("local-name-from-QName", "NCName", 2)
qname_part("namespace-uri-from-QName", "anyURI", 3)

-- Numbers ...
local function rounding(name, exact, inexact)
  F[name] = {
    1,
    1,
    function(_, a)
      local x = number_arg(a, name)
      if not x then
        return EMPTY
      elseif type(x.v) == "number" then
        return { new(x.type, inexact(x.v)) }
      end
      return { new(A.is(x.type, "integer") and "integer" or "decimal", exact(x.v)) }
    end,
  }
end
rounding("abs", D.abs, function(x)
  return x <= 0 and 0 - x or x
end)
local function whole(x)
  return x ~= x or x == huge or x == -huge or x == 0
end
rounding("floor", D.floor, function(x)
  return whole(x) and x or floor(x) * 1.0
end)
rounding("ceiling", D.ceil, function(x)
  return whole(x) and x or -(floor(-x) * 1.0)
end)
rounding("round", function(v)
  return D.floor(D.add(v, D.new("0.5")))
end, function(x)
  if whole(x) then
    return x
  end
  local r = floor(x)
  r = x - r >= 0.5 and r + 1 or r
  return r == 0 and x < 0 and -1 / huge or r * 1.0
end)
F["round-half-to-even"] = {
  1,
  2,
  function(_, a, p)
    local x = number_arg(a, "round-half-to-even")
    local scale = p and integer_arg(p, "round-half-to-even") or 0
    if not x or type(x.v) == "number" and whole(x.v) then
      return { x }
    end
    local v = type(x.v) == "number" and D.new(("%.17g"):format(x.v)) or x.v
    local r = D.round(v, scale)
    local half = D.new("5e" .. ("%d"):format(-scale - 1))
    if D.compare(D.abs(D.sub(r, v)), half) == 0 then -- (the even one of the two)
      local unit = D.new("2e" .. ("%d"):format(-scale))
      if not D.is_zero(D.mod(r, unit)) then
        r = D.sub(
          r,
          v.neg and D.new("-1e" .. ("%d"):format(-scale)) or D.new("1e" .. ("%d"):format(-scale))
        )
      end
    end
    if type(x.v) == "number" then
      return { cast(new("decimal", r), x.type) }
    end
    return { new(A.is(x.type, "integer") and "integer" or "decimal", trimmed(r)) }
  end,
}

-- What sum, avg, min and max take: numbers (what is untyped is a double) and durations.
local function summed(a, name)
  local list = {}
  for i, x in ipairs(atomize(a)) do
    list[i] = x.type == "untypedAtomic" and cast(x, "double") or x
    if not A.is_number(list[i]) and not SPAN[list[i].type] then
      err("FORG0006", "fn:%s does not take xs:%s", name, x.type)
    end
  end
  local total = list[1]
  for i = 2, #list do
    if A.is_number(total) ~= A.is_number(list[i]) then
      err("FORG0006", "fn:%s takes numbers or durations of one type", name)
    end
    total = arith("+", total, list[i])
  end
  return total, #list
end
F.sum = {
  1,
  2,
  function(_, a, zero)
    local total = summed(a, "sum")
    if total then
      return { total }
    end
    return zero and atomize(zero) or int(0)
  end,
}
F.avg = {
  1,
  1,
  function(_, a)
    local total, n = summed(a, "avg")
    return total and { arith("div", total, A.integer(n)) } or EMPTY
  end,
}
local function extreme(name, sign)
  F[name] = {
    1,
    2,
    function(_, a, c)
      collation(c, name)
      local best, top
      for _, x in ipairs(atomize(a)) do
        x = x.type == "untypedAtomic" and cast(x, "double") or x
        if A.is_number(x) then
          top = math.max(top or 0, RANK[A.PRIMITIVE[x.type]])
        end
        local r = best and A.compare(x, best)
        if r == false or x.type == "duration" or x.type == "QName" then
          err("FORG0006", "fn:%s does not take xs:%s", name, x.type)
        elseif not best or r == sign or A.is_number(x) and A.number(x) ~= A.number(x) then
          best = x
        end
        if A.is_number(best) and A.number(best) ~= A.number(best) then
          return { best }
        end
      end
      if best and top and top > 1 then
        best = cast(best, top == 3 and "double" or "float")
      end
      return { best }
    end,
  }
end
extreme("min", -1)
extreme("max", 1)

-- Sequences ...
F["zero-or-one"] = {
  1,
  1,
  function(_, a)
    return a[2] and err("FORG0003", "fn:zero-or-one has %d items", #a) or a
  end,
}
F["one-or-more"] = {
  1,
  1,
  function(_, a)
    return not a[1] and err("FORG0004", "fn:one-or-more has no item") or a
  end,
}
F["exactly-one"] = {
  1,
  1,
  function(_, a)
    return #a ~= 1 and err("FORG0005", "fn:exactly-one has %d items", #a) or a
  end,
}
F.unordered = {
  1,
  1,
  function(_, a)
    return a
  end,
}
F.reverse = {
  1,
  1,
  function(_, a)
    local out, n = {}, #a
    for i = 1, n do
      out[i] = a[n + 1 - i]
    end
    return out
  end,
}
F.remove = {
  2,
  2,
  function(_, a, p)
    local at, out = integer_arg(p, "remove"), {}
    for i, x in ipairs(a) do
      if i ~= at then
        out[#out + 1] = x
      end
    end
    return out
  end,
}
F["insert-before"] = {
  3,
  3,
  function(_, a, p, b)
    local at, out = math.min(math.max(integer_arg(p, "insert-before"), 1), #a + 1), {}
    for i = 1, #a + 1 do
      if i == at then
        for _, x in ipairs(b) do
          out[#out + 1] = x
        end
      end
      out[#out + 1] = a[i]
    end
    return out
  end,
}
F.subsequence = {
  2,
  3,
  function(_, a, from, len)
    local first, count = number_arg(from, "subsequence"), len and number_arg(len, "subsequence")
    if not first or len and not count then
      err("XPTY0004", "fn:subsequence takes numbers")
    end
    local lo = round_half(A.number(first))
    local hi = count and lo + round_half(A.number(count)) or huge
    local out = {}
    for i, x in ipairs(a) do
      if i >= lo and i < hi then
        out[#out + 1] = x
      end
    end
    return out
  end,
}

-- Whether two values are eq, where those of types that do not compare are not; NaN is itself.
local function same(a, b)
  local c = A.compare(a, b, true)
  return c == 0 or c == nil and A.number(a) ~= A.number(a) and A.number(b) ~= A.number(b)
end

F["distinct-values"] = {
  1,
  2,
  function(_, a, c)
    collation(c, "distinct-values")
    local out, lots = {}, {}
    for _, x in ipairs(atomize(a)) do
      local key = A.is_number(x) and A.number(x) or type(x.v) == "string" and x.v or x.type
      if key ~= key then
        key = "NaN"
      end
      local lot = lots[key]
      if not lot then
        lot = {}
        lots[key] = lot
      end
      local had = false
      for _, y in ipairs(lot) do
        had = had or same(x, y)
      end
      if not had then
        lot[#lot + 1], out[#out + 1] = x, x
      end
    end
    return out
  end,
}
F["index-of"] = {
  2,
  3,
  function(_, a, b, c)
    collation(c, "index-of")
    local want, out = single(b, "fn:index-of"), {}
    if not want then
      err("XPTY0004", "fn:index-of takes one value")
    end
    for i, x in ipairs(atomize(a)) do
      if A.compare(x, want, true) == 0 then
        out[#out + 1] = A.integer(i)
      end
    end
    return out
  end,
}

local function deep_equal(x, y)
  if x.kind ~= y.kind then
    return false
  elseif x.kind == "atomic" then
    return same(x, y)
  elseif x.name ~= y.name or (x.uri or "") ~= (y.uri or "") then
    return false
  elseif not x.children then
    return x.value == y.value
  end
  local attrs = y.attrs or EMPTY
  if #(x.attrs or EMPTY) ~= #attrs then
    return false
  end
  for _, a in ipairs(x.attrs or EMPTY) do
    local found = false
    for _, b in ipairs(attrs) do
      found = found or deep_equal(a, b)
    end
    if not found then
      return false
    end
  end
  local function content(n)
    local list = {}
    for _, c in ipairs(n.children) do
      if c.kind == "element" or c.kind == "text" then
        list[#list + 1] = c
      end
    end
    return list
  end
  local p, q = content(x), content(y)
  if #p ~= #q then
    return false
  end
  for i = 1, #p do
    if not deep_equal(p[i], q[i]) then
      return false
    end
  end
  return true
end
F["deep-equal"] = {
  2,
  3,
  function(_, a, b, c)
    collation(c, "deep-equal")
    if #a ~= #b then
      return { FALSE }
    end
    for i = 1, #a do
      if not deep_equal(a[i], b[i]) then
        return { FALSE }
      end
    end
    return { TRUE }
  end,
}
F.error = {
  0,
  3,
  function(_, code, what)
    local q = code and single(code, "fn:error")
    err(
      q and q.type == "QName" and q.v[2] or "FOER0000",
      "%s",
      what and string_arg(what, "error") or "fn:error"
    )
  end,
}

-- Dates and times ...
local function now(cx, kind)
  if cx.o.not_pure then
    cx.o.not_pure()
  end
  local v = dt.current(cx.o.now(), "timestamptz", 6)
  local us = v.us + (T.east or 0) * US_SEC
  local tz = floor((T.east or 0) / 60)
  local d = v.d + floor(us / US_DAY)
  return {
    new(kind, {
      d = kind == "time" and 0 or d,
      us = kind == "date" and 0 or us % US_DAY,
      tz = tz,
    }),
  }
end
F["current-dateTime"] = {
  0,
  0,
  function(cx)
    return now(cx, "dateTime")
  end,
}
F["current-date"] = {
  0,
  0,
  function(cx)
    return now(cx, "date")
  end,
}
F["current-time"] = {
  0,
  0,
  function(cx)
    return now(cx, "time")
  end,
}
F["implicit-timezone"] = {
  0,
  0,
  function()
    return { new("dayTimeDuration", { m = 0, us = (T.east or 0) * US_SEC }) }
  end,
}
F.dateTime = {
  2,
  2,
  function(_, a, b)
    local d, t = single(a, "fn:dateTime"), single(b, "fn:dateTime")
    if not d or not t then
      return EMPTY
    end
    d, t =
      d.type == "untypedAtomic" and cast(d, "date") or d,
      t.type == "untypedAtomic" and cast(t, "time") or t
    if d.type ~= "date" or t.type ~= "time" then
      err("XPTY0004", "fn:dateTime takes an xs:date and an xs:time")
    elseif d.v.tz and t.v.tz and d.v.tz ~= t.v.tz then
      err("FORG0008", "the date and the time have different time zones")
    end
    return { new("dateTime", { d = d.v.d, us = t.v.us, tz = d.v.tz or t.v.tz }) }
  end,
}

local function seconds(us)
  return new("decimal", D.new(("%.6f"):format(us / US_SEC)))
end

-- The parts of a value of one type, each a function of its own: year-from-date and the like.
local function parts(t, list)
  for part, fn in pairs(list) do
    local name = part .. "-from-" .. t
    F[name] = {
      1,
      1,
      function(_, a)
        local x = single(a, "fn:" .. name)
        if not x then
          return EMPTY
        end
        if x.type == "untypedAtomic" then
          x = cast(x, t)
        elseif not A.is(x.type, t) then
          err("XPTY0004", "fn:%s takes an xs:%s", name, t)
        end
        local r = fn(x.v)
        return { type(r) == "number" and A.integer(r) or r or nil }
      end,
    }
  end
end

local DAY = {
  year = function(v)
    return (dt.civil(v.d))
  end,
  month = function(v)
    return (select(2, dt.civil(v.d)))
  end,
  day = function(v)
    return (select(3, dt.civil(v.d)))
  end,
}
local HOUR = {
  hours = function(v)
    return floor(v.us / dt.US_HOUR)
  end,
  minutes = function(v)
    return floor(v.us / dt.US_MIN) % 60
  end,
  seconds = function(v)
    return seconds(v.us % dt.US_MIN)
  end,
}
local function timezone(v)
  return v.tz and new("dayTimeDuration", { m = 0, us = v.tz * dt.US_MIN })
end
local function trunc(x)
  return x < 0 and -floor(-x) or floor(x)
end
parts("date", { year = DAY.year, month = DAY.month, day = DAY.day, timezone = timezone })
parts(
  "time",
  { hours = HOUR.hours, minutes = HOUR.minutes, seconds = HOUR.seconds, timezone = timezone }
)
parts("dateTime", {
  year = DAY.year,
  month = DAY.month,
  day = DAY.day,
  hours = HOUR.hours,
  minutes = HOUR.minutes,
  seconds = HOUR.seconds,
  timezone = timezone,
})
parts("duration", {
  years = function(v)
    return trunc(v.m / 12)
  end,
  months = function(v)
    return v.m - trunc(v.m / 12) * 12
  end,
  days = function(v)
    return trunc(v.us / US_DAY)
  end,
  hours = function(v)
    return trunc((v.us - trunc(v.us / US_DAY) * US_DAY) / dt.US_HOUR)
  end,
  minutes = function(v)
    return trunc((v.us - trunc(v.us / dt.US_HOUR) * dt.US_HOUR) / dt.US_MIN)
  end,
  seconds = function(v)
    return seconds(v.us - trunc(v.us / dt.US_MIN) * dt.US_MIN)
  end,
})

---A date, time or dateTime in a time zone (minutes east), or without one (nil).
---@param x table
---@param tz integer?
---@return table
function M.in_zone(x, tz)
  local v = x.v
  if not tz or not v.tz then
    return new(x.type, { d = v.d, us = v.us, tz = tz })
  end
  local us = v.us + (tz - v.tz) * dt.US_MIN
  local d = x.type == "time" and 0 or v.d + floor(us / US_DAY)
  return new(x.type, { d = d, us = x.type == "date" and 0 or us % US_DAY, tz = tz })
end

for _, t in ipairs({ "dateTime", "date", "time" }) do
  local name = "adjust-" .. t .. "-to-timezone"
  F[name] = {
    1,
    2,
    function(_, a, z)
      local x = single(a, "fn:" .. name)
      if not x then
        return EMPTY
      end
      x = x.type == "untypedAtomic" and cast(x, t) or x
      if x.type ~= t then
        err("XPTY0004", "fn:%s takes an xs:%s", name, t)
      end
      local tz ---@type number?
      if z then
        local d = single(z, "fn:" .. name)
        if d and d.type ~= "dayTimeDuration" then
          err("XPTY0004", "fn:%s takes an xs:dayTimeDuration", name)
        end
        tz = d and d.v.us / dt.US_MIN
        if tz and (tz ~= floor(tz) or tz > 840 or tz < -840) then
          err("FODT0003", "%s is no time zone", A.text(d))
        end
      else
        tz = floor((T.east or 0) / 60)
      end
      return { M.in_zone(x, tz) }
    end,
  }
end

-- Expressions ---------------------------------------------------------------------------

local compile -- below
local C = {}

-- What a new context has beside its item.
local function focus(cx, item, pos, size)
  return { env = cx.env, o = cx.o, item = item, pos = pos, size = size }
end

-- Whether an expression is no number, and does not ask for its place: a predicate for which it does
-- not matter which axis a node was found on.
local BOOLEAN = {
  ["not"] = true,
  exists = true,
  empty = true,
  boolean = true,
  contains = true,
  ["starts-with"] = true,
  ["ends-with"] = true,
  matches = true,
}
local function asks_place(e)
  if type(e) ~= "table" or e.kind == "atomic" then
    return false
  elseif e.op == "call" and (e.name == "position" or e.name == "last") then
    return true
  end
  for _, x in pairs(e) do
    if asks_place(x) then
      return true
    end
  end
  return false
end
local function placeless(preds)
  for _, p in ipairs(preds or EMPTY) do
    local op = p.op
    local last = op == "path" and (p[#p] or EMPTY).op == "step"
    local is = op == "general" or op == "value" or op == "and" or op == "or" or op == "node"
    if not (last or is or op == "call" and BOOLEAN[p.name]) or asks_place(p) then
      return false
    end
  end
  return true
end

-- The items for which each of the predicates holds, one after the other.
local function filtered(preds)
  local fns = {}
  for i, p in ipairs(preds) do
    local at = p.op == "literal" and p.item.type == "integer" and A.number(p.item)
    fns[i] = at or compile(p)
  end
  return function(cx, list)
    for _, fn in ipairs(fns) do
      if type(fn) == "number" then
        list = { list[fn] }
      else
        local out, n = {}, #list
        for i = 1, n do
          local r = fn(focus(cx, list[i], i, n))
          local x = r[1]
          local keep
          if x and not r[2] and x.kind == "atomic" and A.is_number(x) then
            keep = A.number(x) == i
          else
            keep = truth(r)
          end
          if keep then
            out[#out + 1] = list[i]
          end
        end
        list = out
      end
    end
    return list
  end
end

-- One step from one node.
local function step(e)
  local axis, test = AXIS[e.axis], tester(e.test)
  local preds = e.preds and filtered(e.preds)
  return function(cx, node)
    if node.kind == "atomic" then
      err("XPTY0020", "a step of a path from xs:%s, which is no node", node.type)
    end
    local list = {}
    axis(node, list)
    if test then
      local out, n = {}, 0
      for _, x in ipairs(list) do
        if test(x) then
          n = n + 1
          out[n] = x
        end
      end
      list = out
    end
    return preds and preds(cx, list) or list
  end
end

-- The axes whose nodes, of several nodes in order, may not be in order, or twice.
local STRAIGHT = { self = true, attribute = true }

function C.path(e)
  local steps = {}
  local k = 1
  while e[k] do
    local s, nxt = e[k], e[k + 1]
    if
      s.op == "step"
      and s.axis == "descendant-or-self"
      and s.test.kind == "node"
      and not s.preds
      and nxt
      and nxt.op == "step"
      and nxt.axis == "child"
      and placeless(nxt.preds)
    then
      -- a//b, that is a/descendant-or-self::node()/b, is a/descendant::b
      s = { op = "step", axis = "descendant", test = nxt.test, preds = nxt.preds }
      k = k + 1
    end
    local last = e[k + 1] == nil
    steps[#steps + 1] = {
      fn = s.op == "step" and step(s),
      other = s.op ~= "step" and compile(s),
      last = last,
      axis = s.axis,
    }
    k = k + 1
  end
  return function(cx)
    local list
    if e.root then
      local x = context(cx)
      local r = x.kind ~= "atomic" and root_of(x)
      if not r or r.kind ~= "document" then
        err(
          "XPDY0050",
          "a path from / needs a document node, not %s",
          r and type_name(r) or type_name(x)
        )
      end
      list = { r }
    end
    for i, s in ipairs(steps) do
      if s.fn and not list then
        list = s.fn(cx, context(cx))
        if s.axis:find("^prec") or s.axis:find("^anc") then
          list = in_order(list)
        end
      elseif s.fn then
        local n = #list
        if n == 1 then
          list = s.fn(focus(cx, list[1], 1, 1), list[1])
          if s.axis:find("^prec") or s.axis:find("^anc") then
            list = in_order(list)
          end
        else
          local out = {}
          for j = 1, n do
            for _, x in ipairs(s.fn(cx, list[j])) do
              out[#out + 1] = x
            end
          end
          list = STRAIGHT[s.axis] and out or in_order(out)
        end
      elseif not list then
        list = s.other(cx)
      else
        local out, n, nodes = {}, #list, 0
        for j = 1, n do
          if list[j].kind == "atomic" then
            err("XPTY0019", "a step of a path from xs:%s, which is no node", list[j].type)
          end
          for _, x in ipairs(s.other(focus(cx, list[j], j, n))) do
            out[#out + 1] = x
            nodes = nodes + (x.kind ~= "atomic" and 1 or 0)
          end
        end
        if nodes == #out then
          out = in_order(out)
        elseif nodes > 0 then
          err("XPTY0018", "a step of a path gives nodes and atomic values")
        end
        list = out
      end
      if i == #steps then
        break
      end
    end
    return list
  end
end

function C.step(e)
  return C.path({ op = "path", e })
end

function C.filter(e)
  local fn, preds = compile(e.expr), filtered(e.preds)
  return function(cx)
    return preds(cx, fn(cx))
  end
end

function C.literal(e)
  local seq = { e.item }
  return function()
    return seq
  end
end

function C.seq(e)
  if e[1] and not e[2] then
    return compile(e[1])
  end
  local fns = {}
  for i, x in ipairs(e) do
    fns[i] = compile(x)
  end
  return function(cx)
    local out, n = {}, 0
    for _, fn in ipairs(fns) do
      for _, x in ipairs(fn(cx)) do
        n = n + 1
        out[n] = x
      end
    end
    return out
  end
end

function C.var(e)
  local slot = e.slot
  return function(cx)
    return cx.env[slot]
  end
end

function C.context()
  return function(cx)
    return { context(cx) }
  end
end

function C.call(e)
  local fn, a, b, c =
    F[e.name][3], e[1] and compile(e[1]), e[2] and compile(e[2]), e[3] and compile(e[3])
  if e[4] then
    local fns = {}
    for i, x in ipairs(e) do
      fns[i] = compile(x)
    end
    return function(cx)
      local args = {}
      for i, f in ipairs(fns) do
        args[i] = f(cx)
      end
      return fn(cx, unpack(args, 1, #fns))
    end
  elseif c then
    return function(cx)
      return fn(cx, a(cx), b(cx), c(cx))
    end
  elseif b then
    return function(cx)
      return fn(cx, a(cx), b(cx))
    end
  elseif a then
    return function(cx)
      return fn(cx, a(cx))
    end
  end
  return fn
end

C["and"] = function(e)
  local a, b = compile(e.a), compile(e.b)
  return function(cx)
    return bool(truth(a(cx)) and truth(b(cx)))
  end
end

C["or"] = function(e)
  local a, b = compile(e.a), compile(e.b)
  return function(cx)
    return bool(truth(a(cx)) or truth(b(cx)))
  end
end

C["if"] = function(e)
  local a, b, c = compile(e.a), compile(e.b), compile(e.c)
  return function(cx)
    if truth(a(cx)) then
      return b(cx)
    end
    return c(cx)
  end
end

C["to"] = function(e)
  local a, b = compile(e.a), compile(e.b)
  local function bound(seq)
    local x = single(seq, "to")
    if x and x.type == "untypedAtomic" then
      x = cast(x, "integer")
    elseif x and not A.is(x.type, "integer") then
      err("XPTY0004", "to takes integers, not xs:%s", x.type)
    end
    return x and A.number(x)
  end
  return function(cx)
    local lo, hi, out = bound(a(cx)), bound(b(cx)), {}
    if not lo or not hi then
      return EMPTY
    elseif hi - lo > 1e7 then
      err("FOAR0002", "a sequence of more than 10000000 items")
    end
    for n = lo, hi do
      out[#out + 1] = A.integer(n)
    end
    return out
  end
end

function C.arith(e)
  local a, b, sign = compile(e.a), compile(e.b), e.sign
  return function(cx)
    local x, y = single(a(cx), sign), single(b(cx), sign)
    if not x or not y then
      return EMPTY
    end
    return { arith(sign, x, y) }
  end
end

function C.neg(e)
  local a, zero = compile(e.a), A.integer(0)
  return function(cx)
    local x = single(a(cx), "-")
    if not x then
      return EMPTY
    end
    x = x.type == "untypedAtomic" and cast(x, "double") or x
    if not A.is_number(x) then
      err("XPTY0004", "- does not take xs:%s", x.type)
    elseif e.plus then
      return { x }
    elseif type(x.v) == "number" then
      return { new(x.type, -x.v) }
    end
    return { arith("-", zero, x) }
  end
end

function C.general(e)
  local a, b, sign = compile(e.a), compile(e.b), e.sign
  return function(cx)
    local p, q = atomize(a(cx)), atomize(b(cx))
    for _, x in ipairs(p) do
      for _, y in ipairs(q) do
        if general(x, y, sign) then
          return { TRUE }
        end
      end
    end
    return { FALSE }
  end
end

function C.value(e)
  local a, b, sign = compile(e.a), compile(e.b), e.sign
  return function(cx)
    local x, y = single(a(cx), sign), single(b(cx), sign)
    if not x or not y then
      return EMPTY
    end
    return bool(compared(x, y, sign))
  end
end

function C.node(e)
  local a, b, sign = compile(e.a), compile(e.b), e.sign
  local function one(seq)
    if seq[2] or seq[1] and seq[1].kind == "atomic" then
      err("XPTY0004", "%s takes nodes, one on each side", sign)
    end
    return seq[1]
  end
  return function(cx)
    local x, y = one(a(cx)), one(b(cx))
    if not x or not y then
      return EMPTY
    elseif sign == "is" then
      return bool(x == y)
    end
    return bool(node_order(x, y) == (sign == "<<" and -1 or 1))
  end
end

local function node_set(op, keep)
  C[op] = function(e)
    local a, b = compile(e.a), compile(e.b)
    return function(cx)
      local p, q = a(cx), b(cx)
      for _, list in ipairs({ p, q }) do
        for _, x in ipairs(list) do
          if x.kind == "atomic" then
            err("XPTY0004", "%s takes nodes, not xs:%s", op, x.type)
          end
        end
      end
      return in_order(keep(p, q))
    end
  end
end
node_set("union", function(p, q)
  local out = {}
  for _, list in ipairs({ p, q }) do
    for _, x in ipairs(list) do
      out[#out + 1] = x
    end
  end
  return out
end)
local function among(want)
  return function(p, q)
    local has, out = {}, {}
    for _, x in ipairs(q) do
      has[x] = true
    end
    for _, x in ipairs(p) do
      if (has[x] or false) == want then
        out[#out + 1] = x
      end
    end
    return out
  end
end
node_set("intersect", among(true))
node_set("except", among(false))

function C.instance(e)
  local a, is = compile(e.a), matcher(e.type)
  return function(cx)
    return bool(is(a(cx)))
  end
end

function C.treat(e)
  local a, is = compile(e.a), matcher(e.type)
  return function(cx)
    local seq = a(cx)
    if not is(seq) then
      err("XPDY0050", "treat as: the value is not of that type")
    end
    return seq
  end
end

function C.cast(e)
  local a = compile(e.a)
  return function(cx)
    local x = single(a(cx), "cast")
    if x then
      return { cast(x, e.type) }
    elseif not e.optional then
      err("XPTY0004", "there is no value to cast to xs:%s", e.type)
    end
    return EMPTY
  end
end

function C.castable(e)
  local a = compile(e.a)
  return function(cx)
    local list = atomize(a(cx))
    if list[2] then
      return { FALSE }
    elseif not list[1] then
      return bool(e.optional)
    end
    return bool((A.cast(list[1], e.type)))
  end
end

local function quantified(every)
  return function(e)
    local fns, cond = {}, compile(e.cond)
    for i, b in ipairs(e.bindings) do
      fns[i] = { compile(b.expr), b.slot, b.type and matcher(b.type) }
    end
    local function run(cx, i)
      local b = fns[i]
      if not b then
        return truth(cond(cx))
      end
      for _, x in ipairs(b[1](cx)) do
        cx.env[b[2]] = { x }
        if b[3] and not b[3](cx.env[b[2]]) then
          err("XPTY0004", "an item is not of its variable's type")
        end
        if run(cx, i + 1) ~= every then
          return not every
        end
      end
      return every
    end
    return function(cx)
      return bool(run(cx, 1))
    end
  end
end
C.some, C.every = quantified(false), quantified(true)

-- Whether key a comes before key b of order by: nil when they are alike.
local function key_before(a, b, spec, greatest)
  if not a or not b then
    if not a and not b then
      return nil
    end
    local first = (a == nil) ~= greatest
    return first ~= (spec.desc or false)
  end
  local c = A.compare(a, b)
  if c == false then
    err("XPTY0004", "order by: xs:%s and xs:%s cannot be compared", a.type, b.type)
  elseif c == nil then -- (NaN is next to the empty one)
    local x, y = A.number(a) ~= A.number(a), A.number(b) ~= A.number(b)
    if x == y then
      return nil
    end
    return (x ~= greatest) ~= (spec.desc or false)
  elseif c == 0 then
    return nil
  end
  return (c == -1) ~= (spec.desc or false)
end

function C.flwor(e)
  local clauses, slots, order = {}, {}, nil
  for i, c in ipairs(e.clauses) do
    local x = { op = c.op, expr = c.expr and compile(c.expr), slot = c.slot, at = c.at }
    x.is = c.type and matcher(c.type)
    slots[#slots + 1], slots[#slots + 2] = c.slot, c.at
    if c.op == "order" then
      order = c.specs
      for _, spec in ipairs(order) do
        spec.fn = compile(spec.expr)
      end
    end
    clauses[i] = x
  end
  local result = compile(e.result)
  return function(cx)
    local env, out, tuples = cx.env, {}, {}
    local function emit()
      for _, x in ipairs(result(cx)) do
        out[#out + 1] = x
      end
    end
    local function run(i)
      local c = clauses[i]
      if not c then
        emit()
      elseif c.op == "for" then
        for n, x in ipairs(c.expr(cx)) do
          env[c.slot] = { x }
          if c.at then
            env[c.at] = int(n)
          end
          if c.is and not c.is(env[c.slot]) then
            err("XPTY0004", "an item is not of its variable's type")
          end
          run(i + 1)
        end
      elseif c.op == "let" then
        env[c.slot] = c.expr(cx)
        if c.is and not c.is(env[c.slot]) then
          err("XPTY0004", "a value is not of its variable's type")
        end
        run(i + 1)
      elseif c.op == "where" then
        if truth(c.expr(cx)) then
          run(i + 1)
        end
      else
        local t = { n = #tuples + 1, values = {}, keys = {} }
        for _, s in ipairs(slots) do
          t.values[s] = env[s]
        end
        for k, spec in
          ipairs(order --[[@as table]])
        do
          local x = single(spec.fn(cx), "order by")
          t.keys[k] = x and x.type == "untypedAtomic" and new("string", x.v) or x or false
        end
        tuples[t.n] = t
      end
    end
    run(1)
    if order then
      table.sort(tuples, function(a, b)
        if a == b then
          return false
        end
        for k, spec in ipairs(order) do
          local greatest = spec.greatest
          if greatest == nil then
            greatest = cx.o.empty_greatest or false
          end
          local before = key_before(a.keys[k] or nil, b.keys[k] or nil, spec, greatest)
          if before ~= nil then
            return before
          end
        end
        return a.n < b.n
      end)
      for _, t in ipairs(tuples) do
        for s, v in pairs(t.values) do
          env[s] = v
        end
        emit()
      end
    end
    return out
  end
end

-- Constructors (XQuery 1.0, 3.7).

-- The items a constructor's contents are, as a text: atomic values with spaces between them.
local function joined(fns)
  return function(cx)
    local out = {}
    for _, fn in ipairs(fns) do
      if type(fn) == "string" then
        out[#out + 1] = fn
      else
        local list = {}
        for i, a in ipairs(atomize(fn(cx))) do
          list[i] = A.text(a)
        end
        out[#out + 1] = table.concat(list, " ")
      end
    end
    return table.concat(out)
  end
end

local function contents(e)
  local fns, fresh = {}, {}
  for i, x in ipairs(e) do
    if type(x) == "string" then
      fns[i] = x
    elseif x.op == "enclosed" then
      fns[i] = compile(x.a)
    else -- (a direct constructor in another one: a node of nobody else)
      fns[i], fresh[i] = compile(x), true
    end
  end
  return fns, fresh
end

-- A constructor's name, one of the text or an expression's: { prefix, local name, uri }.
local function named(e, what)
  if not e.name.op then
    return function()
      return e.name
    end
  end
  local fn = compile(e.name)
  return function(cx)
    local x = single(fn(cx), what .. "'s name")
    if x and x.type == "QName" then
      return x.v
    end
    local s = x and (x.type == "untypedAtomic" or A.PRIMITIVE[x.type] == "string") and x.v
    if not s then
      err("XPTY0004", "%s's name is a string or an xs:QName", what)
    end
    local prefix, name = require("flatql.xmlparse").qname(A.collapsed(s))
    if not name then
      err("XQDY0074", '"%s" cannot be the name of %s', s, what)
    end
    local uri = prefix and (e.ns or EMPTY)[prefix]
    if prefix and not uri then
      err("XQDY0074", 'the namespace prefix "%s" is not declared', prefix)
    end
    return { prefix, name, uri or e.default or nil }
  end
end

function C.element(e)
  local map = require("flatql.xmlmap")
  local name, fns, fresh = named(e, "an element"), contents(e)
  local attrs = {}
  for i, a in ipairs(e.attrs) do
    attrs[i] = { name = a.name, text = joined((contents(a))) }
  end
  return function(cx)
    local n = name(cx)
    local node = map.element(nil, n[2], n[1], n[3])
    node.decls = e.decls[1] and e.decls or nil
    for i, a in ipairs(attrs) do
      node.attrs[i] = {
        kind = "attribute",
        name = a.name[2],
        prefix = a.name[1],
        uri = a.name[3],
        value = a.text(cx),
        parent = node,
      }
      if a.name[1] == "xml" and a.name[2] == "id" then
        node.attrs[i].value = A.collapsed(node.attrs[i].value)
      end
      if map.of_11(node.attrs[i].value) then
        node.version = "1.1"
      end
    end
    for i, fn in ipairs(fns) do
      if type(fn) == "string" then
        node.version = map.of_11(fn) and "1.1" or node.version
        map.add_text(node, fn)
      elseif fresh[i] then
        local x = fn(cx)[1]
        x.parent = node
        node.version = x.version or node.version
        node.children[#node.children + 1] = x
      else
        map.append_items(node, node, fn(cx))
      end
    end
    return { node }
  end
end

function C.document(e)
  local map = require("flatql.xmlmap")
  local fns = contents(e)
  return function(cx)
    local doc = { kind = "document", children = {} }
    for _, fn in ipairs(fns) do
      map.append_items(doc, doc, fn(cx))
    end
    return { doc }
  end
end

function C.attribute(e)
  local name, value = named(e, "an attribute"), joined((contents(e)))
  return function(cx)
    local n = name(cx)
    if n[1] == "xmlns" or not n[1] and n[2] == "xmlns" then
      err("XQDY0044", "an attribute cannot have the name xmlns")
    end
    return {
      { kind = "attribute", name = n[2], prefix = n[1], uri = n[3], value = value(cx) },
    }
  end
end

function C.text(e)
  local fn = e[1] and compile(e[1].a)
  return function(cx)
    local list = fn and atomize(fn(cx)) or EMPTY
    local out = {}
    for i, a in ipairs(list) do
      out[i] = A.text(a)
    end
    return out[1] and { { kind = "text", value = table.concat(out, " ") } } or EMPTY
  end
end

function C.comment(e)
  local value = joined((contents(e)))
  return function(cx)
    local s = value(cx)
    if s:find("--", 1, true) or s:sub(-1) == "-" then
      err("XQDY0072", "a comment cannot have -- in it, nor - at its end")
    end
    return { { kind = "comment", value = s } }
  end
end

function C.pi(e)
  local name, value = named(e, "a processing instruction"), joined((contents(e)))
  return function(cx)
    local n, s = name(cx), value(cx):match("^[ \t\r\n]*(.*)$")
    if n[1] or n[2]:lower() == "xml" then
      err("XQDY0064", 'a processing instruction cannot have the name "%s"', n[2])
    elseif s:find("?>", 1, true) then
      err("XQDY0026", "a processing instruction cannot have ?> in it")
    end
    return { { kind = "pi", name = n[2], value = s } }
  end
end

function compile(e)
  return C[e.op](e)
end

---An expression made ready to be evaluated.
---@param text string
---@param o { ns: table?, vars: table? } xquery.lua's
---@return table { vars, identity, run = function(vars, item, o): items }: vars by slot
function M.prepare(text, o)
  local q = require("flatql.xquery").parse(text, o)
  local body = compile(q.body)
  return {
    vars = q.vars,
    identity = q.identity,
    run = function(env, item, more)
      more.empty_greatest = q.empty_greatest
      return body({ env = env, o = more, item = item, pos = item and 1, size = item and 1 })
    end,
  }
end

return M
