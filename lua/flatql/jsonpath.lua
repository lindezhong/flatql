-- The SQL/JSON path language (ISO/IEC 9075-2:2023 9.46, 9.47): a path's text parsed into
-- items (PostgreSQL's jsonpath_scan.l, jsonpath_gram.y) and run over the trees of
-- jsonvalue.lua (jsonpath_exec.c). SQLite's paths of json_extract and -> are another
-- language: json.lua.
--
-- A path: { lax = boolean, item, vars = { names } }. An item: { op, next = the accessor
-- after it, ... }, op one of
--   root current last   null true false   num (v: decimal text)   str (v)   var (v: name)
--   key (v)   anykey   anyarray   index (list of { from, to? })   filter (a)
--   method (v: its name, args)
--   + - * / %   (a, b)   neg pos (a)
--   and or not exists unknown   == <> < <= > >= starts (a, b)   regex (a, re)
--                                                               predicates: pred = true
-- PostgreSQL's .** and string methods (.lower(), ...) are not the standard's: not here.
local E = require("flatql.error")
local D = require("flatql.decimal")
local U8 = require("flatql.utf8util")
local jsonvalue = require("flatql.jsonvalue")
local DT = require("flatql.datetime")
local T = require("flatql.types")
local template = require("flatql.template")
local regex = require("flatql.regex")

local byte, sub, find = string.byte, string.sub, string.find

local M = {}

-- The text's tokens: { type, value, pos }. Types: "op", "word" (unquoted; quoted by \ too),
-- "str", "num", "int", "var", "eof".
local OTHER = '[^%?%%%$%.%[%]{}%(%)|&!=<>@#,%*:%-%+/\\" \t\n\r\f]'
local ESC = { b = "\b", f = "\f", n = "\n", r = "\r", t = "\t", v = "\11" }

local function fail(text, what, pos)
  local at = pos <= #text and (' at or near "%s"'):format(sub(text, pos, pos + 20)) or " at the end"
  E.raise("ERROR", "%s%s of a JSON path", what, at)
end

-- The characters of a string or a word from i, escapes read, up to its end; quoted: to the
-- closing quote. Returns the text and where to go on.
local function characters(text, i, quoted)
  local out = {}
  while true do
    local c = sub(text, i, i)
    if c == "" then
      if quoted then
        fail(text, "unterminated string", i)
      end
      return table.concat(out), i
    elseif quoted and c == '"' then
      return table.concat(out), i + 1
    elseif c == "\\" then
      local e = sub(text, i + 1, i + 1)
      if e == "" then
        fail(text, "unexpected end after backslash", i + 1)
      elseif e == "u" then
        local hex = text:match("^%x%x%x%x", i + 2)
        local stop = i + 5
        if not hex then
          hex = text:match("^{(%x%x?%x?%x?%x?%x?)}", i + 2)
          stop = hex and i + 3 + #hex or stop
        end
        local cp = tonumber(hex or "", 16)
        if cp and cp >= 0xD800 and cp <= 0xDBFF then
          local low = tonumber(text:match("^\\u(%x%x%x%x)", stop + 1) or "", 16)
          if low and low >= 0xDC00 and low <= 0xDFFF then
            cp, stop = 0x10000 + (cp - 0xD800) * 1024 + (low - 0xDC00), stop + 6
          end
        end
        if not cp or cp == 0 or cp > 0x10FFFF or (cp >= 0xD800 and cp <= 0xDFFF) then
          fail(text, "invalid Unicode escape sequence", i)
        end
        ---@cast cp integer
        out[#out + 1] = U8.encode(cp)
        i = stop + 1
      elseif e == "x" then
        local hex = text:match("^%x%x", i + 2)
        if not hex or hex == "00" then
          fail(text, "invalid hexadecimal character sequence", i)
        end
        out[#out + 1] = U8.encode(tonumber(hex, 16) --[[@as integer]])
        i = i + 4
      else
        local stop = i + 1
        while find(sub(text, stop + 1, stop + 1), "[\128-\191]") do
          stop = stop + 1 -- the rest of a character
        end
        out[#out + 1] = ESC[e] or sub(text, i + 1, stop)
        i = stop + 1
      end
    elseif quoted then
      local _, e = find(text, '^[^\\"]+', i)
      out[#out + 1] = sub(text, i, e)
      i = e + 1
    else
      local _, e = find(text, "^" .. OTHER .. "+", i)
      if not e then
        return table.concat(out), i
      end
      out[#out + 1] = sub(text, i, e)
      i = e + 1
    end
  end
end

local RADIX = { x = 16, o = 8, b = 2 }

-- A number at i: its token's type, its value (decimal text), and where to go on.
local function number(text, i)
  local prefix, digits = text:match("^0([xXoObB])([%x_]+)", i)
  local kind, value, stop
  if prefix then
    local base = RADIX[prefix:lower()]
    local acc, radix = D.new("0"), D.new(tostring(base))
    for d in digits:gmatch("%x") do
      local v = tonumber(d, 16)
      if v >= base then
        fail(text, "trailing junk after numeric literal", i)
      end
      acc = D.add(D.mul(acc, radix), D.new(tostring(v)))
    end
    kind, value, stop = "int", D.text(acc), i + 2 + #digits
  else
    local int = text:match("^[%d_]*", i)
    stop = i + #int
    if #int > 1 and byte(int) == 48 then
      fail(text, "trailing junk after numeric literal", i)
    end
    kind = "int"
    digits = int
    if sub(text, stop, stop) == "." then
      local frac = text:match("^[%d_]*", stop + 1)
      kind, digits, stop = "num", digits .. "." .. frac, stop + 1 + #frac
      if byte(frac) == 95 or int:find("_$") then
        fail(text, "trailing junk after numeric literal", i)
      end
    end
    local exp = text:match("^[eE][+-]?%d[%d_]*", stop)
    if exp then
      kind, digits, stop = "num", digits .. exp, stop + #exp
    end
    value = digits:gsub("_", "")
  end
  if digits:find("__", 1, true) or digits:find("^_") or digits:find("_$") then
    fail(text, "trailing junk after numeric literal", i)
  elseif find(text, "^" .. OTHER, stop) then
    fail(text, "trailing junk after numeric literal", i)
  end
  return kind, value, stop
end

local OPS2 = { ["&&"] = 1, ["||"] = 1, ["=="] = 1, ["<>"] = 1, ["!="] = 1, ["<="] = 1, [">="] = 1 }

local function tokenize(text)
  local toks, i = {}, 1
  while true do
    i = select(2, find(text, "^[ \t\n\r\f]*", i)) + 1
    local start = i
    local c = sub(text, i, i)
    local kind, value
    if c == "" then
      toks[#toks + 1] = { type = "eof", value = "", pos = i }
      return toks
    elseif sub(text, i, i + 1) == "/*" then
      local _, e = find(text, "*/", i + 2, true)
      if not e then
        fail(text, "unexpected end of comment", #text + 1)
      end
      i = e + 1
    elseif c == '"' then
      kind, value, i = "str", characters(text, i + 1, true)
    elseif c == "$" and sub(text, i + 1, i + 1) == '"' then
      kind, value, i = "var", characters(text, i + 2, true)
    elseif c == "$" and find(text, "^" .. OTHER, i + 1) then
      local _, e = find(text, "^" .. OTHER .. "+", i + 1)
      kind, value, i = "var", sub(text, i + 1, e), e + 1
    elseif find(text, "^%.?%d", i) then
      kind, value, i = number(text, i)
    elseif OPS2[sub(text, i, i + 1)] then
      kind, value, i = "op", sub(text, i, i + 1), i + 2
    elseif c == "\\" or find(c, OTHER) then
      kind, value, i = "word", characters(text, i, false)
    else
      kind, value, i = "op", c, i + 1
    end
    if kind then
      toks[#toks + 1] = { type = kind, value = value, pos = start }
    end
  end
end

local COMPARE = { ["=="] = "==", ["<>"] = "<>", ["!="] = "<>", ["<"] = "<", ["<="] = "<=" }
COMPARE[">"], COMPARE[">="] = ">", ">="

-- The item methods and their arguments: "" none, "int?" up to n whole numbers, "str?" a
-- string. A number: up to so many whole numbers.
local METHODS = {
  type = "",
  size = "",
  double = "",
  ceiling = "",
  floor = "",
  abs = "",
  keyvalue = "",
  bigint = "",
  boolean = "",
  integer = "",
  number = "",
  string = "",
  decimal = "2",
  datetime = "str?",
  date = "",
  time = "1",
  time_tz = "1",
  timestamp = "1",
  timestamp_tz = "1",
}
M.METHODS = METHODS

local function parse(text)
  local toks, k = tokenize(text), 1
  local expr_or_predicate
  local in_filter, in_subscript = 0, 0
  local vars = {}

  local function syntax(what)
    fail(text, what or "syntax error", toks[k].pos)
  end
  local function is_op(v, n)
    local t = toks[k + (n or 0)]
    return t.type == "op" and t.value == v
  end
  local function accept_op(v)
    if is_op(v) then
      k = k + 1
      return true
    end
    return false
  end
  local function expect_op(v)
    if not accept_op(v) then
      syntax()
    end
  end
  -- A keyword, in any case (null, true and false in lower case only).
  local function is_word(w)
    local t = toks[k]
    return t.type == "word" and t.value:lower() == w
  end
  local function accept_word(w)
    if is_word(w) then
      k = k + 1
      return true
    end
    return false
  end
  local function want(e, pred)
    if (e.pred or false) ~= pred then
      syntax()
    end
    return e
  end

  local function method(name)
    local item = { op = "method", v = name, args = {} }
    expect_op("(")
    local spec = METHODS[name]
    if spec == "str?" then
      if toks[k].type == "str" then
        item.args[1] = toks[k].value
        k = k + 1
      end
    elseif spec ~= "" and not is_op(")") then
      repeat
        local minus = name == "decimal" and accept_op("-")
        if name == "decimal" and not minus then
          accept_op("+")
        end
        local t = toks[k]
        if t.type ~= "int" or #item.args >= tonumber(spec) then
          syntax()
        end
        k = k + 1
        item.args[#item.args + 1] = (minus and "-" or "") .. t.value
      until not accept_op(",")
    end
    expect_op(")")
    return item
  end

  -- An accessor after what is before it, or nil.
  local function accessor()
    if accept_op(".") then
      if accept_op("*") then
        if is_op("*") then
          syntax()
        end
        return { op = "anykey" }
      end
      local t = toks[k]
      if t.type ~= "word" and t.type ~= "str" then
        syntax()
      end
      k = k + 1
      if t.type == "word" and is_op("(") and METHODS[t.value:lower()] then
        return method(t.value:lower())
      end
      return { op = "key", v = t.value }
    elseif accept_op("[") then
      if accept_op("*") then
        expect_op("]")
        return { op = "anyarray" }
      end
      local item = { op = "index" }
      in_subscript = in_subscript + 1
      repeat
        local from = want(expr_or_predicate(), false)
        local to = accept_word("to") and want(expr_or_predicate(), false) or nil
        item[#item + 1] = { from = from, to = to }
      until not accept_op(",")
      in_subscript = in_subscript - 1
      expect_op("]")
      return item
    elseif accept_op("?") then
      expect_op("(")
      in_filter = in_filter + 1
      local a = want(expr_or_predicate(), true)
      in_filter = in_filter - 1
      expect_op(")")
      return { op = "filter", a = a }
    end
    return nil
  end

  local function primary()
    local t = toks[k]
    local item
    if accept_op("(") then
      item = expr_or_predicate()
      expect_op(")")
      if item.pred then
        if is_word("is") then
          k = k + 1
          if not accept_word("unknown") then
            syntax()
          end
          return { op = "unknown", a = item, pred = true }
        end
        item.delimited = true
      end
    elseif accept_op("!") then
      local a = primary()
      if not a.pred or not (a.delimited or a.op == "exists") or a.next then
        syntax()
      end
      return { op = "not", a = a, pred = true }
    elseif is_word("exists") then
      k = k + 1
      expect_op("(")
      local a = want(expr_or_predicate(), false)
      expect_op(")")
      return { op = "exists", a = a, pred = true }
    else
      k = k + 1
      if t.type == "op" and t.value == "$" then
        item = { op = "root" }
      elseif t.type == "op" and t.value == "@" then
        if in_filter == 0 then
          k = k - 1
          syntax("@ is not allowed in root expressions:")
        end
        item = { op = "current" }
      elseif t.type == "str" then
        item = { op = "str", v = t.value }
      elseif t.type == "num" or t.type == "int" then
        local n = D.new(t.value)
        if not n then
          k = k - 1
          syntax("a number out of range")
        end
        ---@cast n table
        item = { op = "num", v = D.text(n) }
      elseif t.type == "var" then
        item = { op = "var", v = t.value }
        vars[#vars + 1] = t.value
      elseif
        t.type == "word" and (t.value == "null" or t.value == "true" or t.value == "false")
      then
        item = { op = t.value }
      elseif t.type == "word" and t.value:lower() == "last" then
        if in_subscript == 0 then
          k = k - 1
          syntax("LAST is allowed only in array subscripts:")
        end
        item = { op = "last" }
      else
        k = k - 1
        syntax()
      end
    end
    local tail = item
    while tail.next do
      tail = tail.next
    end
    local a = accessor()
    if a and item.pred then
      -- ($.a == 1).type(): the predicate's value goes on as an item
      item = { op = "value", a = item }
      tail = item
    end
    while a do
      tail.next = a
      tail = a
      a = accessor()
    end
    return item
  end

  local function unary()
    local sign = accept_op("-") and "neg" or accept_op("+") and "pos"
    if not sign then
      return primary()
    end
    local a = want(unary(), false)
    if a.op == "num" and not a.next then
      return sign == "pos" and a or { op = "num", v = D.text(D.negate(D.new(a.v))) }
    end
    return { op = sign, a = a }
  end

  local function binary(ops, below)
    return function()
      local a = below()
      while toks[k].type == "op" and ops[toks[k].value] do
        local op = toks[k].value
        want(a, false)
        k = k + 1
        a = { op = op, a = a, b = want(below(), false) }
      end
      return a
    end
  end
  local product = binary({ ["*"] = true, ["/"] = true, ["%"] = true }, unary)
  local sum = binary({ ["+"] = true, ["-"] = true }, product)

  local function comparison()
    local a = sum()
    local t = toks[k]
    if t.type == "op" and COMPARE[t.value] then
      want(a, false)
      k = k + 1
      return { op = COMPARE[t.value], a = a, b = want(sum(), false), pred = true }
    elseif is_word("starts") then
      want(a, false)
      k = k + 1
      if not accept_word("with") then
        syntax()
      end
      local s = toks[k]
      if s.type ~= "str" and s.type ~= "var" then
        syntax()
      end
      k = k + 1
      if s.type == "var" then
        vars[#vars + 1] = s.value
      end
      return { op = "starts", a = a, b = { op = s.type, v = s.value }, pred = true }
    elseif is_word("like_regex") then
      -- a like_regex "pattern" [flag "flags"]: the standard's regular expressions (regex.lua)
      want(a, false)
      k = k + 1
      local function str()
        local s = toks[k]
        if s.type ~= "str" then
          syntax()
        end
        k = k + 1
        return s.value
      end
      local pattern = str()
      local flags = accept_word("flag") and str() or ""
      return { op = "regex", a = a, re = regex.compile(pattern, flags), pred = true }
    end
    return a
  end

  local function logical(token, op, below)
    return function()
      local a = below()
      while accept_op(token) do
        want(a, true)
        a = { op = op, a = a, b = want(below(), true), pred = true }
      end
      return a
    end
  end
  expr_or_predicate = logical("||", "or", logical("&&", "and", comparison))

  local lax = true
  if is_word("strict") then
    k, lax = k + 1, false
  elseif is_word("lax") then
    k = k + 1
  end
  local item = expr_or_predicate()
  if toks[k].type ~= "eof" then
    syntax()
  end
  return { lax = lax, item = item, vars = vars }
end

local cache, cached = {}, 0

---A path parsed; an error when the text is not one.
---@param text string
---@return table
function M.parse(text)
  local p = cache[text]
  if not p then
    p = parse(text)
    if cached >= 200 then
      cache, cached = {}, 0
    end
    cache[text], cached = p, cached + 1
  end
  return p
end

-- Running -------------------------------------------------------------------------------

-- What a step gives: nothing found, found, or an error (raised instead when cx.throw).
local NONE, OK, ERR = 0, 1, 2
-- A predicate's: true, false or UNKNOWN.
local UNKNOWN = 3

local exec, predicate

local function err(cx, ...)
  if cx.throw then
    E.raise("ERROR", ...)
  end
  return ERR
end

local function add(found, v)
  found.n = found.n + 1
  found[found.n] = v
end

-- What comes after item for the value v (jsonpath_exec.c executeNextItem): the rest of the
-- path, else v is found (found: a list, or nil when only whether there is one matters).
local function go_on(cx, item, v, found)
  local nx = item.next
  if nx then
    return exec(cx, nx, v, found, cx.lax)
  elseif found then
    add(found, v)
  end
  return OK
end

-- item (or nothing: found) for each element of the array v (executeAnyItem).
local function each_element(cx, item, v, found, unwrap)
  local res = NONE
  for i = 1, v.n do
    if item then
      res = exec(cx, item, v[i], found, unwrap)
      if res == ERR or (res == OK and not found) then
        return res
      end
    elseif found then
      add(found, v[i])
      res = OK
    else
      return OK
    end
  end
  return res
end

-- The items of e, the arrays among them unwrapped in lax mode, when unwrap
-- (executeItemOptUnwrapResult).
local function sequence(cx, e, v, unwrap, found)
  if not (unwrap and cx.lax) then
    return exec(cx, e, v, found, cx.lax)
  end
  local seq = { n = 0 }
  if exec(cx, e, v, seq, cx.lax) == ERR then
    return ERR
  end
  for i = 1, seq.n do
    if seq[i].t == "a" then
      each_element(cx, nil, seq[i], found, false)
    else
      add(found, seq[i])
    end
  end
  return OK
end

local function quiet(cx, e, v, unwrap, found)
  local throw = cx.throw
  cx.throw = false
  local res = sequence(cx, e, v, unwrap, found)
  cx.throw = throw
  return res
end

local TEST = {
  ["=="] = function(c)
    return c == 0
  end,
  ["<>"] = function(c)
    return c ~= 0
  end,
  ["<"] = function(c)
    return c < 0
  end,
  ["<="] = function(c)
    return c <= 0
  end,
  [">"] = function(c)
    return c > 0
  end,
  [">="] = function(c)
    return c >= 0
  end,
}

-- Two items compared (compareItems): null is only equal to null and different from the
-- rest; other kinds, arrays and objects are not comparable.
local function compare(op, a, b)
  if a.t == "d" and b.t == "d" then
    local c = M.compare_datetime(a, b)
    return c == nil and UNKNOWN or TEST[op](c)
  elseif a.t ~= b.t then
    if a.t == "z" or b.t == "z" then
      return op == "<>"
    end
    return UNKNOWN
  elseif a.t == "a" or a.t == "o" then
    return UNKNOWN
  end
  return TEST[op](jsonvalue.compare(a, b))
end

local function matches(re, a)
  if a.t ~= "s" then
    return UNKNOWN
  end
  return regex.test(re, a.v)
end

local function starts(_, a, b)
  if a.t ~= "s" or b.t ~= "s" then
    return UNKNOWN
  end
  return sub(a.v, 1, #b.v) == b.v
end

function predicate(cx, e, v)
  local op = e.op
  if op == "and" then
    local a = predicate(cx, e.a, v)
    if a == false then
      return false
    end
    local b = predicate(cx, e.b, v)
    return b == true and a or b == true or b
  elseif op == "or" then
    local a = predicate(cx, e.a, v)
    if a == true then
      return true
    end
    local b = predicate(cx, e.b, v)
    if b == false then
      return a
    end
    return b
  elseif op == "not" then
    local a = predicate(cx, e.a, v)
    if a == UNKNOWN then
      return UNKNOWN
    end
    return not a
  elseif op == "unknown" then
    return predicate(cx, e.a, v) == UNKNOWN
  elseif op == "exists" then
    -- (strict: every item, to see that none is an error)
    local found = not cx.lax and { n = 0 } or nil
    local res = quiet(cx, e.a, v, false, found)
    if res == ERR then
      return UNKNOWN
    elseif found then
      return found.n > 0
    end
    return res == OK
  end
  -- A comparison, starts with or like_regex (executePredicate): true for some pair of the
  -- two sides' items; unknown when a pair is, in strict mode even if another is true.
  local as, bs = { n = 0 }, { n = 0 }
  if quiet(cx, e.a, v, true, as) == ERR then
    return UNKNOWN
  end
  local test = compare ---@type function
  if op == "regex" then
    test, op, bs = matches, e.re, { n = 1 }
  elseif quiet(cx, e.b, v, op ~= "starts", bs) == ERR then
    return UNKNOWN
  elseif op == "starts" then
    test = starts
  end
  local yes, unknown = false, false
  for i = 1, as.n do
    for j = 1, bs.n do
      local r = test(op, as[i], bs[j])
      if r == UNKNOWN then
        if not cx.lax then
          return UNKNOWN
        end
        unknown = true
      elseif r then
        if cx.lax then
          return true
        end
        yes = true
      end
    end
  end
  return yes or (unknown and UNKNOWN or false)
end

local function num(text)
  return { t = "n", v = text }
end

-- A number item as a decimal, or nil: one beyond NUMERIC's range.
local function dec(v)
  return D.new(v.v)
end

local OPS = { ["+"] = D.add, ["-"] = D.sub, ["*"] = D.mul, ["/"] = D.div, ["%"] = D.mod }

local function arithmetic(cx, e, v, found)
  local as, bs = { n = 0 }, { n = 0 }
  if sequence(cx, e.a, v, true, as) == ERR or sequence(cx, e.b, v, true, bs) == ERR then
    return ERR
  end
  for side, seq in pairs({ left = as, right = bs }) do
    if seq.n ~= 1 or seq[1].t ~= "n" then
      return err(
        cx,
        "%s operand of the JSON path operator %s is not a single numeric value",
        side,
        e.op
      )
    end
  end
  local a, b = dec(as[1]), dec(bs[1])
  if not a or not b then
    return err(cx, "a number of a JSON path is out of range")
  elseif (e.op == "/" or e.op == "%") and D.is_zero(b) then
    return err(cx, "division by zero")
  end
  return go_on(cx, e, num(D.text(OPS[e.op](a, b))), found)
end

local function sign(cx, e, v, found)
  local seq = { n = 0 }
  if sequence(cx, e.a, v, true, seq) == ERR then
    return ERR
  end
  local res = NONE
  for i = 1, seq.n do
    local x = seq[i]
    if x.t == "n" then
      if e.op == "neg" then
        local d = dec(x)
        if not d then
          return err(cx, "a number of a JSON path is out of range")
        end
        x = num(D.text(D.negate(d)))
      end
      local r = go_on(cx, e, x, found)
      if r == ERR then
        return ERR
      elseif r == OK then
        res = OK
        if not found then
          return OK
        end
      end
    elseif found or e.next then
      local s = e.op == "neg" and "-" or "+"
      return err(cx, "the operand of the unary JSON path operator %s is not a numeric value", s)
    end
  end
  return res
end

local TYPE = { z = "null", b = "boolean", n = "number", s = "string", a = "array", o = "object" }

-- A string as the number it writes: a decimal, or nil.
local function parse_number(s)
  local body = s:match("^%s*(.-)%s*$")
  if
    find(body, "^[+-]?%d+%.?%d*$")
    or find(body, "^[+-]?%.%d+$")
    or find(body, "^[+-]?%d+%.?%d*[eE][+-]?%d+$")
    or find(body, "^[+-]?%.%d+[eE][+-]?%d+$")
  then
    return D.new(body)
  end
  return nil
end

local LIMIT = {
  integer = { D.new("-2147483648"), D.new("2147483647") },
  bigint = { D.new("-9223372036854775808"), D.new("9223372036854775807") },
}

-- parse_bool's words, and their beginnings.
local BOOLS = { ["true"] = true, ["false"] = false, yes = true, no = false, ["1"] = true }
BOOLS["0"], BOOLS.on, BOOLS.off = false, true, false
local function parse_boolean(s)
  s = s:lower():match("^%s*(.-)%s*$")
  if BOOLS[s] ~= nil then
    return BOOLS[s]
  end
  for w, v in pairs(BOOLS) do
    if #s > 0 and #w > 1 and sub(w, 1, #s) == s and s ~= "o" then
      return v
    end
  end
  return nil
end
M.parse_boolean = parse_boolean

-- The methods of one item, an array's elements in turn in lax mode: each gives the item it
-- makes, or nil and an error.
local convert = {}

local function invalid(name, v, ty)
  return nil,
    ('argument "%s" of the JSON path item method .%s() is invalid for type %s'):format(
      v.v,
      name,
      ty
    )
end

local function numeric_only(f)
  return function(name, v)
    if v.t ~= "n" then
      return nil,
        ("the JSON path item method .%s() can only be applied to a numeric value"):format(name)
    end
    local d = dec(v)
    if not d then
      return invalid(name, v, "numeric")
    end
    return num(D.text(f(d)))
  end
end
convert.abs, convert.floor, convert.ceiling =
  numeric_only(D.abs), numeric_only(D.floor), numeric_only(D.ceil)

-- The number a string or a number is; nil and an error.
local function as_number(name, v, ty)
  if v.t ~= "n" and v.t ~= "s" then
    return nil,
      ("the JSON path item method .%s() can only be applied to a string or numeric value"):format(
        name
      )
  end
  local d
  if v.t == "n" then
    d = dec(v)
  else
    d = parse_number(v.v)
  end
  if not d then
    return invalid(name, v, ty)
  end
  return d
end

function convert.double(name, v)
  local d, e = as_number(name, v, "double precision")
  if not d then
    return nil, e
  end
  local x = tonumber(D.text(d))
  if x == math.huge or x == -math.huge then
    return invalid(name, v, "double precision")
  end
  if v.t == "n" then
    return v
  end
  local text = ("%.15g"):format(x)
  if tonumber(text) ~= x then
    text = ("%.16g"):format(x)
    if tonumber(text) ~= x then
      text = ("%.17g"):format(x)
    end
  end
  return num(D.text(assert(D.new(text))))
end

local function whole(name, v)
  local d, e = as_number(name, v, name)
  if not d then
    return nil, e
  end
  local r = D.round(d, 0)
  local lim = LIMIT[name]
  if
    D.compare(r, lim[1]) < 0
    or D.compare(r, lim[2]) > 0
    or (v.t == "s" and not find(v.v, "^%s*[+-]?%d+%s*$"))
  then
    return invalid(name, v, name)
  end
  return num(D.text(r))
end
convert.integer, convert.bigint = whole, whole

function convert.number(name, v)
  local d, e = as_number(name, v, "numeric")
  return d and num(D.text(d)), e
end

function convert.decimal(name, v, args)
  local d, e = as_number(name, v, "numeric")
  if not d or not args[1] then
    return d and num(D.text(d)), e
  end
  local precision, scale = tonumber(args[1]), tonumber(args[2] or "0")
  if precision < 1 or precision > 1000 then
    return nil, ("NUMERIC precision %s must be between 1 and 1000"):format(args[1])
  elseif scale < -1000 or scale > 1000 then
    return nil, ("NUMERIC scale %s must be between -1000 and 1000"):format(args[2])
  end
  local r = D.round(d, scale --[[@as integer]])
  if D.compare(D.abs(r), D.new("1e" .. (precision - scale))) >= 0 then
    return invalid(name, v, "numeric")
  end
  return num(D.text(r))
end

function convert.boolean(name, v)
  local b
  if v.t == "b" then
    b = v.v
  elseif v.t == "n" then
    if find(v.v, "^-?%d+$") then
      b = not D.is_zero(assert(dec(v)))
    end
  elseif v.t == "s" then
    b = parse_boolean(v.v)
  else
    return nil,
      ("the JSON path item method .%s() can only be applied to a boolean, string or numeric value"):format(
        name
      )
  end
  if b == nil then
    return invalid(name, v, "boolean")
  end
  return { t = "b", v = b }
end

---The text of a scalar item, as JSON_VALUE gives it; nil for null, an array or an object.
---@param v table
---@return string?
function M.text(v)
  if v.t == "s" then
    return v.v
  elseif v.t == "n" then
    local d = find(v.v, "[eE]") and dec(v)
    return d and D.text(d) or v.v
  elseif v.t == "b" then
    return v.v and "true" or "false"
  elseif v.t == "d" then
    return M.datetime_text(v)
  end
  return nil
end

function convert.string(name, v)
  local s = v.t == "d" and M.datetime_json(v) or M.text(v)
  if not s then
    return nil,
      ("the JSON path item method .%s() can only be applied to a scalar value that is not null"):format(
        name
      )
  end
  return { t = "s", v = s }
end

M.convert = convert

-- Dates and times: items of t = "d", made by the methods and by PASSING, with a kind k (the
-- method's name), d (days since 1970) and us (of the day), as the text has them, and the
-- zone (seconds east) of one with a time zone.
M.DATETIME = {
  date = "date",
  time = "time without time zone",
  time_tz = "time with time zone",
  timestamp = "timestamp without time zone",
  timestamp_tz = "timestamp with time zone",
}

local function offset(zone, short)
  local a = math.abs(zone)
  local h, mi = math.floor(a / 3600), math.floor(a / 60) % 60
  local s = ("%s%02d"):format(zone < 0 and "-" or "+", h)
  return (short and mi == 0) and s or ("%s:%02d"):format(s, mi)
end

---A date or time item as SQL's text (a timestamp with a zone: in the session's).
function M.datetime_text(v)
  if v.k == "date" then
    return DT.date(v.d).s
  elseif v.k == "time" then
    return DT.time(v.us).s
  elseif v.k == "time_tz" then
    return DT.time(v.us).s .. offset(v.zone, true)
  elseif v.k == "timestamp" then
    return DT.timestamp(v.d, v.us).s
  end
  return DT.timestamptz(v.d, v.us - v.zone * DT.US_SEC).s
end

---A date or time item as JSON's string holds it (T, the zone it was written with).
function M.datetime_json(v)
  if v.k == "timestamp" or v.k == "timestamp_tz" then
    local s = DT.xsd(DT.timestamp(v.d, v.us))
    return v.zone and s .. offset(v.zone) or s
  elseif v.k == "time_tz" then
    return DT.time(v.us).s .. offset(v.zone)
  end
  return M.datetime_text(v)
end

---Two of them compared (compareDatetime): a time with a time, else on one time line; nil
---when they are not comparable.
function M.compare_datetime(a, b)
  local times = 0
  for _, v in ipairs({ a, b }) do
    times = times + ((v.k == "time" or v.k == "time_tz") and 1 or 0)
  end
  if times == 1 then
    return nil
  end
  local az, bz = a.zone or T.east, b.zone or T.east -- (without one: in the session's)
  local x = (a.d or 0) * 86400 - az + (a.us or 0) / DT.US_SEC
  local y = (b.d or 0) * 86400 - bz + (b.us or 0) / DT.US_SEC
  if x == y and times == 2 then
    x, y = bz, az -- timetz_cmp: the zone west of the other is the greater
  end
  return x < y and -1 or x > y and 1 or 0
end

---An SQL date or time value as an item.
function M.datetime_item(v)
  local k = v.k == "timestamptz" and "timestamp_tz" or v.k
  return { t = "d", k = k, d = v.d, us = v.us, zone = k == "timestamp_tz" and 0 or nil }
end

-- A text in one of the ISO forms: yyyy-mm-dd, hh:mi:ss[.us][zone], or both with a space or
-- a T between; the fields, or nil.
local function iso(s)
  local date, rest = s:match("^(%s*%d+%-%s*%d+%-%s*%d+)(.*)$")
  local r = { d = nil, us = nil, zone = nil }
  local ok
  if date then
    ok, r = pcall(template.read, template.parse("YYYY-MM-DD"), date)
    if not ok then
      return nil
    elseif not find(rest, "%S") then
      return r
    elseif not find(rest, "^[ T]") then
      return nil
    end
    s = sub(rest, 2)
  end
  local time, frac, zone = s:match("^(%s*%d+:%s*%d+:%s*%d+)(%.?%d*)(.-)%s*$")
  if not time or #frac == 1 or #frac > 7 then
    return nil
  end
  local clock
  ok, clock = pcall(template.read, template.parse("HH24:MI:SS"), time)
  if not ok then
    return nil
  end
  r.us = clock.us + (frac ~= "" and tonumber((sub(frac, 2) .. "00000"):sub(1, 6)) or 0)
  if zone ~= "" then
    local sg, h, mi = zone:match("^ ?([+%- ])(%d%d?):(%d%d?)$")
    if not sg then
      sg, h = zone:match("^ ?([+%- ])(%d%d?)$")
    end
    if sg then
      r.zone = (tonumber(h) * 60 + tonumber(mi or "0")) * 60
      if tonumber(h) > 15 or tonumber(mi or "0") > 59 then
        return nil
      end
      r.zone = sg == "-" and -r.zone or r.zone
    elseif ({ utc = true, gmt = true, z = true, zulu = true, ut = true })[zone:lower()] then
      r.zone = 0
    else
      return nil
    end
  end
  return r
end

-- What each method takes: the kinds it reads, and the kind it gives.
local TAKES = {
  datetime = { date = true, time = true, time_tz = true, timestamp = true, timestamp_tz = true },
  date = { date = true, timestamp = true, timestamp_tz = true },
  time = { time = true, time_tz = true, timestamp = true, timestamp_tz = true },
  time_tz = { time = true, time_tz = true, timestamp_tz = true },
  timestamp = { date = true, timestamp = true, timestamp_tz = true },
  timestamp_tz = { date = true, timestamp = true, timestamp_tz = true },
}

-- datetime(), date(), time()...: a string read as the kind it is of, then made the
-- method's (executeDateTimeMethod).
local function to_datetime(name, v, args)
  if v.t ~= "s" then
    return nil, ("the JSON path item method .%s() can only be applied to a string"):format(name)
  end
  local r, places
  if name == "datetime" and args[1] then
    local t = template.parse(args[1]) -- (a wrong template is always an error)
    local ok, x = pcall(template.read, t, v.v)
    if not ok then
      return nil, E.is(x) and x.message or tostring(x)
    end
    r, places = x, t.has.fraction and t.has.fraction.n
    if r.d and r.zone and not r.us then
      r.us = 0
    end
  else
    r, places = iso(v.v), name ~= "datetime" and tonumber(args[1]) or nil
  end
  local from = r and (r.d and (r.us and "timestamp" or "date") or "time")
  if r and r.zone then
    from = from .. "_tz"
  end
  if not from or not TAKES[name][from] then
    return nil, ('%s format is not recognized: "%s"'):format(name, v.v)
  end
  ---@cast r table
  local out =
    { t = "d", k = name == "datetime" and from or name, d = r.d, us = r.us, zone = r.zone }
  local kind = out.k
  if kind ~= from then
    -- in the session's zone; so is one that had none
    if from == "timestamp_tz" then
      local x = DT.timestamp(r.d, r.us - (r.zone - T.east) * DT.US_SEC)
      out.d, out.us, out.zone = x.d, x.us, T.east
    end
    if kind == "date" then
      out.us = nil
    elseif kind == "time" or kind == "time_tz" then
      out.d = nil
    else
      out.us = out.us or 0
    end
    out.zone = find(kind, "_tz") and (out.zone or T.east) or nil
  end
  if out.d and (out.d < DT.DAY_MIN or out.d > (out.us and DT.TS_MAX or DT.DATE_MAX)) then
    return nil, ('%s out of range: "%s"'):format(M.DATETIME[kind], v.v)
  end
  if places and places > 2147483647 then
    return nil, ("the precision of the JSON path item method .%s() is out of range"):format(name)
  elseif places and out.us then
    local x =
      DT.round(out.d and DT.timestamp(out.d, out.us) or DT.time(out.us), math.min(places, 6))
    out.d, out.us = out.d and x.d, x.us
  end
  return out
end
for name in pairs(TAKES) do
  convert[name] = to_datetime
end

-- An object's number for keyvalue()'s id: which of the document's (or of the object made
-- by an earlier keyvalue()) it is, in the order of the text; each such object made has
-- numbers of its own, 10^10 apart.
local function object_id(cx, v)
  if not cx.ids then
    cx.ids, cx.made = {}, 0
    local n = 0
    local function walk(x)
      if x.t == "o" then
        cx.ids[x] = cx.ids[x] or n
        n = n + 1
        for _, key in ipairs(x.keys) do
          walk(x.map[key])
        end
      elseif x.t == "a" then
        for i = 1, x.n do
          walk(x[i])
        end
      end
    end
    walk(cx.root)
  end
  if not cx.ids[v] then
    cx.made = cx.made + 1
    cx.ids[v] = cx.made * 10000000000
  end
  return ("%.0f"):format(cx.ids[v])
end

local function keyvalue(cx, e, v, found)
  if v.t ~= "o" then
    return err(cx, "the JSON path item method .keyvalue() can only be applied to an object")
  end
  local res = NONE
  for _, key in ipairs(v.keys) do
    local pair = {
      t = "o",
      keys = { "key", "value", "id" },
      map = { key = { t = "s", v = key }, value = v.map[key], id = num(object_id(cx, v)) },
    }
    res = go_on(cx, e, pair, found)
    if res == ERR or (res == OK and not found) then
      return res
    end
  end
  return res
end

local function method(cx, e, v, found, unwrap)
  local name = e.v
  if name == "type" then
    return go_on(cx, e, { t = "s", v = v.t == "d" and M.DATETIME[v.k] or TYPE[v.t] }, found)
  elseif name == "size" then
    if v.t ~= "a" and not cx.lax then
      return err(cx, "the JSON path item method .size() can only be applied to an array")
    end
    return go_on(cx, e, num(("%d"):format(v.t == "a" and v.n or 1)), found)
  elseif unwrap and v.t == "a" then
    return each_element(cx, e, v, found, false)
  elseif name == "keyvalue" then
    return keyvalue(cx, e, v, found)
  end
  local r, why = convert[name](name, v, e.args)
  if not r then
    return err(cx, "%s", why)
  end
  return go_on(cx, e, r, found)
end

-- A subscript's index from 0: a number cut to a whole one; nil when it is an error.
local function index_of(cx, e, v)
  local seq = { n = 0 }
  if exec(cx, e, v, seq, cx.lax) == ERR then
    return nil
  end
  local d = seq.n == 1 and seq[1].t == "n" and dec(seq[1])
  if not d then
    err(cx, "a JSON path array subscript is not a single numeric value")
    return nil
  end
  local x = tonumber(D.text(d.neg and D.ceil(d) or D.floor(d)))
  if x > 2147483647 or x < -2147483648 then
    err(cx, "a JSON path array subscript is out of integer range")
    return nil
  end
  return x
end

local function subscripts(cx, e, v, found)
  local array = v.t == "a"
  if not array and not cx.lax then
    return err(cx, "the JSON path array accessor can only be applied to an array")
  end
  local size, before = array and v.n or 1, cx.size
  cx.size = size
  local res = NONE
  for _, s in ipairs(e) do
    local from = index_of(cx, s.from, v)
    local to = from
    if from and s.to then
      to = index_of(cx, s.to, v)
    end
    if not from or not to then
      res = ERR
      break
    elseif not cx.lax and (from < 0 or from > to or to >= size) then
      res = err(cx, "a JSON path array subscript is out of bounds")
      break
    end
    for i = math.max(from, 0), math.min(to, size - 1) do
      cx.size = size
      local r = go_on(cx, e, array and v[i + 1] or v, found)
      if r ~= NONE then
        res = r
      end
      if r == ERR or (r == OK and not found) then
        break
      end
    end
    if res == ERR or (res == OK and not found) then
      break
    end
  end
  cx.size = before
  return res
end

local LITERAL = { null = { t = "z" }, ["true"] = { t = "b", v = true } }
LITERAL["false"] = { t = "b", v = false }

local function variable(cx, name)
  return cx.vars(name)
end

-- One item of the path for the value v (executeItemOptUnwrapTarget): what it finds goes
-- into found. unwrap: an array is taken as its elements where the item is for no array.
function exec(cx, e, v, found, unwrap)
  local op = e.op
  if op == "key" then
    if v.t == "o" then
      local x = v.map[e.v]
      if x then
        return go_on(cx, e, x, found)
      elseif not cx.lax then
        return err(cx, 'JSON object does not contain key "%s"', e.v)
      end
      return NONE
    elseif unwrap and v.t == "a" then
      return each_element(cx, e, v, found, false)
    elseif not cx.lax then
      return err(cx, "the JSON path member accessor can only be applied to an object")
    end
    return NONE
  elseif op == "root" then
    return go_on(cx, e, cx.root, found)
  elseif op == "current" then
    return go_on(cx, e, cx.current, found)
  elseif op == "num" or op == "str" then
    return go_on(cx, e, { t = op == "num" and "n" or "s", v = e.v }, found)
  elseif LITERAL[op] then
    return go_on(cx, e, LITERAL[op], found)
  elseif op == "var" then
    return go_on(cx, e, variable(cx, e.v), found)
  elseif op == "anyarray" then
    if v.t == "a" then
      return each_element(cx, e.next, v, found, cx.lax)
    elseif cx.lax then
      return go_on(cx, e, v, found)
    end
    return err(cx, "the JSON path wildcard array accessor can only be applied to an array")
  elseif op == "index" then
    return subscripts(cx, e, v, found)
  elseif op == "filter" then
    if unwrap and v.t == "a" then
      return each_element(cx, e, v, found, false)
    end
    local before = cx.current
    cx.current = v
    local yes = predicate(cx, e.a, v)
    cx.current = before
    return yes == true and go_on(cx, e, v, found) or NONE
  elseif op == "method" then
    return method(cx, e, v, found, unwrap)
  elseif op == "anykey" then
    if v.t == "o" then
      local res = NONE
      for _, key in ipairs(v.keys) do
        res = go_on(cx, e, v.map[key], found)
        if res == ERR or (res == OK and not found) then
          return res
        end
      end
      return res
    elseif unwrap and v.t == "a" then
      return each_element(cx, e, v, found, false)
    elseif not cx.lax then
      return err(cx, "the JSON path wildcard member accessor can only be applied to an object")
    end
    return NONE
  elseif op == "last" then
    return go_on(cx, e, num(("%d"):format(cx.size - 1)), found)
  elseif OPS[op] then
    return arithmetic(cx, e, v, found)
  elseif op == "neg" or op == "pos" then
    return sign(cx, e, v, found)
  end
  -- A predicate where a value is wanted: true, false, or null for unknown.
  local p = e
  if op == "value" then
    p = e.a
  end
  local r = predicate(cx, p, v)
  return go_on(cx, e, r == UNKNOWN and LITERAL.null or { t = "b", v = r }, found)
end

---Run a path over a document.
---@param path table M.parse's
---@param root table the document's tree
---@param vars fun(name: string): table the items the path's variables stand for
---@param throw boolean raise the errors; else false for them
---@param all boolean every item found; else only whether there is one
---@return table | boolean | nil items { n, ... }, or whether there is one; nil: an error
function M.run(path, root, vars, throw, all)
  local cx = { lax = path.lax, root = root, current = root, vars = vars, throw = throw }
  -- (strict: every item, to see that none is an error)
  local found = (all or not path.lax) and { n = 0 } or nil
  local res = exec(cx, path.item, root, found, cx.lax)
  if res == ERR then
    return nil
  elseif all then
    return found
  elseif found then
    return found.n > 0
  end
  return res == OK
end

return M
