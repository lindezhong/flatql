-- A YAML subset (ARCHITECTURE.md#storage-and-cst, design 8.4): a table is a sequence of
-- mappings, a record per item, written in block style (- key: value, one field a line) or
-- as one flow mapping (- {key: value, ...}); an empty table is [] or nothing. Or it is a
-- mapping whose key rows has such a sequence and whose $schema says that the other keys
-- describe it (JSON Schema): what is around the records is the document's head and tail. Values are
-- plain, 'single' or "double" quoted scalars on one line, | block scalars, or flow
-- collections on one line (kept as their text). Types follow the YAML 1.2 core schema:
-- only true / false are booleans. Comments are kept. Anything else (anchors, aliases,
-- tags, several documents, complex keys, > folded scalars, scalars over several lines,
-- nested blocks) is refused with a message saying so.
local M = {}

local T = require("flatql.types")
local U8 = require("flatql.utf8util")
local txt = require("flatql.codec.text")
local digits = txt.digits
local cst = require("flatql.codec.cst")

local sub, find, byte = string.sub, string.find, string.byte
local concat = table.concat
local NULL = T.NULL
local NO_TABLE =
  "a YAML table is a sequence of mappings (- key: value), or a mapping with $schema and rows"

-- Core schema (YAML 1.2, 10.3.2) ---------------------------------------------------

local NULLS = { [""] = true, ["~"] = true, null = true, Null = true, NULL = true }
local BOOLS = { ["true"] = true, True = true, TRUE = true, ["false"] = false }
BOOLS.False, BOOLS.FALSE = false, false

local function is_float(s)
  local body = s:gsub("^[-+]", "")
  local mant, exp = body:match("^([%d.]+)([eE][-+]?%d+)$")
  if not mant then
    mant = body
  end
  local _ = exp
  return mant:find("^%d+%.%d*$") ~= nil
    or mant:find("^%.%d+$") ~= nil
    or (exp ~= nil and mant:find("^%d+$") ~= nil)
end

---What a plain scalar is: "null", "bool", "int", "float" or "string", and its value
---(a decimal literal for numbers: 0x and 0o converted; "inf", "-inf", "nan").
function M.resolve(s)
  if NULLS[s] then
    return "null", NULL
  end
  local b = BOOLS[s]
  if b ~= nil then
    return "bool", b
  end
  if s:find("^[-+]?%d+$") then
    return "int", (s:gsub("^%+", ""))
  elseif s:find("^0o[0-7]+$") then
    return "int", ("%.0f"):format(tonumber(s:sub(3), 8))
  elseif s:find("^0x%x+$") then
    return "int", ("%.0f"):format(tonumber(s:sub(3), 16))
  elseif is_float(s) then
    return "float", (s:gsub("^%+", ""))
  end
  if s:find("^[-+]?%.inf$") or s:find("^[-+]?%.Inf$") or s:find("^[-+]?%.INF$") then
    return "float", s:sub(1, 1) == "-" and "-inf" or "inf"
  elseif s == ".nan" or s == ".NaN" or s == ".NAN" then
    return "float", "nan"
  end
  return "string", s
end

-- Double-quoted escapes (YAML 1.2, 5.7).
local DQ = {
  ["0"] = "\0",
  a = "\a",
  b = "\b",
  t = "\t",
  ["\t"] = "\t",
  n = "\n",
  v = "\v",
  f = "\f",
  r = "\r",
  e = "\27",
  [" "] = " ",
  ['"'] = '"',
  ["/"] = "/",
  ["\\"] = "\\",
  N = "\194\133",
  _ = "\194\160",
  L = "\226\128\168",
  P = "\226\128\169",
}

-- Trees (jsonvalue.lua's nodes) of nested values ------------------------------------

-- A YAML float literal as a JSON number literal (.5 -> 0.5, 1. -> 1.0); nil for .inf / .nan.
local function json_number(lit)
  if lit == "inf" or lit == "-inf" or lit == "nan" then
    return nil
  end
  local sign, rest = lit:match("^(-?)(.*)$")
  rest = rest:gsub("^%.", "0."):gsub("%.([eE])", ".0%1"):gsub("%.$", ".0")
  return sign .. rest
end

---The node of a scalar token: plain scalars by the core schema, quoted ones and blocks
---as strings; nil and why when JSON cannot hold it (.inf, .nan).
function M.scalar_node(tok)
  if tok.kind == "plain" or tok.kind == "empty" then
    local t = tok.type
    if t == "null" then
      return { t = "z" }
    elseif t == "bool" then
      return { t = "b", v = tok.data }
    elseif t == "int" then
      return { t = "n", v = tok.data }
    elseif t == "float" then
      local n = json_number(tok.data)
      if not n then
        return nil, tok.data .. " is not a JSON number"
      end
      return { t = "n", v = n }
    end
    return { t = "s", v = tok.data }
  end
  return { t = "s", v = tok.data }
end

-- The scanner -----------------------------------------------------------------------

local function lines_of(text)
  local L = {}
  local i, n = 1, #text
  while i <= n do
    local nl = find(text, "\n", i, true)
    local s, eol
    if nl then
      if byte(text, nl - 1) == 13 and nl - 1 >= i then
        s, eol = sub(text, i, nl - 2), "\r\n"
      else
        s, eol = sub(text, i, nl - 1), "\n"
      end
      L[#L + 1] = { s = s, eol = eol, pos = i }
      i = nl + 1
    else
      L[#L + 1] = { s = sub(text, i), eol = "", pos = i }
      i = n + 1
    end
  end
  return L
end

-- want_cst: the CST, else the values; one_line: instead a function that reads the value of a field
-- on one line, raw after its key (quick_items; it raises what quick does not take).
---@return any
local function scan(text, ctx, want_cst, one_line)
  local file = ctx and ctx.file
  txt.check(text, file)
  local number = ctx and ctx.number or function(lit, _)
    return lit
  end
  local nested = ctx and ctx.nested or function(raw, _, _)
    return raw
  end
  local L = lines_of(text)
  local bom = ""
  if sub(text, 1, 3) == "\239\187\191" and L[1] then
    L[1].s = sub(L[1].s, 4)
    L[1].bom = true
    bom = "\239\187\191" -- kept at the start of the head
  end

  local function fail(k, col, fmt, ...)
    local line = L[k]
    local pos = line and (line.pos + (line.bom and 3 or 0) + (col or 1) - 1) or (#text + 1)
    txt.fail(text, file, pos, fmt, ...)
  end
  local function raw(k)
    return L[k].s .. L[k].eol
  end
  local function trivia(s)
    return s:find("^%s*$") ~= nil or s:find("^%s*#") ~= nil
  end
  local function indent(k)
    local s = L[k].s
    local sp = #s:match("^ *")
    if sub(s, sp + 1, sp + 1) == "\t" then
      fail(k, sp + 1, "a tab in indentation (YAML indents with spaces)")
    end
    return sp
  end

  -- What may follow a value on its line: spaces, then a comment.
  local function rest_of_line(k, col)
    local s = L[k].s
    local r = sub(s, col)
    if r:find("^%s*$") or r:find("^%s+#") then
      return r
    end
    fail(k, col, "unexpected text after the value")
  end

  -- A double-quoted scalar at col: its end column and value.
  local function dquoted(k, col)
    local s = L[k].s
    local j = col + 1
    local out = {}
    while true do
      local e = find(s, '["\\]', j)
      if not e then
        fail(k, col, "a quoted value over several lines is not supported")
      end
      out[#out + 1] = sub(s, j, e - 1)
      if byte(s, e) == 34 then
        return e, concat(out)
      end
      local c = sub(s, e + 1, e + 1)
      local hex = c == "x" and 2 or c == "u" and 4 or c == "U" and 8 or nil
      if hex then
        local h = sub(s, e + 2, e + 1 + hex)
        if #h < hex or not h:find("^%x+$") then
          fail(k, e, "bad \\%s escape", c)
        end
        local cp = tonumber(h, 16)
        if cp >= 0xD800 and cp <= 0xDFFF or cp > 0x10FFFF then
          fail(k, e, "\\%s%s is not a character", c, h)
        end
        out[#out + 1] = U8.encode(cp)
        j = e + 2 + hex
      elseif DQ[c] then
        out[#out + 1] = DQ[c]
        j = e + 2
      elseif c == "" then
        fail(k, e, "a quoted value over several lines is not supported")
      else
        fail(k, e, "bad escape \\%s", c)
      end
    end
  end

  -- A single-quoted scalar at col: its end column and value.
  local function squoted(k, col)
    local s = L[k].s
    local j = col + 1
    local out = {}
    while true do
      local e = find(s, "'", j, true)
      if not e then
        fail(k, col, "a quoted value over several lines is not supported")
      end
      out[#out + 1] = sub(s, j, e - 1)
      if byte(s, e + 1) == 39 then
        out[#out + 1] = "'"
        j = e + 2
      else
        return e, concat(out)
      end
    end
  end

  -- A flow collection at col, on its line: its end column.
  local function flow(k, col)
    local s = L[k].s
    local depth, j = 0, col
    while j <= #s do
      local c = byte(s, j)
      if c == 91 or c == 123 then
        depth = depth + 1
      elseif c == 93 or c == 125 then
        depth = depth - 1
        if depth == 0 then
          return j
        end
      elseif c == 34 then
        j = dquoted(k, j)
      elseif c == 39 then
        j = squoted(k, j)
      end
      j = j + 1
    end
    fail(k, col, "a flow collection over several lines is not supported")
  end

  local scalar, flow_tree

  local function node_of(k, col, tok)
    local node, why = M.scalar_node(tok)
    if not node then
      fail(k, col, "%s", why)
    end
    return node
  end

  -- The tree of the flow collection at (k, col), and the column after it.
  function flow_tree(k, col)
    local s = L[k].s
    local open = sub(s, col, col)
    local close = open == "[" and "]" or "}"
    local node = open == "[" and { t = "a", n = 0 } or { t = "o", keys = {}, map = {} }
    local j = col + 1
    local function ws()
      j = j + #s:match("^%s*", j)
    end
    local function item()
      local c = sub(s, j, j)
      if c == "[" or c == "{" then
        local v
        v, j = flow_tree(k, j)
        return v
      end
      local at = j
      local tok, after = scalar(k, j, true)
      j = after
      return node_of(k, at, tok)
    end
    ws()
    while sub(s, j, j) ~= close do
      if j > #s then
        fail(k, col, "a flow collection over several lines is not supported")
      end
      if open == "{" then
        local key
        local c = sub(s, j, j)
        if c == '"' or c == "'" then
          local tok
          tok, j = scalar(k, j, true)
          key = tok.data
        else
          local colon = find(s, ":", j, true)
          if not colon then
            fail(k, j, "a 'key: value' entry expected")
          end
          key = sub(s, j, colon - 1):gsub("%s+$", "")
          j = colon
        end
        local mid = s:match("^%s*:%s*", j)
        if not mid then
          fail(k, j, "':' expected after the key")
        end
        j = j + #mid
        local v = item()
        if node.map[key] == nil then
          node.keys[#node.keys + 1] = key
        end
        node.map[key] = v
      else
        node.n = node.n + 1
        node[node.n] = item()
      end
      ws()
      if sub(s, j, j) == "," then
        j = j + 1
        ws()
      elseif sub(s, j, j) ~= close then
        fail(k, j, "',' or '%s' expected", close)
      end
    end
    return node, j + 1
  end

  local function unsupported_start(k, col, c, context)
    if c == "&" then
      fail(k, col, "anchors (&) are not supported")
    elseif c == "*" then
      fail(k, col, "aliases (*) are not supported")
    elseif c == "!" then
      fail(k, col, "tags (!) are not supported")
    elseif c == ">" then
      fail(k, col, "folded block scalars (>) are not supported yet; use |")
    elseif c == "%" or c == "@" or c == "`" then
      fail(k, col, "a plain value may not start with %s (quote it)", c)
    elseif context == "block" and (c == "," or c == "]" or c == "}") then
      fail(k, col, "a plain value may not start with %s (quote it)", c)
    end
  end

  -- The token of a scalar or flow value at (k, col); stop: the characters ending a plain
  -- scalar in flow context. Returns the token and the column after it.
  function scalar(k, col, flow_context)
    local s = L[k].s
    local c = sub(s, col, col)
    unsupported_start(k, col, c, flow_context and "flow" or "block")
    if c == '"' then
      local e, v = dquoted(k, col)
      return { text = sub(s, col, e), kind = "double", data = v }, e + 1
    elseif c == "'" then
      local e, v = squoted(k, col)
      return { text = sub(s, col, e), kind = "single", data = v }, e + 1
    elseif c == "[" or c == "{" then
      local tree, after = flow_tree(k, col)
      return { text = sub(s, col, after - 1), kind = "flow", data = tree }, after
    end
    if (c == "-" or c == "?") and (sub(s, col + 1, col + 1) == " " or col == #s) then
      fail(
        k,
        col,
        c == "-" and "a sequence as a value is not supported (write it as [..])"
          or "complex keys (?) are not supported"
      )
    end
    local e
    if flow_context then
      e = find(s, "[,%]}]", col) or (#s + 1)
      local hash = find(s, " #", col, true)
      if hash and hash < e then
        e = hash
      end
    else
      e = find(s, " #", col, true) or (#s + 1)
    end
    local v = sub(s, col, e - 1):gsub("%s+$", "")
    if v:find(": ", 1, true) or v:sub(-1) == ":" then
      fail(k, col, "a ': ' in a plain value (quote the value)")
    end
    local kind, data = M.resolve(v)
    return { text = v, kind = "plain", data = data, type = kind }, col + #v
  end

  -- A | block scalar whose header is at (k, col) under a key indented by kk: the token
  -- (its header, the rest of that line and its lines) and the line after it.
  local function block(k, col, kk)
    local s = L[k].s
    local h = s:match("^|[1-9]?[-+]?", col) or s:match("^|[-+]?[1-9]?", col)
    local after = col + #h
    rest_of_line(k, after)
    local ind_digit = tonumber(h:match("%d") or "")
    local chomp = h:match("[-+]") or ""
    local j = k + 1
    local ci = ind_digit and (kk + ind_digit) or nil
    local content, last_content = {}, k
    while j <= #L do
      local line = L[j].s
      if line:find("^ *$") then
        content[#content + 1] = { j = j, blank = true }
        j = j + 1
      else
        local ind = #line:match("^ *")
        if not ci then
          if ind <= kk then
            break
          end
          ci = ind
        end
        if ind < ci then
          break
        end
        content[#content + 1] = { j = j }
        last_content = j
        j = j + 1
      end
    end
    -- Blank lines after the last content line are the block's only when it keeps them.
    local upto = last_content
    if chomp == "+" then
      upto = j - 1
    end
    local textp, vals = { sub(s, col), L[k].eol }, {}
    for _, c in ipairs(content) do
      if c.j <= upto then
        textp[#textp + 1] = raw(c.j)
        vals[#vals + 1] = c.blank and "" or sub(L[c.j].s, (ci or 0) + 1)
      end
    end
    local body = concat(vals, "\n")
    local trailing = 0
    for x = #vals, 1, -1 do
      if vals[x] ~= "" then
        break
      end
      trailing = trailing + 1
    end
    if chomp == "-" then
      body = body:gsub("\n*$", "")
    elseif chomp == "" then
      body = body:gsub("\n*$", "") .. (#vals > trailing and "\n" or "")
    else
      body = body .. (#vals > 0 and "\n" or "")
    end
    -- The last line's ending is the field's, as after any value.
    local whole = concat(textp)
    local eol = whole:match("\r?\n$") or ""
    whole = whole:sub(1, #whole - #eol)
    local token = { text = whole, kind = "block", data = body, indent = (" "):rep(ci or (kk + 2)) }
    return token, upto + 1, eol
  end

  -- A key at (k, col): its raw text, its name, the column of the ':'.
  local function key_at(k, col)
    local s = L[k].s
    local c = sub(s, col, col)
    unsupported_start(k, col, c, "block")
    local name, e
    if c == '"' then
      e, name = dquoted(k, col)
    elseif c == "'" then
      e, name = squoted(k, col)
    else
      if c == "?" then
        fail(k, col, "complex keys (?) are not supported")
      end
      local colon = find(s, ":[ \t]", col) or (sub(s, -1) == ":" and #s or nil)
      local hash = find(s, " #", col, true)
      if not colon or (hash and hash < colon) then
        fail(k, col, "a 'key: value' line expected")
      end
      name = sub(s, col, colon - 1):gsub("%s+$", "")
      e = col + #name - 1
    end
    local colon = find(s, "^%s*:", e + 1)
    if not colon then
      fail(k, e + 1, "':' expected after the key")
    end
    local cpos = find(s, ":", e + 1, true)
    return sub(s, col, cpos - 1), name, cpos
  end

  -- The next line from j that is not blank or a comment (or #L + 1).
  local function content(j)
    while j <= #L and trivia(L[j].s) do
      j = j + 1
    end
    return j
  end

  local function is_dash(k, ind)
    local s = L[k].s
    return sub(s, ind + 1, ind + 2) == "- " or (#s == ind + 1 and sub(s, ind + 1) == "-")
  end

  local block_node

  -- The value after a key's ':' or a dash at (k, col) in a nested block under indentation
  -- ind: its node and the line after it.
  local function nested_value(k, col, ind)
    local s = L[k].s
    local c = sub(s, col, col)
    if c == "" or c == "#" then
      local j = content(k + 1)
      if j <= #L and (indent(j) > ind or (indent(j) == ind and is_dash(j, ind))) then
        return block_node(j)
      end
      return { t = "z" }, k + 1
    elseif c == "|" then
      local tok, nxt = block(k, col, ind)
      return { t = "s", v = tok.data }, nxt
    end
    local tok, after = scalar(k, col, false)
    rest_of_line(k, after)
    if tok.kind == "flow" then
      return tok.data, k + 1
    end
    return node_of(k, col, tok), k + 1
  end

  -- The mapping whose keys are at indentation ind, its first key at (j, first) (first
  -- defaults to ind + 1): its node and the line after it.
  local function mapping_node(j, ind, first)
    local node = { t = "o", keys = {}, map = {} }
    local col = first or (ind + 1)
    while true do
      local _, key, cpos = key_at(j, col)
      local vcol = cpos + 1 + #L[j].s:match("^[ \t]*", cpos + 1)
      local v
      v, j = nested_value(j, vcol, ind)
      if node.map[key] == nil then
        node.keys[#node.keys + 1] = key
      end
      node.map[key] = v
      local nj = content(j)
      if nj > #L or indent(nj) < ind or is_dash(nj, ind) then
        return node, j
      elseif indent(nj) > ind then
        fail(nj, indent(nj) + 1, "a value over several lines is not supported")
      end
      j, col = nj, ind + 1
    end
  end

  -- The block (a mapping or a sequence) whose first line is j: its node and the line
  -- after its last content line.
  function block_node(j)
    local ind = indent(j)
    if not is_dash(j, ind) then
      return mapping_node(j, ind)
    end
    local node = { t = "a", n = 0 }
    while true do
      local s = L[j].s
      local sp = s:match("^ *", ind + 2)
      local col = ind + 2 + #sp
      local rest = sub(s, col)
      local v
      local inline_map = rest ~= ""
        and not rest:find("^[#%[{'\"|]")
        and (find(rest, ":[ \t]") or rest:sub(-1) == ":")
      if inline_map then
        v, j = mapping_node(j, col - 1, col) -- "- key: value" starts a mapping
      else
        v, j = nested_value(j, col, ind)
      end
      node.n = node.n + 1
      node[node.n] = v
      local nj = content(j)
      if nj > #L or indent(nj) < ind or (indent(nj) == ind and not is_dash(nj, ind)) then
        return node, j
      elseif indent(nj) > ind then
        fail(nj, indent(nj) + 1, "bad indentation in a nested sequence")
      end
      j = nj
    end
  end

  -- A block field at (k, col) under a record whose keys are indented by kk: the field
  -- and the line after it.
  local function field(k, col, kk, indent_part)
    local s = L[k].s
    local keyraw, name, cpos = key_at(k, col)
    local ws = s:match("^[ \t]*", cpos + 1)
    local vcol = cpos + 1 + #ws
    local c = sub(s, vcol, vcol)
    local value, nxt, trail, eol
    local j = (c == "" or c == "#") and content(k + 1) or nil
    if j and j <= #L and (indent(j) > kk or (indent(j) == kk and is_dash(j, kk))) then
      -- A nested block: the lines under the key, a JSON value (design 13.11).
      local tree, after = block_node(j)
      local lines = {}
      for x = k + 1, after - 1 do
        lines[#lines + 1] = raw(x)
      end
      local body = L[k].eol .. table.concat(lines)
      local last_eol = body:match("\r?\n$") or ""
      value = {
        text = body:sub(1, #body - #last_eol),
        kind = "nested",
        data = tree,
        indent = sub(L[j].s, 1, indent(j)),
      }
      ws = sub(s, cpos + 1) -- spaces and a comment after the ':'
      trail, eol, nxt = "", last_eol, after
    elseif c == "" or c == "#" then
      value = { text = "", kind = "empty", data = NULL, type = "null" }
      trail, eol, nxt = sub(s, vcol), L[k].eol, k + 1
    elseif c == "|" then
      value, nxt, eol = block(k, vcol, kk)
      trail = ""
    else
      local after
      value, after = scalar(k, vcol, false)
      trail, eol, nxt = rest_of_line(k, after), L[k].eol, k + 1
    end
    local parts = { keyraw, ":", ws, value, trail, eol }
    if indent_part then
      table.insert(parts, 1, indent_part)
    end
    return { key = name, parts = parts, value = value, line = k }, nxt
  end

  -- A flow mapping record at (k, col): its parts after "- ".
  local function flow_record(k, col)
    local s = L[k].s
    local e = flow(k, col)
    local parts = { "{" } ---@type (string|table)[]
    local j = col + 1
    while true do
      local ws = s:match("^[ \t]*", j)
      if ws ~= "" then
        parts[#parts + 1] = ws
        j = j + #ws
      end
      if sub(s, j, j) == "}" then
        break
      end
      local kc = sub(s, j, j)
      local keyraw, name, after
      if kc == '"' or kc == "'" then
        local q
        if kc == '"' then
          q, name = dquoted(k, j)
        else
          q, name = squoted(k, j)
        end
        keyraw, after = sub(s, j, q), q + 1
      else
        local colon = find(s, ":", j, true)
        if not colon or colon > e then
          fail(k, j, "a 'key: value' entry expected")
        end
        keyraw = sub(s, j, colon - 1)
        name = keyraw:gsub("%s+$", "")
        after = colon
      end
      local mid = s:match("^%s*:%s*", after)
      if not mid then
        fail(k, after, "':' expected after the key")
      end
      local value, vend = scalar(k, after + #mid, true)
      parts[#parts + 1] = { key = name, parts = { keyraw, mid, value }, value = value, line = k }
      j = vend
      local sep = s:match("^%s*,?", j)
      parts[#parts + 1] = sep
      j = j + #sep
      if not sep:find(",") then
        local ws2 = s:match("^%s*", j)
        if sub(s, j + #ws2, j + #ws2) ~= "}" then
          fail(k, j, "',' or '}' expected")
        end
      end
    end
    parts[#parts + 1] = "}" .. rest_of_line(k, e + 1) .. L[k].eol
    return parts
  end

  if one_line then
    local line = { s = "", eol = "", pos = 1 }
    L[1] = line
    return function(raw_value)
      line.s = raw_value
      local c = byte(raw_value, 1)
      if c == 35 then -- # (a nested block under it does not fit)
        return NULL
      elseif c == 124 then -- |
        fail(1, 1, "goes on below")
      end
      local tok, after = scalar(1, 1, false)
      rest_of_line(1, after)
      if tok.type == "int" or tok.type == "float" then
        return number(tok.data, tok.type)
      elseif tok.kind == "flow" then
        return nested(tok.text, "flow", tok.data)
      end
      return tok.data
    end
  end

  -- The document.
  local doc = { eol = find(text, "\r\n", 1, true) and "\r\n" or "\n" }
  local head = { bom }
  local k = 1
  local started = false
  while k <= #L do
    local s = L[k].s
    if trivia(s) then
      head[#head + 1] = raw(k)
      k = k + 1
    elseif not started and (s:find("^%-%-%-%s*$") or s:find("^%-%-%-%s+#")) then
      started = true
      head[#head + 1] = raw(k)
      k = k + 1
    elseif s:find("^%%") then
      fail(k, 1, "directives (%%) are not supported")
    else
      break
    end
  end
  local records, rows, columns, seen = {}, {}, {}, {}
  -- What scan gives, its last call. LuaJIT's compiled code holds the functions above, and they
  -- the text, its lines and the rows: let go, or a large file stays in memory (json.lua too).
  local function finish(tail)
    local out = doc
    doc.head = concat(head)
    doc.tail = tail or ""
    doc.records = records
    doc.columns = columns
    if not want_cst then
      out = { columns = columns, rows = rows }
      if doc.schema then -- (its text around the rows: storage.describe)
        out.schema, out.head, out.tail = doc.schema, doc.head, doc.tail
      end
    end
    text, L, head, doc, records, rows, columns, seen = nil, nil, nil, nil, nil, nil, nil, nil
    return out
  end
  if k > #L then
    return finish()
  end
  local first = L[k].s

  -- The keys of the mapping at indentation top from line j on, but rows: into doc.schema (a
  -- tree, jsonvalue.lua). The line of rows and the column after its colon, or nil at the end.
  local top
  local opening = k
  local function members(j)
    local schema = doc.schema
    j = content(j)
    while j <= #L do
      local s = L[j].s
      if s:find("^%-%-%-") or s:find("^%.%.%.") then
        fail(j, 1, "several documents in one file are not supported")
      elseif indent(j) ~= top then
        fail(j, indent(j) + 1, "bad indentation (or a value over several lines: not supported)")
      end
      local _, key, cpos = key_at(j, top + 1)
      if schema.map[key] or key == "rows" and doc.rows_at then
        fail(j, top + 1, "a table's mapping has the key %q once", key)
      elseif key == "rows" then
        return j, cpos + 1
      end
      schema.keys[#schema.keys + 1] = key
      local vcol = cpos + 1 + #s:match("^[ \t]*", cpos + 1)
      local from = j
      schema.map[key], j = nested_value(j, vcol, top)
      local to = j - 1
      while trivia(L[to].s) do
        to = to - 1
      end
      local last = L[to]
      doc.members[#doc.members + 1] = {
        key = key,
        from = L[from].pos + (L[from].bom and 3 or 0),
        to = last.pos + (last.bom and 3 or 0) + #last.s + #last.eol - 1,
      }
      j = content(j)
    end
  end
  -- The mapping's end: its other keys from line j on, which are the tail with the text before.
  local function close(j, before)
    members(j)
    local named = doc.schema.map["$schema"]
    if not named or named.t ~= "s" then
      fail(opening, top + 1, "%s", NO_TABLE)
    end
    for x = j, #L do
      before[#before + 1] = raw(x)
    end
    return finish(concat(before))
  end

  local start = k
  if first:find("^ *[^-%s%[{#]") and (first:find(":%s") or first:find(":$")) then
    top, doc.schema, doc.members = indent(k), { t = "o", keys = {}, map = {} }, {}
    doc.top = top
    local at, col = members(k)
    if not at then
      fail(k, top + 1, "%s", NO_TABLE)
    end
    ---@cast at integer
    ---@cast col integer
    for j = k, at - 1 do
      head[#head + 1] = raw(j)
    end
    local s = L[at].s
    local rest = sub(s, col)
    local value = rest:match("^%s*([^%s#][^#]*)")
    local j = content(at + 1)
    doc.dash = (" "):rep(top + 2)
    if value or j > #L or not is_dash(j, indent(j)) or indent(j) < top then
      -- No records: [], or nothing.
      if value and not rest:find("^%s*%[%s*%]%s*$") and not rest:find("^%s*%[%s*%]%s+#") then
        fail(
          at,
          col + #rest:match("^%s*"),
          "a table's rows are a sequence of mappings (- key: value)"
        )
      end
      head[#head + 1] = sub(s, 1, col - 1)
      doc.rows_at = #concat(head)
      local tail = rest .. L[at].eol
      doc.flow_empty, doc.no_rows = value and tail or nil, not value
      if not value then
        head[#head + 1], tail = tail, ""
      end
      return close(at + 1, { tail })
    end
    head[#head + 1] = sub(s, 1, col - 1)
    doc.rows_at = #concat(head)
    head[#head + 1] = rest .. L[at].eol
    start = at + 1
    k = j
    first = L[k].s
  end
  if first:find("^%s*%[%s*%]%s*$") or first:find("^%s*%[%s*%]%s+#") then
    local tail = { raw(k) }
    doc.flow_empty = raw(k)
    for j = k + 1, #L do
      if not trivia(L[j].s) then
        fail(j, 1, "text after the empty sequence")
      end
      tail[#tail + 1] = raw(j)
    end
    return finish(concat(tail))
  end
  local c0 = indent(k)
  local function is_item(s)
    local r = sub(s, c0 + 1)
    return r == "-" or r:find("^%- ") ~= nil
  end
  if not is_item(first) then
    fail(k, c0 + 1, "%s", NO_TABLE)
  end

  local pending = {}
  k = start -- (the comments after rows: are the first record's)
  while k <= #L do
    local s = L[k].s
    if trivia(s) then
      pending[#pending + 1] = raw(k)
      k = k + 1
    else
      if s:find("^%-%-%-") or s:find("^%.%.%.") then
        fail(k, 1, "several documents in one file are not supported")
      end
      local ind = indent(k)
      if top == ind and not is_item(s) then
        return close(k, pending)
      elseif ind ~= c0 or not is_item(s) then
        fail(k, ind + 1, "a sequence item (- ...) expected at column %d", c0 + 1)
      end
      local after_dash = sub(s, c0 + 2)
      local sp = after_dash:match("^ *")
      local rest = sub(after_dash, #sp + 1)
      local rec = { lead = concat(pending) .. sub(s, 1, c0), sep = "", trail = "", pos = L[k].pos }
      pending = {}
      local parts
      local kk
      if rest:sub(1, 1) == "{" then
        parts = { "-" .. sp }
        for _, p in ipairs(flow_record(k, c0 + 2 + #sp)) do
          parts[#parts + 1] = p
        end
        rec.flow = true
        k = k + 1
      else
        parts = {}
        local j
        local f
        if rest == "" or rest:find("^#") then
          parts[1] = "-" .. sub(s, c0 + 2) .. L[k].eol
          j = k + 1
          while j <= #L and trivia(L[j].s) do
            parts[#parts + 1] = raw(j)
            j = j + 1
          end
          if j > #L or indent(j) <= c0 then
            fail(k, c0 + 1, "an empty sequence item (a record is a mapping)")
          end
          kk = indent(j)
          rec.key_indent = sub(L[j].s, 1, kk)
          f, j = field(j, kk + 1, kk, rec.key_indent)
        else
          kk = c0 + 1 + #sp
          rec.key_indent = (" "):rep(kk)
          parts[1] = "-" .. sp
          f, j = field(k, kk + 1, kk, nil)
        end
        parts[#parts + 1] = f
        local inner = {}
        while j <= #L do
          local line = L[j].s
          if trivia(line) then
            inner[#inner + 1] = raw(j)
            j = j + 1
          else
            local ind2 = indent(j)
            if ind2 <= c0 then
              break
            elseif ind2 ~= kk then
              fail(j, ind2 + 1, "bad indentation (or a value over several lines: not supported)")
            elseif sub(line, kk + 1, kk + 2) == "- " or sub(line, kk + 1) == "-" then
              fail(j, kk + 1, "a sequence item where a key was expected")
            end
            for _, t in ipairs(inner) do
              parts[#parts + 1] = t
            end
            inner = {}
            f, j = field(j, kk + 1, kk, sub(line, 1, kk))
            parts[#parts + 1] = f
          end
        end
        pending = inner
        k = j
      end
      rec.parts = parts
      cst.index(rec)
      -- Keys appear once; values for the rows.
      local names, row = {}, {}
      for _, fld in ipairs(rec.fields) do
        if names[fld.key] then
          fail(fld.line or k, 1, "the key %q appears twice in a record", fld.key)
        end
        names[fld.key] = true
        if not seen[fld.key] then
          seen[fld.key] = true
          columns[#columns + 1] = fld.key
        end
        if not want_cst then
          local v = fld.value
          local kind = v.kind
          if kind == "plain" or kind == "empty" then
            local t = v.type
            if t == "int" or t == "float" then
              row[fld.key] = number(v.data, t)
            else
              row[fld.key] = v.data
            end
          elseif kind == "flow" or kind == "nested" then
            row[fld.key] = nested(v.text, kind, v.data)
          else
            row[fld.key] = v.data
          end
        end
      end
      if want_cst then
        records[#records + 1] = rec
      else
        rows[#rows + 1] = row
      end
    end
  end
  if top then
    return close(k, pending)
  end
  return finish(concat(pending))
end

---The CST of a YAML text (codec/cst.lua). Raises CORRUPT, with the line, for malformed or
---unsupported YAML.
---@param text string
---@param ctx { file: string? }?
---@return table doc
function M.parse(text, ctx)
  return scan(text, ctx, true)
end

-- The quick reader: values only, without a table for each line, for what flatql and most
-- programs write: a record a sequence item, each like the first in its indentation, a field a
-- line. A record that is another (a block under a key, a flow mapping) is read by scan, alone.
-- At anything it is not sure of it gives nil, and scan reads the text, and says what is wrong.

-- A first character that makes a plain scalar something else, or may.
local SPECIAL = {}
for c in ("&*!>%@`,]}[{|\"'#?"):gmatch(".") do
  SPECIAL[byte(c)] = true
end
-- One that a number starts with, or a null's "~".
local NUMERIC = { [43] = true, [45] = true, [46] = true, [126] = true }
for c = 48, 57 do
  NUMERIC[c] = true
end

-- The value of a field that is at from .. last of the text, c its first byte; nil when it goes on
-- below or is an error. odd: reads one that is not simple (an escape, a flow collection, a comment
-- after it); number: ctx.number.
local function quick_value(text, from, last, c, odd, number, integers)
  if integers and (c == 45 or c >= 48 and c <= 57) then
    local v, after = digits(text, c == 45 and from + 1 or from)
    if v and after == last + 1 and (c ~= 45 or v > 0) then
      return c == 45 and -v or v
    end
  end
  local raw = sub(text, from, last)
  if c == 34 and find(raw, '^"[^"\\]*"$') or c == 39 and find(raw, "^'[^']*'$") then
    return sub(raw, 2, -2)
  elseif
    SPECIAL[c]
    or find(raw, " #", 1, true)
    or find(raw, ":", 1, true) and (find(raw, ": ", 1, true) or find(raw, ":%s*$"))
    or c == 45 and (byte(raw, 2) == 32 or find(raw, "^%-%s*$"))
  then
    local ok, value = pcall(odd, raw)
    if ok then
      return value
    end
    return nil
  end
  local z = byte(raw, -1)
  if z == 32 or z >= 9 and z <= 13 then
    raw = raw:gsub("%s+$", "")
  end
  if NUMERIC[c] then
    local kind, v = M.resolve(raw)
    if number and (kind == "int" or kind == "float") then
      return number(v, kind)
    end
    return v
  elseif NULLS[raw] then
    return NULL
  end
  local b = BOOLS[raw]
  if b ~= nil then
    return b
  end
  return raw
end

-- Whether the line at i is blank or a comment.
local function blank(text, i)
  return find(text, "^[ \t]*\r?\n", i) or find(text, "^[ \t]*#", i) or find(text, "^[ \t]*$", i)
end

-- The start of the line after the record that the line at i is in: the next item (its dash
-- after the spaces dash) or what else is at the margin, or the end. Whether the line before is
-- blank or a comment.
local function record_end(text, i, dash)
  local n, width = #text, #dash
  while true do
    local nl = find(text, "\n", i, true)
    if not nl then
      return n + 1, blank(text, i)
    end
    local c, d = byte(text, nl + 1), byte(text, nl + 1 + width)
    if
      not c
      or c ~= 32 and c ~= 9 and c ~= 10 and c ~= 13 and c ~= 35
      or d == 45 and find(text, "^" .. dash .. "%-[ \r\n]", nl + 1)
    then
      return nl + 1, blank(text, i)
    end
    i = nl + 1
  end
end

-- The records from i on, the first item's line: rows and columns, and where they end: after the
-- last one's lines; more: whether a key at the margin follows (a mapping's next).
local function quick_items(text, i, ctx, mapping)
  local dash, gap = text:match("^( *)%-( +)", i)
  if not dash then
    return nil
  end
  local item, inner = dash .. "-" .. gap, dash .. " " .. gap
  local number, odd = ctx and ctx.number, scan("", ctx, false, true)
  local integers, wanted = ctx and ctx.integers, ctx and ctx.wanted
  -- The lines' starts up to the colon, of the record before: { prefix, key, #, bytes... }, by the
  -- number of the line in its record, tried before the pattern.
  local starts, line = {}, 0
  local rows, columns, seen = {}, {}, {}
  local row, start -- the record, and where it starts
  -- How many records scan reads at a time: twice as many while none between is read here.
  local batch = 1
  local n, stop = #text, i
  while i <= n do
    local c1 = byte(text, i + #dash)
    line = c1 == 45 and 1 or line + 1
    local e, prefix, key, _
    local known = starts[line]
    if known then
      local len = known[3]
      for k = 1, len do
        if byte(text, i + k - 1) ~= known[k + 3] then
          len = 0
          break
        end
      end
      if len > 0 then
        e, prefix, key = i + len - 1, known[1], known[2]
      end
    end
    if not e then
      _, e, prefix, key = find(text, "^([ %-]*)([%w_\128-\255][%w_%-\128-\255]*):", i)
      if e and e - i < 64 then
        starts[line] = { prefix, key, e - i + 1, byte(text, i, e) }
      end
    end
    local nl = find(text, "\n", i, true) or n + 1
    local value
    if prefix == item then
      batch = start and 1 or batch
      row, start = {}, i
      rows[#rows + 1] = row
    end
    if prefix == item or prefix == inner and start and row[key] == nil then
      local last = byte(text, nl - 1) == 13 and nl <= n and nl - 2 or nl - 1
      local from = e + 1
      local c = byte(text, from)
      local spaced = from > last or c == 32 or c == 9 -- (a:b is no key)
      while from <= last and (c == 32 or c == 9) do
        from = from + 1
        c = byte(text, from)
      end
      if from > last then
        value = NULL -- (a nested block's first line does not fit)
      elseif spaced and wanted and not wanted[key] and not SPECIAL[c] then
        value = NULL
      elseif spaced then
        value = quick_value(text, from, last, c, odd, number, integers)
      end
    end
    if value ~= nil then
      row[key] = value
      if not seen[key] then
        seen[key] = true
        columns[#columns + 1] = key
      end
      i = nl + 1
      stop = i
    elseif blank(text, i) then
      i = nl + 1
    elseif prefix == "" and row then
      return rows, columns, stop, true
    else
      -- The record by itself, or with the next ones when the one before was read so too.
      if find(text, "^" .. dash .. "%-", i) and start ~= i then
        rows[#rows + 1] = {}
        start = i
      end
      if not start then
        return nil
      end
      local after, many = i, 0
      local trailing
      repeat
        after, trailing = record_end(text, after, dash)
        many = many + 1
      until many == batch or not find(text, "^" .. dash .. "%-[ \r\n]", after)
      if mapping and trailing then
        return nil -- (is it the record's, or the mapping's tail?)
      end
      local ok, t = pcall(scan, sub(text, start, after - 1), ctx, false)
      if not ok or #t.rows ~= many or t.schema then
        return nil
      end
      row = t.rows[1]
      for x = 1, many do
        rows[#rows + (x > 1 and 1 or 0)] = t.rows[x]
      end
      for _, name in ipairs(t.columns) do
        if not seen[name] then
          seen[name] = true
          columns[#columns + 1] = name
        end
      end
      batch = batch < 256 and batch * 2 or batch
      start, i, stop = nil, after, after
    end
  end
  return rows, columns, stop, false
end

local function quick(text, ctx)
  if not (ctx and ctx.checked) then
    txt.check(text, ctx and ctx.file)
  end
  -- The first line that is not blank or a comment.
  local i = sub(text, 1, 3) == "\239\187\191" and 4 or 1
  while blank(text, i) do
    local nl = find(text, "\n", i, true)
    if not nl then
      return nil
    end
    i = nl + 1
  end
  if find(text, "^ *%- ", i) then
    local rows, columns, _, more = quick_items(text, i, ctx, false)
    return rows and not more and { columns = columns, rows = rows } or nil
  end
  -- A mapping: its rows, then the rest as a text of its own.
  local _, at = find(text, "\nrows:[ \t]*\r?\n", i - 1)
  local first = at and at + 1
  while first and first <= #text and blank(text, first) do
    first = (find(text, "\n", first, true) or #text) + 1
  end
  local rows, columns, stop
  if first then
    rows, columns, stop = quick_items(text, first, ctx, true)
  end
  if not rows or not stop then
    return nil
  end
  local ok, out = pcall(scan, sub(text, 1, at) .. sub(text, stop), ctx, false)
  if not ok or not out.schema or #out.rows > 0 then
    return nil
  end
  out.columns, out.rows = columns, rows
  return out
end

---The values: { columns, rows = { { [key] = value } } }; numbers through
---ctx.number(literal, "int" | "float"), flow collections through ctx.nested(text); schema: a
---mapping's keys but rows, a tree.
function M.decode(text, ctx)
  return quick(text, ctx) or scan(text, ctx, false)
end

---A block mapping that is no table, whole, as a tree (a schema in a file of its own).
---@param text string
---@param ctx { file: string? }
---@return table tree
function M.tree(text, ctx)
  local tree
  text = text:gsub("^\239\187\191", ""):gsub("\r\n", "\n")
  text = ("\n" .. text):gsub("\n%-%-%-[ \t]*\n", "\n\n", 1):gsub("\n", "\n    ")
  scan("- v:" .. text, {
    file = ctx.file,
    nested = function(_, _, t)
      tree = t
      return t
    end,
  }, false)
  return tree or { t = "z" }
end

-- Encoding --------------------------------------------------------------------------

local jsonvalue = require("flatql.jsonvalue")

local YAML11 = {}
for w in ("y Y yes Yes YES n N no No NO on On ON off Off OFF"):gmatch("%S+") do
  YAML11[w] = true
end

---Whether a string can be written plain and read back as the same string (design 8.4:
---anything that could be read as null, a boolean, a number or a date is quoted).
function M.plain_ok(s)
  if s == "" or s:find("^%s") or s:find("%s$") or s:find("%c") then
    return false
  end
  if s:find("^[-?:,%[%]{}#&*!|>'\"%%@`]") then
    return false
  end
  if s:find(": ", 1, true) or s:find(" #", 1, true) or s:sub(-1) == ":" then
    return false
  end
  if M.resolve(s) ~= "string" or YAML11[s] then
    return false
  end
  if s:find("^[-+.]?%d") or s:find("^%.") then
    return false -- numbers, dates, times, versions: quoted to be safe
  end
  return true
end

local DQ_OUT = { ['"'] = '\\"', ["\\"] = "\\\\", ["\n"] = "\\n", ["\t"] = "\\t", ["\r"] = "\\r" }

---A string in double quotes.
function M.dquote(s)
  return '"'
    .. s:gsub('[%c"\\]', function(c)
      return DQ_OUT[c] or ("\\x%02X"):format(byte(c))
    end)
    .. '"'
end

local function key_text(name)
  if M.plain_ok(name) then
    return name
  end
  return M.dquote(name)
end

local function scalar_text(node)
  local t = node.t
  if t == "z" then
    return "null"
  elseif t == "b" then
    return node.v and "true" or "false"
  elseif t == "n" then
    return node.v
  elseif t == "s" then
    return M.plain_ok(node.v) and node.v or M.dquote(node.v)
  elseif t == "o" then
    return "{}"
  end
  return "[]"
end

local function filled(node)
  return (node.t == "o" and #node.keys > 0) or (node.t == "a" and node.n > 0)
end

-- The lines of a mapping or a sequence in block style, indented by ind.
local function emit(node, ind, out)
  if node.t == "o" then
    for _, k in ipairs(node.keys) do
      local v = node.map[k]
      if filled(v) then
        out[#out + 1] = ind .. key_text(k) .. ":"
        emit(v, ind .. "  ", out)
      else
        out[#out + 1] = ind .. key_text(k) .. ": " .. scalar_text(v)
      end
    end
    return
  end
  for i = 1, node.n do
    local v = node[i]
    if v.t == "o" and #v.keys > 0 then
      local inner = {}
      emit(v, ind .. "  ", inner)
      inner[1] = ind .. "- " .. inner[1]:sub(#ind + 3)
      for _, l in ipairs(inner) do
        out[#out + 1] = l
      end
    elseif v.t == "a" and v.n > 0 then
      out[#out + 1] = ind .. "-"
      emit(v, ind .. "  ", out)
    else
      out[#out + 1] = ind .. "- " .. scalar_text(v)
    end
  end
end

---A tree in block style under a key indented by key_indent: its text, from the line
---ending after the key's ':'.
function M.block_text(tree, ind, eol)
  local out = {}
  emit(tree, ind, out)
  return eol .. table.concat(out, eol)
end

local literal -- below

---A literal for a value (kinds as JSON's encode_value; "tree": data is a jsonvalue tree;
---"nonfinite": data is "nan", "inf" or "-inf");
---a value keeps the style of the one it replaces (old) when it can: a string its quotes,
---a nested block stays a block; else a JSON value is a one-line flow collection, and a
---new one (no old) a block placed by the record it goes in (reindent).
---@return string text, string kind, any data, table? extra
function M.encode_value(kind, data, old, eol)
  local text, k, d, extra = literal(kind, data, old, eol or "\n")
  if old and (old.kind == "nested" or old.kind == "empty") and k ~= "nested" then
    extra = { inline = true } -- no value was on the key's line
  end
  return text, k, d, extra
end

-- encode_value's text, kind, data and, for a nested block, extra.
function literal(kind, data, old, eol)
  if kind == "tree" then
    if not filled(data) then
      return scalar_text(data), (data.t == "o" or data.t == "a") and "flow" or "plain", data
    elseif old and old.kind == "nested" then
      return M.block_text(data, old.indent, eol), "nested", data, { indent = old.indent }
    elseif old then
      return jsonvalue.encode(data, true), "flow", data
    end
    local function reindent(key_indent)
      return M.block_text(data, key_indent .. "  ", eol)
    end
    return reindent("  "), "nested", data, { reindent = reindent, indent = "    " }
  end
  if kind == "null" then
    return "null", "plain", NULL
  elseif kind == "true" or kind == "false" then
    return kind, "plain", kind == "true"
  elseif kind == "number" then
    return data, "plain", data
  elseif kind == "nonfinite" then
    local lit = data == "nan" and ".nan" or (data == "inf" and ".inf" or "-.inf")
    return lit, "plain", lit
  elseif kind == "json" then
    return data, "flow", data
  end
  local style = old and old.kind
  if style == "block" and data:find("\n") and not data:find("^[ \t]") then
    -- Still a | block: indented as it was, chomping as the value's final line breaks.
    local body = data:gsub("\n+$", "")
    local trailing = #data - #body
    local header = trailing == 0 and "|-" or (trailing == 1 and "|" or "|+")
    eol = old.text:match("\r\n") and "\r\n" or eol
    local out = { header }
    for line in (body .. "\n"):gmatch("([^\n]*)\n") do
      out[#out + 1] = line == "" and "" or (old.indent .. line)
    end
    for _ = 2, trailing do
      out[#out + 1] = ""
    end
    local token_text = table.concat(out, eol)
    return token_text, "block", data
  elseif style == "single" and not data:find("%c") then
    return "'" .. data:gsub("'", "''") .. "'", "single", data
  elseif style == "double" or not M.plain_ok(data) then
    return M.dquote(data), "double", data
  end
  return data, "plain", data
end

-- Append a line ending to the last piece of a record when its text lacks one.
local function ensure_eol(rec, eol)
  local t = cst.record_text(rec)
  if t:find("\n$") then
    return
  end
  local parts = rec.parts
  while true do
    local last = parts[#parts]
    if type(last) == "string" then
      parts[#parts] = last .. eol
      return
    elseif last.parts then
      parts = last.parts
    else
      last.text = last.text .. eol
      return
    end
  end
end

---A new record in block style, a field a line (design 8.8), indented as the record before
---it (else not at all, keys under the dash + 2).
function M.new_record(doc, columns, literals)
  local prev = doc.records[#doc.records]
  local dash = prev and (prev.lead:match("([ ]*)$") or "") or doc.dash or ""
  local key_indent = dash .. "  "
  local parts = { "- " } ---@type (string|table)[]
  for i, name in ipairs(columns) do
    local v = literals[i]
    local value = { text = v.text, kind = v.kind, data = v.data, indent = v.indent }
    local ws = " "
    if v.reindent then -- a nested block, under this record's keys
      value.text, value.indent, ws = v.reindent(key_indent), key_indent .. "  ", ""
    end
    local fparts = { key_text(name), ":", ws, value, "", doc.eol }
    if i > 1 then
      table.insert(fparts, 1, key_indent)
    end
    parts[#parts + 1] = { key = name, parts = fparts, value = value }
  end
  return { lead = dash, parts = parts, sep = "", trail = "", key_indent = key_indent }
end

---Before an append: the last record ends its line; [] gives way to the records; the
---text before them ends its line.
function M.prepare_append(doc)
  local last = doc.records[#doc.records]
  if last then
    ensure_eol(last, doc.eol)
    return
  end
  if doc.flow_empty then
    doc.tail = doc.tail:sub(#doc.flow_empty + 1)
    doc.flow_empty = nil
  end
  if doc.head ~= "" and not doc.head:find("\n$") then
    doc.head = doc.head .. doc.eol
  end
end

---The parts for a field a record lacks: a line of its own under its keys, or ", k: v" in a
---flow record.
function M.new_field(doc, rec, key, text, kind, data, extra)
  local value = { text = text, kind = kind, data = data }
  local ws = " "
  if extra and extra.reindent and not rec.flow then
    value.text, ws = extra.reindent(rec.key_indent or "  "), ""
    value.indent = (rec.key_indent or "  ") .. "  "
  elseif extra and extra.reindent then
    value.text, value.kind = jsonvalue.encode(data, true), "flow"
  end
  if rec.flow then
    local field = { key = key, parts = { key_text(key), ": ", value }, value = value }
    if #rec.fields == 0 then
      return { field, at = 3 }, field
    end
    return { ", ", field }, field
  end
  ensure_eol(rec, doc.eol)
  local field = {
    key = key,
    parts = { rec.key_indent or "  ", key_text(key), ":", ws, value, "", doc.eol },
    value = value,
  }
  return { field }, field
end

-- A schema's scalar or list on one line: a relative path (./notes.yaml) plain, too.
local function schema_flow(node, inside)
  local v = node.v
  if node.t == "s" and v:find("^%.%.?/") and M.plain_ok((v:gsub("^%.+", ""))) and not inside then
    return v
  elseif node.t == "s" and inside and v:find("[,%[%]{}]") then
    return M.dquote(v)
  elseif node.t == "a" then
    local out = {}
    for i = 1, node.n do
      out[i] = schema_flow(node[i], true)
    end
    return "[" .. concat(out, ", ") .. "]"
  elseif node.t == "o" and node.keys[1] then
    return jsonvalue.encode(node, true)
  end
  return scalar_text(node)
end

---A new, empty table (an empty file). named: the file's name, for a mapping whose $schema is the
---file itself.
---@param named string?
function M.new_document(named)
  if named then
    return scan("$schema: " .. schema_flow({ t = "s", v = named }) .. "\nrows: []\n", nil, true)
  end
  return { head = "", records = {}, tail = "", eol = "\n" }
end

-- The comments in a text of a document's layout (not a key's or a value's): each "#..."
-- that starts a line or follows spaces, without its line ending.
local function layout_comments(s, out)
  for line in (s .. "\n"):gmatch("([^\n]*)\n") do
    local c = line:match("^[ \t]*(#.-)%s*$")
    if c then
      out[#out + 1] = c
    end
  end
  return out
end

-- A record's comments: in the strings of its layout, wherever in it (its values aside; a
-- key never reads as a comment: plain, it cannot start with #, quoted, it starts with
-- its quote).
local function record_comments(rec)
  local out = {}
  layout_comments(rec.lead, out)
  local function walk(parts)
    for _, p in ipairs(parts) do
      if type(p) == "string" then
        layout_comments(p, out)
      elseif p.parts then
        walk(p.parts)
      end
    end
  end
  walk(rec.parts)
  layout_comments(rec.sep or "", out)
  layout_comments(rec.trail or "", out)
  return out
end

local function comment_lines(list, indent, eol)
  local out = {}
  for k, c in ipairs(list) do
    out[k] = indent .. c .. eol
  end
  return table.concat(out)
end

---VACUUM (design 8.8): a new, empty document in the canonical layout, with the old one's
---line ending and the comments before and after its records; and the function that gives
---each new record (appended since, from the same row) its old one's comments, on lines
---before it.
---@param old table
---@return table doc, fun(olds: table[])
function M.vacuum(old)
  local eol = old.eol or "\n"
  local doc = {
    head = comment_lines(layout_comments(old.head or "", {}), "", eol),
    records = {},
    tail = comment_lines(layout_comments(old.tail or "", {}), "", eol),
    eol = eol,
  }
  if old.schema then -- the keys around its rows stay as they are
    doc.schema, doc.dash, doc.rows_at, doc.no_rows = old.schema, old.dash, old.rows_at, old.no_rows
    doc.head, doc.tail, doc.flow_empty = old.head, old.tail, old.flow_empty
  end
  return doc,
    function(olds)
      for i, rec in ipairs(doc.records) do
        local o = olds[i]
        local cs = o and record_comments(o) or {}
        if #cs > 0 then
          rec.lead = comment_lines(cs, rec.lead, eol) .. rec.lead
        end
      end
    end
end

---ALTER TABLE's change to the keys of every record (as JSON's alter). A block item whose
---first key goes: the next key moves up to its "- " line; an item left with no key is
---{}.
function M.alter(doc, op)
  if op.op == "add" then
    return false -- a missing key reads as the column's DEFAULT
  end
  if op.op == "rename" then
    cst.rename_key(doc, op.old, op.new, function(rec, name)
      if rec.flow and name:find("[,%[%]{}]") then
        return M.dquote(name)
      end
      return key_text(name)
    end)
  elseif op.op == "drop" then
    cst.drop_key(doc, op.name, function(rec, at, dropped)
      local parts = rec.parts
      if rec.flow then
        if #rec.fields == 0 and type(parts[at]) == "string" then
          parts[at] = parts[at]:gsub("^(%s*),", "%1", 1)
        end
        return
      end
      if #rec.fields == 0 then
        local eol = dropped.parts[#dropped.parts]
        eol = type(eol) == "string" and eol:match("\r?\n$") or doc.eol
        rec.parts, rec.flow = { "- ", "{", "}" .. eol }, true
        cst.index(rec)
        return
      end
      local first = dropped.parts[1]
      local nf = parts[at]
      if type(first) == "string" and first:find("%S") and type(nf) == "table" then
        -- It was on the "- " line: the next one is, without its indentation.
        local p1 = nf.parts[1]
        if type(p1) == "string" and not p1:find("%S") then
          table.remove(nf.parts, 1)
        end
      end
    end)
  end
end

-- A schema's node after its key's colon: a mapping in block style, a list on its key's line.
local function schema_text(node, ind, eol)
  if node.t ~= "o" or not node.keys[1] then
    return " " .. schema_flow(node)
  end
  local out = {}
  for i, k in ipairs(node.keys) do
    out[i] = eol .. ind .. key_text(k) .. ":" .. schema_text(node.map[k], ind .. "  ", eol)
  end
  return concat(out)
end

---The text around a table's rows with other members, as JSON's describe: a member written again is
---whole lines.
---@param head string
---@param tail string
---@param members table[]
---@return string head, string tail
function M.describe(head, tail, members)
  local text = head .. tail
  local doc = scan(text, nil, true)
  local eol = find(text, "\r\n", 1, true) and "\r\n" or "\n"
  local at, edits = {}, {}
  for _, m in ipairs(doc.members) do
    at[m.key] = m
  end
  local ind = (" "):rep(doc.top)
  local ended = byte(text, #text) == 10 -- whether the last line is (a file may not end it)
  local prev
  for _, want in ipairs(members) do
    local key, node = want[1], want[2]
    local m = at[key]
    local new = node and ind .. key_text(key) .. ":" .. schema_text(node, ind .. "  ", eol) .. eol
    if m and node then
      if jsonvalue.encode(doc.schema.map[key]) ~= jsonvalue.encode(node) then
        edits[#edits + 1] = { m.from, m.to, new }
        ended = ended or m.to == #text
      end
      prev = m
    elseif node then
      local before = (ended or prev.to < #text) and "" or eol
      ended = ended or prev.to == #text
      edits[#edits + 1] = { prev.to + 1, prev.to, before .. new }
    elseif m then
      edits[#edits + 1] = { m.from, m.to, "" }
    end
  end
  return cst.edited(head, tail, edits)
end

---The text of a document. A mapping's rows that are all gone are [].
---@param doc table
---@return string
function M.serialize(doc)
  if doc.schema and not (doc.records[1] or doc.flow_empty or doc.no_rows) then
    return sub(doc.head, 1, doc.rows_at) .. " []" .. sub(doc.head, doc.rows_at + 1) .. doc.tail
  end
  return cst.serialize(doc)
end

return M
