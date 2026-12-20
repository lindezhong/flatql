-- A wrapper for the specs: tables in memory (by the table option `name`, else the table's
-- name), rows kept by column name; every call logged. The state is _G.FDWKIT, which the
-- specs read and reset. The server option fail_commit = 'true' makes pre_commit fail.
local function state()
  local s = _G.FDWKIT
  if not s then
    s = { tables = {}, log = {} }
    _G.FDWKIT = s
  end
  return s
end

local function log(fmt, ...)
  local l = state().log
  l[#l + 1] = fmt:format(...)
end

local function rows_of(ctx)
  local key = ctx.server .. "." .. (ctx.options.table.name or ctx.table)
  local t = state().tables
  t[key] = t[key] or {}
  return t[key]
end

local function text(ctx, v)
  return v == ctx.types.NULL and "NULL" or ctx.types.totext(v)
end

local function keyed(ctx, row)
  local out = {}
  for i, n in ipairs(ctx.names) do
    out[n] = row[i]
  end
  return out
end

local function hook(name)
  return function(ctx, sp)
    log("%s %s%s", name, ctx.server, sp and (" " .. sp) or "")
    if name == "pre_commit" and ctx.options.server.fail_commit == "true" then
      error("the remote refused to commit")
    end
  end
end

return {
  scan = function(ctx, quals)
    local q = {}
    for i, c in ipairs(quals) do
      local v = text(ctx, c.value)
      q[i] = c.column .. c.op .. (type(c.value) == "string" and ("'" .. v .. "'") or v)
    end
    log("scan %s [%s]", ctx.table, table.concat(q, " AND "))
    local out = {}
    for i, r in ipairs(rows_of(ctx)) do
      out[i] = r -- the row itself: what update and delete get back
    end
    return out
  end,
  insert = function(ctx, row)
    local r = keyed(ctx, row)
    if ctx.options.table.stamp then
      r[ctx.options.table.stamp] = "remote" -- a value the source sets (RETURNING sees it)
    end
    local list = rows_of(ctx)
    list[#list + 1] = r
    log("insert %s %s", ctx.table, text(ctx, row[1]))
    return r
  end,
  update = function(ctx, old, new)
    local list = rows_of(ctx)
    for i, r in ipairs(list) do
      if r == old then
        list[i] = keyed(ctx, new)
        log("update %s %s", ctx.table, text(ctx, new[1]))
        return list[i]
      end
    end
    error("no such row")
  end,
  delete = function(ctx, old)
    local list = rows_of(ctx)
    for i, r in ipairs(list) do
      if r == old then
        table.remove(list, i)
        log("delete %s", ctx.table)
        return
      end
    end
    error("no such row")
  end,
  begin = hook("begin"),
  pre_commit = hook("pre_commit"),
  commit = hook("commit"),
  abort = hook("abort"),
  savepoint = hook("savepoint"),
  release = hook("release"),
  rollback_to = hook("rollback_to"),
  explain = function(ctx)
    return "Memory Table: " .. (ctx.options.table.name or ctx.table)
  end,
}
