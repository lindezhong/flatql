-- Locks on a lock file (ARCHITECTURE.md#fs-backends, design 7.10.5): SQLite's three levels
-- on byte ranges of a file used for nothing else, as os_unix.c and os_win.c take them:
--   PENDING (byte 0)        held while getting EXCLUSIVE: no new SHARED meanwhile
--   RESERVED (byte 1)       one writer preparing; readers go on
--   SHARED (bytes 2-511)    read locks of the readers; EXCLUSIVE is a write lock on all
-- A backend gives the primitives (open a file, lock or unlock a range, without waiting);
-- this module keeps, per lock file, one handle for the whole process (closing another
-- descriptor of the file would drop POSIX locks) and the levels held.
local M = {}

local PENDING, RESERVED, SHARED, SHARED_LEN = 0, 1, 2, 510

---A lock manager on a backend's primitives:
---  open(path) -> handle | nil, err
---  lock(handle, exclusive, start, len) -> true | false (busy) | nil, err
---  unlock(handle, start, len)
---  windows: ranges are unlocked exactly as locked, and a shared lock of the process
---  conflicts with its own exclusive one (LockFileEx), so EXCLUSIVE drops SHARED first.
---@param prim table
---@return table { lock = fn(key, path, mode), unlock = fn(key) }
function M.new(prim)
  local files = {}

  local function state(key, path)
    local st = files[key]
    if not st then
      local h, err = prim.open(path)
      if not h then
        return nil, err
      end
      st = { h = h }
      files[key] = st
    end
    return st
  end

  local function take(st, field, exclusive, start, len)
    if st[field] then
      return true
    end
    local ok, err = prim.lock(st.h, exclusive, start, len)
    if ok then
      st[field] = exclusive and "x" or "s"
      return true
    end
    return ok, err
  end

  local function drop(st, field, start, len)
    if st[field] then
      prim.unlock(st.h, start, len)
      st[field] = nil
    end
  end

  local function busy(err)
    if err then
      return nil, err, "io"
    end
    return nil, "busy", "busy"
  end

  local lm = {}

  ---Take a level ("shared", "reserved" or "exclusive") on the lock file at path, keyed by
  ---key (its absolute path), without waiting. A level includes the ones below it.
  function lm.lock(key, path, mode)
    local st, err = state(key, path)
    if not st then
      return nil, err, "io"
    end
    if st.exclusive then
      return true
    end
    if mode == "shared" or mode == "reserved" then
      local had = st.shared ~= nil
      local ok, e = take(st, "shared", false, SHARED, SHARED_LEN)
      if not ok then
        return busy(e)
      end
      if mode == "reserved" then
        ok, e = take(st, "reserved", true, RESERVED, 1)
        if not ok then
          if not had then
            drop(st, "shared", SHARED, SHARED_LEN)
          end
          return busy(e)
        end
      end
      return true
    elseif mode == "exclusive" then
      local ok, e = take(st, "pending", true, PENDING, 1)
      if not ok then
        return busy(e)
      end
      local had_shared = st.shared
      if prim.windows and had_shared then
        drop(st, "shared", SHARED, SHARED_LEN)
      end
      -- POSIX: fcntl converts the process's own read lock into a write lock.
      local x
      x, e = prim.lock(st.h, true, SHARED, SHARED_LEN)
      if not x then
        if prim.windows and had_shared then
          take(st, "shared", false, SHARED, SHARED_LEN)
        end
        drop(st, "pending", PENDING, 1)
        return busy(e)
      end
      st.shared = "x"
      local had_reserved = st.reserved ~= nil
      if not had_reserved then
        local r = take(st, "reserved", true, RESERVED, 1)
        if not r then -- cannot be held by another without its SHARED: keep going
          st.reserved = nil
        end
      end
      st.exclusive = true
      return true
    end
    error("unknown lock mode " .. tostring(mode), 2)
  end

  ---Release every level held on the lock file (the handle stays open).
  function lm.unlock(key)
    local st = files[key]
    if not st then
      return true
    end
    drop(st, "reserved", RESERVED, 1)
    drop(st, "shared", SHARED, SHARED_LEN)
    drop(st, "pending", PENDING, 1)
    st.exclusive = nil
    return true
  end

  ---From EXCLUSIVE back to a level held before ("shared" or "reserved"; nil: none), as a
  ---commit made inside a transaction leaves it (a sequence's nextval): fcntl turns the
  ---write lock into a read lock at once; LockFileEx needs the range unlocked first, while
  ---PENDING keeps another writer out.
  function lm.downgrade(key, mode)
    local st = files[key]
    if not st or not st.exclusive then
      return true
    elseif not mode then
      return lm.unlock(key)
    end
    if prim.windows then
      prim.unlock(st.h, SHARED, SHARED_LEN)
    end
    local ok, err = prim.lock(st.h, false, SHARED, SHARED_LEN)
    st.exclusive = nil
    if not ok then
      st.shared = nil
      lm.unlock(key)
      return nil, err or "busy", err and "io" or "busy"
    end
    st.shared = "s"
    if mode == "shared" then
      drop(st, "reserved", RESERVED, 1)
    end
    drop(st, "pending", PENDING, 1)
    return true
  end

  ---The levels held (for tests): a table of booleans.
  function lm.held(key)
    local st = files[key] or {}
    return {
      shared = st.shared ~= nil,
      reserved = st.reserved ~= nil,
      exclusive = st.exclusive == true,
    }
  end

  return lm
end

return M
