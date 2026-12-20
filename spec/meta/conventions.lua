-- The checks of ARCHITECTURE.md#conventions that a linter does not make, on the library's
-- source (lua/flatql/): Lua 5.1 syntax only, no vim, no external programs, ffi only in the
-- FFI fs backends, a header comment and `return M` at the end (`return { ... }` for a
-- descriptor: functions/, aggregates/, collations/, formats/, cli/modes/, table_functions/,
-- fdw/).
-- The source is tokenized first so that strings and comments never count.
local M = {}

---The code of a chunk with its strings and comments blanked out (same length and lines, so
---positions stay right), and whether it starts with a comment.
---@param src string
---@return string code, boolean header
function M.strip(src)
  local out, i, n = {}, 1, #src
  local function blank(s)
    return (s:gsub("[^\n]", " "))
  end
  local header = src:match("^#![^\n]*\n%s*%-%-") ~= nil or src:match("^%s*%-%-") ~= nil
  while i <= n do
    local c = src:sub(i, i)
    if c == "-" and src:sub(i + 1, i + 1) == "-" then
      local eq = src:match("^%[(=*)%[", i + 2)
      local j
      if eq then
        local _, e = src:find("]" .. eq .. "]", i + 2, true)
        j = e or n
      else
        j = (src:find("\n", i, true) or (n + 1)) - 1
      end
      out[#out + 1] = blank(src:sub(i, j))
      i = j + 1
    elseif c == "[" and src:match("^%[=*%[", i) then
      local eq = src:match("^%[(=*)%[", i)
      local _, e = src:find("]" .. eq .. "]", i, true)
      local j = e or n
      out[#out + 1] = blank(src:sub(i, j))
      i = j + 1
    elseif c == '"' or c == "'" then
      local j = i + 1
      while j <= n do
        local d = src:sub(j, j)
        if d == "\\" then
          j = j + 2
        elseif d == c or d == "\n" then
          break
        else
          j = j + 1
        end
      end
      out[#out + 1] = blank(src:sub(i, j))
      i = j + 1
    elseif c == "#" and i == 1 and src:sub(2, 2) == "!" then
      local j = (src:find("\n", 1, true) or (n + 1)) - 1
      out[#out + 1] = blank(src:sub(1, j))
      i = j + 1
    else
      out[#out + 1] = c
      i = i + 1
    end
  end
  return table.concat(out), header
end

-- Patterns on the stripped code: what each finds, and the rule.
local RULES = {
  { "%f[%w_]goto%f[^%w_]", "goto (not in Lua 5.1)" },
  { "//", "// integer division (not in Lua 5.1)" },
  { "[^~<>=]&", "& bitwise and (not in Lua 5.1)" },
  { "|", "| bitwise or (not in Lua 5.1)" },
  { "~[^=]", "~ bitwise not / xor (not in Lua 5.1)" },
  { "<<", "<< shift (not in Lua 5.1)" },
  { ">>", ">> shift (not in Lua 5.1)" },
  { "%f[%w_]utf8%s*%.", "the utf8 library (not in Lua 5.1)" },
  { "%f[%w_]vim%f[^%w_]", "vim (flatql has no Neovim code)" },
  { "io%s*%.%s*popen", "io.popen (no external programs)" },
  { "os%s*%.%s*execute", "os.execute (no external programs)" },
  -- Lua 5.1 functions that Lua 5.2+ removed: the code must run on 5.4 too.
  { "table%s*%.%s*maxn", "table.maxn (not in Lua 5.2+)" },
  { "table%s*%.%s*getn", "table.getn (not in Lua 5.2+)" },
  { "math%s*%.%s*pow", "math.pow (not in Lua 5.3+)" },
  { "math%s*%.%s*mod%f[^%w_]", "math.mod (not in Lua 5.2+)" },
  { "math%s*%.%s*ldexp", "math.ldexp (not in Lua 5.3+)" },
  { "string%s*%.%s*gfind", "string.gfind (not in Lua 5.2+)" },
  { "%f[%w_.]setfenv%f[^%w_]", "setfenv (not in Lua 5.2+)" },
  { "%f[%w_.]getfenv%f[^%w_]", "getfenv (not in Lua 5.2+)" },
  { "%f[%w_.]loadstring%f[^%w_]", "loadstring (not in Lua 5.2+; use load)" },
  { "%f[%w_.]module%s*%(", "module() (not in Lua 5.2+)" },
}

---The problems of one file: { line, message } in order.
---@param path string its path under lua/flatql/ (for the ffi rule)
---@param src string its content
---@return { [1]: integer, [2]: string }[]
function M.check(path, src)
  local code, header = M.strip(src)
  local found = {}
  local function add(pos, msg)
    local line = 1
    for _ in code:sub(1, pos):gmatch("\n") do
      line = line + 1
    end
    found[#found + 1] = { line, msg }
  end
  for _, r in ipairs(RULES) do
    local init = 1
    while true do
      local s, e = code:find(r[1], init)
      if not s then
        break
      end
      add(s, r[2])
      init = e + 1
    end
  end
  if not path:match("fs/ffi_[%w_]+%.lua$") then
    -- The module name is a string (blanked in code): find require("ffi") in the source, at
    -- a `require` that is code, not a comment; and any use of a variable named ffi.
    local s = code:find("%f[%w_]ffi%f[^%w_]")
    local init = 1
    while not s do
      local r, e = src:find("require%s*%(?%s*[\"']ffi[\"']", init)
      if not r then
        break
      end
      if code:sub(r, r + 6) == "require" then
        s = r
      end
      init = e + 1
    end
    if s then
      add(s, "ffi outside fs/ffi_*.lua")
    end
  end
  if code:find("%f[%w_.]unpack%s*%(") and not code:find("local%s+unpack%s*=") then
    add(code:find("%f[%w_.]unpack%s*%("), "unpack without `local unpack = unpack or table.unpack`")
  end
  if not header then
    add(1, "no header comment (what the module does)")
  end
  local last = code:match("([^\n]*%S[^\n]*)%s*$") or ""
  if
    path:match("/functions/[%w_]+%.lua$")
    or path:match("/aggregates/[%w_]+%.lua$")
    or path:match("/collations/[%w_]+%.lua$")
    or path:match("/formats/[%w_]+/init%.lua$")
    or path:match("/cli/modes/[%w_]+%.lua$")
    or path:match("/table_functions/[%w_]+%.lua$")
    or path:match("/fdw/[%w_]+%.lua$")
  then
    -- A descriptor (design 16.12, 16.13): `return { ... }`, or another one required.
    local tbl = (last:match("^}%s*$") and code:find("\nreturn%s+{")) or last:match("^return%s+{")
    if not tbl and not last:match("^return%s+require") then
      add(#code, "a descriptor does not end with `return { ... }`")
    end
  elseif not last:match("^return%s+[%a_][%w_]*%s*$") then
    add(#code, "does not end with `return M`")
  end
  table.sort(found, function(a, b)
    return a[1] < b[1]
  end)
  return found
end

return M
