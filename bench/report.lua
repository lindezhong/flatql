-- The benchmark results of one run (bench/helpers.lua adds them, bench/output.lua finishes
-- the run): written to deps/bench/<rt>.json, printed as a table, compared with
-- bench/baseline/<rt>.json. A slower result is reported, never a failure.
local M = {}

M.results = {} ---@type { name: string, ns: number, kb: number, samples: integer, ops: integer }[]

local function runtime()
  local rt = os.getenv("FLATQL_RT")
  if rt and rt ~= "" then
    return rt
  end
  return rawget(_G, "jit") and "jit" or (_VERSION:match("(%d+%.%d+)"))
end

-- A JSON subset: the shape written here (objects, arrays, strings, numbers).
local function encode(v, indent)
  indent = indent or ""
  local t = type(v)
  if t == "number" then
    return (v == math.floor(v) and ("%d"):format(v)) or ("%.6g"):format(v)
  elseif t == "string" then
    return '"'
      .. v:gsub('[%c"\\]', function(c)
        return ("\\u%04x"):format(c:byte())
      end)
      .. '"'
  elseif v[1] ~= nil or next(v) == nil then
    local parts = {}
    for i, x in ipairs(v) do
      parts[i] = indent .. "  " .. encode(x, indent .. "  ")
    end
    return "[\n" .. table.concat(parts, ",\n") .. "\n" .. indent .. "]"
  else
    local keys = {}
    for k in pairs(v) do
      keys[#keys + 1] = k
    end
    table.sort(keys)
    local parts = {}
    for i, k in ipairs(keys) do
      parts[i] = encode(k) .. ": " .. encode(v[k], indent)
    end
    return "{ " .. table.concat(parts, ", ") .. " }"
  end
end

local function decode(s)
  local i = 1
  local value
  local function ws()
    i = s:find("%S", i) or (#s + 1)
  end
  local function str()
    local j = i + 1
    local out = {}
    while true do
      local c = s:sub(j, j)
      if c == '"' then
        break
      elseif c == "\\" then
        local hex = s:match("^u(%x%x%x%x)", j + 1)
        out[#out + 1] = hex and string.char(tonumber(hex, 16) % 256) or s:sub(j + 1, j + 1)
        j = j + (hex and 6 or 2)
      elseif c == "" then
        error("unterminated string")
      else
        out[#out + 1] = c
        j = j + 1
      end
    end
    i = j + 1
    return table.concat(out)
  end
  function value()
    ws()
    local c = s:sub(i, i)
    if c == "{" then
      local obj = {}
      i = i + 1
      ws()
      if s:sub(i, i) == "}" then
        i = i + 1
        return obj
      end
      while true do
        ws()
        local k = str()
        ws()
        i = i + 1 -- :
        obj[k] = value()
        ws()
        local d = s:sub(i, i)
        i = i + 1
        if d == "}" then
          return obj
        end
      end
    elseif c == "[" then
      local arr = {}
      i = i + 1
      ws()
      if s:sub(i, i) == "]" then
        i = i + 1
        return arr
      end
      while true do
        arr[#arr + 1] = value()
        ws()
        local d = s:sub(i, i)
        i = i + 1
        if d == "]" then
          return arr
        end
      end
    elseif c == '"' then
      return str()
    else
      local num = s:match("^-?[%d.eE+-]+", i)
      i = i + #num
      return tonumber(num)
    end
  end
  return value()
end

local function read(path)
  local f = io.open(path, "rb")
  if not f then
    return nil
  end
  local s = f:read("*a")
  f:close()
  return s
end

---@param r { name: string, ns: number, kb: number, samples: integer, ops: integer }
function M.add(r)
  M.results[#M.results + 1] = r
end

local function human(ns)
  if ns >= 1e9 then
    return ("%.2f s"):format(ns / 1e9)
  elseif ns >= 1e6 then
    return ("%.2f ms"):format(ns / 1e6)
  elseif ns >= 1e3 then
    return ("%.2f us"):format(ns / 1e3)
  end
  return ("%.0f ns"):format(ns)
end

---Write deps/bench/<rt>.json and print the table with the change from the baseline.
function M.finish()
  local rt = runtime()
  os.execute("mkdir -p deps/bench")
  local f = assert(io.open(("deps/bench/%s.json"):format(rt), "wb"))
  f:write(encode({ runtime = rt, results = M.results }), "\n")
  f:close()

  local base = {}
  local text = read(("bench/baseline/%s.json"):format(rt))
  if text then
    for _, r in ipairs(decode(text).results or {}) do
      base[r.name] = r
    end
  end
  local w = 4
  for _, r in ipairs(M.results) do
    w = math.max(w, #r.name)
  end
  local line = "%-" .. w .. "s  %12s  %12s  %10s  %s\n"
  io.stdout:write(("\nbench (%s)\n"):format(rt))
  io.stdout:write(line:format("case", "time / op", "alloc / op", "baseline", "change"))
  for _, r in ipairs(M.results) do
    local b = base[r.name]
    local change = "-"
    if b and b.ns > 0 then
      local pct = (r.ns - b.ns) / b.ns * 100
      change = ("%+.1f%%%s"):format(pct, pct > 10 and "  slower" or "")
    end
    io.stdout:write(
      line:format(r.name, human(r.ns), ("%.2f KB"):format(r.kb), b and human(b.ns) or "-", change)
    )
  end
  io.stdout:write(("results: deps/bench/%s.json\n"):format(rt))
end

M._encode, M._decode = encode, decode

return M
