-- Extension versions (design 16.4-16.6): the version graph of a package and the path from
-- the data's version to the code's; what a unit does at open with each extension it
-- declares (enabled, upgraded, pending an upgrade, unavailable).
--
-- The graph's vertices are version names; its edges the package's upgrade steps
-- (upgrade/<from>--<to>/, cost 1; a downgrade when its init.lua says so) and, from each
-- version the control file lists as compatible, an edge to the code's version that does
-- nothing (cost 0). The path is PostgreSQL's (extension.c:1800 find_update_path):
-- Dijkstra by steps run, ties to the predecessor whose name sorts first.
local M = {}

local E = require("flatql.error")
local extension = require("flatql.extension")

---The version graph of a package: { [version] = { { to, step?, cost } } } and its
---vertices, sorted.
---@param fs table
---@param env table the package's environment (to load a step and see if it is a downgrade)
---@param pkg table
---@return table edges, string[] vertices
function M.graph(fs, env, pkg)
  local edges, seen, vertices = {}, {}, {}
  local function vertex(v)
    if not seen[v] then
      seen[v] = true
      vertices[#vertices + 1] = v
      edges[v] = {}
    end
  end
  vertex(pkg.version)
  for _, step in ipairs(extension.steps(fs, pkg)) do
    vertex(step.from)
    vertex(step.to)
    local d = extension.load_step(fs, env, pkg, step)
    step.downgrade = d.downgrade == true
    local list = edges[step.from]
    list[#list + 1] = { to = step.to, step = step, cost = 1 }
  end
  for _, v in ipairs(pkg.compatible) do
    if v ~= pkg.version then
      vertex(v)
      local list = edges[v]
      list[#list + 1] = { to = pkg.version, cost = 0 }
    end
  end
  table.sort(vertices)
  return edges, vertices
end

---The path from one version to another: its edges in order ({ to, step?, cost }), or nil.
---Downgrade steps are left out unless allowed.
---@param edges table from M.graph
---@param vertices string[]
---@param from string
---@param to string
---@param downgrades boolean?
---@return table[]?
function M.path(edges, vertices, from, to, downgrades)
  local dist, prev, via, known = {}, {}, {}, {}
  local all = {}
  for _, v in ipairs(vertices) do
    all[#all + 1] = v
  end
  if not edges[from] then
    all[#all + 1] = from -- a version the package does not know: reaches nothing
  end
  dist[from] = 0
  while true do
    -- get_nearest_unprocessed_vertex (extension.c:1666): the first of the closest.
    local u
    for _, v in ipairs(all) do
      if not known[v] and dist[v] and (u == nil or dist[v] < dist[u]) then
        u = v
      end
    end
    if u == nil then
      break
    end
    known[u] = true
    if u == to then
      break
    end
    for _, e in ipairs(edges[u] or {}) do
      if downgrades or not (e.step and e.step.downgrade) then
        local nd = dist[u] + e.cost
        local v = e.to
        if dist[v] == nil or nd < dist[v] then
          dist[v], prev[v], via[v] = nd, u, e
        elseif nd == dist[v] and prev[v] ~= nil and u < prev[v] then
          prev[v], via[v] = u, e -- ties to the name that sorts first (extension.c:1868)
        end
      end
    end
  end
  if not known[to] or from == to then
    return nil
  end
  local out = {}
  local v = to
  while v ~= from do
    table.insert(out, 1, via[v])
    v = prev[v]
  end
  return out
end

---A path as PostgreSQL's pg_extension_update_paths shows it: "1.0--1.1--2.0".
---@param from string
---@param path table[]
---@return string
function M.show(from, path)
  local t = { from }
  for _, e in ipairs(path) do
    t[#t + 1] = e.to
  end
  return table.concat(t, "--")
end

---Whether a path goes through a downgrade step.
function M.has_downgrade(path)
  for _, e in ipairs(path or {}) do
    if e.step and e.step.downgrade then
      return true
    end
  end
  return false
end

-- Kinds that change what queries compute, not what data means (design 16.6): with
-- another version of the data they are used as they are.
local QUERY_ONLY = { functions = true, aggregates = true, ["cli/modes"] = true }

local function query_only(pkg)
  for _, p in ipairs(pkg.provides) do
    if not QUERY_ONLY[p.kind] then
      return false
    end
  end
  return true
end

---The paths of an enabled package from a version to its code's: the one without
---downgrades, and the shortest with.
---@param realm table
---@param pkg table
---@param from string
---@return table? up, table? any
function M.paths(realm, pkg, from)
  local fs = realm:fs()
  local edges, vertices = M.graph(fs, pkg.env, pkg)
  return M.path(edges, vertices, from, pkg.version, false),
    M.path(edges, vertices, from, pkg.version, true)
end

---What a unit (a Dbs) does with each extension it declares, at open (design 16.6), its
---requires first. Fills d.ext_state[name] = { state, version, reason?, from?, to? } and
---d.upgrades (the automatic upgrades to run once the handle is open), and leaves notices
---in realm.notices.
---@param d table the unit's Dbs
---@param entries table[] { { name, version } } (catalog:extensions())
---@param opts table { readonly, manual }
function M.open_unit(d, entries, opts)
  local realm = d.realm
  d.ext_state, d.upgrades = {}, {}
  local version, done = {}, {}
  for _, e in ipairs(entries) do
    version[e.name] = e.version
  end
  local fs = realm:fs()
  local function visit(name)
    if done[name] then
      return
    end
    done[name] = true
    local ok, found = pcall(extension.find, fs, realm.extension_path, name)
    for _, req in ipairs(ok and found and found.requires or {}) do
      if version[req:lower()] then
        visit(req:lower())
      end
    end
    M.decide(d, name, version[name], opts)
  end
  for _, e in ipairs(entries) do
    visit(e.name)
  end
end

local function notice(realm, fmt, ...)
  local q = realm.notices
  q[#q + 1] = { kind = "notice", message = fmt:format(...) }
end

---Decide one extension of a unit (open_unit).
function M.decide(d, name, version, opts)
  local realm = d.realm
  local was = realm.packages[name]
  local st = { version = version }
  d.ext_state[name] = st
  local ok, err = E.pcall(function()
    for _, req in ipairs((was or {}).requires or {}) do
      local rs = d.ext_state[req:lower()]
      if rs and rs.state ~= "enabled" then
        E.raise("ERROR", "extension %s requires %s: %s", name, req, rs.reason)
      end
    end
    return realm:enable(name, "declared")
  end)
  if not ok then
    st.state, st.reason = "unavailable", E.is(err) and err.message or tostring(err)
    realm.unavailable[name] = { version = version, reason = st.reason }
    return
  end
  local pkg = err
  pkg.extversion = pkg.extversion or version
  realm.unavailable[name] = nil
  for _, req in ipairs(pkg.requires) do
    local rs = d.ext_state[req:lower()]
    if rs and rs.state ~= "enabled" then
      st.state = "unavailable"
      st.reason = ("extension %s requires %s: %s"):format(name, req, rs.reason)
      return
    end
  end
  st.code = pkg.version
  if pkg.version == version then
    st.state = "enabled"
    return
  end
  for _, v in ipairs(pkg.compatible) do
    if v == version then
      st.state = "enabled"
      return
    end
  end
  if query_only(pkg) then
    st.state = "enabled"
    notice(
      realm,
      "extension %s: the data is of version %s, the code of version %s; it only adds "
        .. "what queries use, so it is used as it is",
      name,
      version,
      pkg.version
    )
    return
  end
  local pok, up, any = E.pcall(M.paths, realm, pkg, version)
  if not pok then
    st.state, st.reason = "unavailable", E.is(up) and up.message or tostring(up)
    return
  end
  st.from, st.to = version, pkg.version
  local update = ("ALTER EXTENSION %s UPDATE"):format(name)
  local undone = require("flatql.backup").restored(d, name, version, pkg.version)
  if undone then
    d.ext_state[name] = require("flatql.backup").restored_state(name, undone, pkg.version)
    return
  end
  if up then
    if opts.readonly or opts.manual then
      st.state = "pending_upgrade"
      st.reason = ("extension %s is to be upgraded from %s to %s (%s)"):format(
        name,
        version,
        pkg.version,
        opts.readonly and "not in a read-only handle: open it to write" or update
      )
      return
    end
    st.state = "pending_upgrade"
    st.reason = ("extension %s is being upgraded from %s to %s"):format(name, version, pkg.version)
    d.upgrades[#d.upgrades + 1] = name
  elseif any then
    st.state = "pending_upgrade"
    st.reason = (
      "extension %s: the data of version %s reaches the code's %s only through "
      .. "a downgrade (%s)"
    ):format(name, version, pkg.version, update)
  else
    st.state = "unavailable"
    st.reason = ("extension %s has no update path from version %s to version %s"):format(
      name,
      version,
      pkg.version
    )
  end
end

return M
