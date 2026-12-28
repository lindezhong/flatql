-- The FFI fs backend on POSIX (ARCHITECTURE.md#fs-backends, design 12.2): libc through
-- LuaJIT's ffi, on Linux (glibc, musl) and macOS, x64 and arm64. Every declaration is
-- under a flatql_ name redirected to the libc symbol (__asm__), so other code declaring
-- the same functions or structs never clashes; struct layouts are declared per system
-- and architecture, read only for the fields used, and padded at the end.
local M = {}

local stdlib = require("flatql.fs.stdlib")
local lockfile = require("flatql.fs.lockfile")

M.name = "ffi"
M.windows = false

local ffi, C
local P = {} -- per platform constants

for _, k in ipairs({ "read", "open", "write", "remove", "rename" }) do
  M[k] = stdlib[k]
end

local DECL = [[
typedef struct { long tv_sec; long tv_nsec; } flatql_timespec;
int flatql_open(const char *path, int flags, ...) __asm__("open");
int flatql_close(int fd) __asm__("close");
int flatql_isatty(int fd) __asm__("isatty");
int flatql_fsync(int fd) __asm__("fsync");
int flatql_rmdir(const char *path) __asm__("rmdir");
int flatql_nanosleep(const flatql_timespec *req, flatql_timespec *rem) __asm__("nanosleep");
int flatql_clock_gettime(int clock, flatql_timespec *ts) __asm__("clock_gettime");
char *flatql_realpath(const char *path, char *resolved) __asm__("realpath");
void flatql_free(void *p) __asm__("free");
char *flatql_strerror(int errnum) __asm__("strerror");
int flatql_fcntl(int fd, int cmd, ...) __asm__("fcntl");
int flatql_closedir(void *dir) __asm__("closedir");
]]

local LINUX = [[
typedef struct {
  uint64_t d_ino; int64_t d_off; uint16_t d_reclen; uint8_t d_type; char d_name[256];
} flatql_dirent;
typedef struct {
  short l_type; short l_whence; int64_t l_start; int64_t l_len; int32_t l_pid;
  uint8_t flatql_pad[32];
} flatql_flock;
void *flatql_opendir(const char *path) __asm__("opendir");
flatql_dirent *flatql_readdir(void *dir) __asm__("readdir");
int flatql_mkdir(const char *path, uint32_t mode) __asm__("mkdir");
]]

local LINUX_X64_STAT = [[
typedef struct {
  uint64_t st_dev; uint64_t st_ino; uint64_t st_nlink;
  uint32_t st_mode; uint32_t st_uid; uint32_t st_gid; int32_t pad0;
  uint64_t st_rdev; int64_t st_size; int64_t st_blksize; int64_t st_blocks;
  flatql_timespec st_atim; flatql_timespec st_mtim; flatql_timespec st_ctim;
  int64_t unused[3]; uint8_t flatql_pad[64];
} flatql_stat_t;
]]

local LINUX_ARM64_STAT = [[
typedef struct {
  uint64_t st_dev; uint64_t st_ino; uint32_t st_mode; uint32_t st_nlink;
  uint32_t st_uid; uint32_t st_gid; uint64_t st_rdev; uint64_t pad1;
  int64_t st_size; int32_t st_blksize; int32_t pad2; int64_t st_blocks;
  flatql_timespec st_atim; flatql_timespec st_mtim; flatql_timespec st_ctim;
  uint32_t unused[2]; uint8_t flatql_pad[64];
} flatql_stat_t;
]]

-- macOS: 64-bit inodes; on x64 the functions carry the $INODE64 suffix.
local MACOS = [[
typedef struct {
  uint64_t d_ino; uint64_t d_seekoff; uint16_t d_reclen; uint16_t d_namlen; uint8_t d_type;
  char d_name[1024];
} flatql_dirent;
typedef struct {
  int64_t l_start; int64_t l_len; int32_t l_pid; short l_type; short l_whence;
  uint8_t flatql_pad[32];
} flatql_flock;
typedef struct {
  int32_t st_dev; uint16_t st_mode; uint16_t st_nlink; uint64_t st_ino;
  uint32_t st_uid; uint32_t st_gid; int32_t st_rdev;
  flatql_timespec st_atim; flatql_timespec st_mtim; flatql_timespec st_ctim;
  flatql_timespec st_birthtim; int64_t st_size; int64_t st_blocks; int32_t st_blksize;
  uint32_t st_flags; uint32_t st_gen; int32_t st_lspare; int64_t st_qspare[2];
  uint8_t flatql_pad[64];
} flatql_stat_t;
int flatql_mkdir(const char *path, uint16_t mode) __asm__("mkdir");
]]

local function declare()
  ffi = require("ffi")
  C = ffi.C
  local os_, arch = ffi.os, ffi.arch
  if (os_ ~= "Linux" and os_ ~= "OSX") or (arch ~= "x64" and arch ~= "arm64") then
    return false, ("no FFI declarations for %s %s"):format(os_, arch)
  end
  if pcall(ffi.typeof, "flatql_stat_t") then
    return true -- declared by an earlier load of this module
  end
  local decl = DECL
  if os_ == "Linux" then
    decl = decl .. LINUX .. (arch == "x64" and LINUX_X64_STAT or LINUX_ARM64_STAT)
    decl = decl .. 'int flatql_stat(const char *path, flatql_stat_t *buf) __asm__("stat");\n'
    decl = decl
      .. "int flatql_xstat(int ver, const char *path, flatql_stat_t *buf)"
      .. ' __asm__("__xstat");\n'
  else
    local suffix = arch == "x64" and "$INODE64" or ""
    decl = decl .. MACOS
    decl = decl .. ('void *flatql_opendir(const char *path) __asm__("opendir%s");\n'):format(suffix)
    decl = decl
      .. ('flatql_dirent *flatql_readdir(void *dir) __asm__("readdir%s");\n'):format(suffix)
    decl = decl
      .. ('int flatql_stat(const char *path, flatql_stat_t *buf) __asm__("stat%s");\n'):format(
        suffix
      )
  end
  local ok, err = pcall(ffi.cdef, decl)
  if not ok then
    return false, "ffi.cdef: " .. tostring(err)
  end
  return true
end

function M.available()
  local ok, jit_ffi = pcall(require, "ffi")
  if not ok or not jit_ffi then
    return false, "not LuaJIT"
  end
  if jit_ffi.os == "Windows" then
    return false, "Windows (ffi_windows)"
  end
  local dok, derr = declare()
  if not dok then
    return false, derr
  end
  local linux = ffi.os == "Linux"
  P = {
    O_RDONLY = 0,
    O_RDWR = 2,
    O_CREAT = linux and 0x40 or 0x200,
    O_EXCL = linux and 0x80 or 0x800,
    F_SETLK = linux and 6 or 8,
    F_RDLCK = linux and 0 or 1,
    F_WRLCK = linux and 1 or 3,
    F_UNLCK = 2,
    EAGAIN = linux and 11 or 35,
    EACCES = 13,
    EINTR = 4,
    EEXIST = 17,
  }
  -- glibc before 2.33 exports __xstat only (version 1 on x64, 0 on arm64).
  if linux and not pcall(function()
    return C.flatql_stat
  end) then
    local ver = ffi.arch == "x64" and 1 or 0
    P.stat = function(path, buf)
      return C.flatql_xstat(ver, path, buf)
    end
  else
    P.stat = function(path, buf)
      return C.flatql_stat(path, buf)
    end
  end
  return true
end

local function failure(what)
  local e = ffi.errno()
  local msg = ffi.string(C.flatql_strerror(e))
  return nil, what .. ": " .. msg, stdlib.kind(e)
end

local function stat_raw(path)
  local buf = ffi.new("flatql_stat_t")
  if P.stat(path, buf) ~= 0 then
    return nil
  end
  return buf
end

function M.exists(path)
  local st = stat_raw(path)
  if not st then
    return nil
  end
  -- The file type is bits 12-15 of st_mode: 4 is a directory (S_IFDIR, 0040000).
  return math.floor(tonumber(st.st_mode) / 4096) % 16 == 4 and "directory" or "file"
end

---{ size, mtime (seconds), mtime_nsec, inode (text: 64 bits) }.
function M.stat(path)
  local st = stat_raw(path)
  if not st then
    return failure(path)
  end
  return {
    size = tonumber(st.st_size),
    mtime = tonumber(st.st_mtim.tv_sec),
    mtime_nsec = tonumber(st.st_mtim.tv_nsec),
    inode = (tostring(st.st_ino):gsub("U?LL$", "")),
  }
end

function M.listdir(path)
  local dir = C.flatql_opendir(path)
  if dir == nil then
    return failure(path)
  end
  local names = {}
  while true do
    local ent = C.flatql_readdir(dir)
    if ent == nil then
      break
    end
    local name = ffi.string(ent.d_name)
    if name ~= "." and name ~= ".." then
      names[#names + 1] = name
    end
  end
  C.flatql_closedir(dir)
  table.sort(names)
  return names
end

function M.mkdir(path)
  if C.flatql_mkdir(path, 511) ~= 0 then -- 0777, less the umask
    return failure(path)
  end
  return true
end

function M.rmdir(path)
  if C.flatql_rmdir(path) ~= 0 then
    return failure(path)
  end
  return true
end

---rename(2) replaces the target atomically.
function M.replace(tmp, target)
  return M.rename(tmp, target)
end

---fsync a file or a directory (after a rename, its entry).
function M.sync(path)
  local fd = C.flatql_open(path, P.O_RDONLY)
  if fd < 0 then
    return failure(path)
  end
  local rc = C.flatql_fsync(fd)
  local r1, r2, r3
  if rc ~= 0 then
    r1, r2, r3 = failure(path)
  end
  C.flatql_close(fd)
  if rc ~= 0 then
    return r1, r2, r3
  end
  return true
end

---Whether a standard stream ("stdin", "stdout") is a terminal.
function M.isatty(stream)
  return C.flatql_isatty(stream == "stdin" and 0 or 1) == 1
end

---The time in milliseconds since 1970 (CLOCK_REALTIME, 0 on Linux and macOS).
function M.clock()
  local ts = ffi.new("flatql_timespec")
  C.flatql_clock_gettime(0, ts)
  return tonumber(ts.tv_sec) * 1000 + math.floor(tonumber(ts.tv_nsec) / 1000000)
end

function M.sleep(ms)
  local ts = ffi.new("flatql_timespec")
  ts.tv_sec = math.floor(ms / 1000)
  ts.tv_nsec = (ms % 1000) * 1000000
  while C.flatql_nanosleep(ts, ts) ~= 0 and ffi.errno() == P.EINTR do -- luacheck: ignore 542
  end
end

---The absolute path with symbolic links resolved (realpath); for a path that does not
---exist yet, its directory's real path and its name, else the current directory's.
function M.abspath(path)
  local function real(p)
    local r = C.flatql_realpath(p, nil)
    if r == nil then
      return nil
    end
    local s = ffi.string(r)
    C.flatql_free(r)
    return s
  end
  local r = real(path)
  if r then
    return r
  end
  local dir, base = path:match("^(.*)/([^/]+)$")
  if not dir then
    dir, base = ".", path
  end
  local rd = real(dir == "" and "/" or dir)
  if rd then
    return (rd:gsub("/$", "") .. "/" .. base)
  elseif path:sub(1, 1) == "/" then
    return path
  end
  local cwd = real(".")
  if not cwd then
    return failure(path)
  end
  return (cwd:gsub("/$", "") .. "/" .. path:gsub("^%./", ""))
end

local made = 0 -- (temporary files, for their names)

---A new temporary file, readable by the user only and removed from its directory at once: nothing
---is left of it when it is closed, however the process ends.
function M.tempfile()
  local why
  for _, dir in ipairs(stdlib.temp_dirs({ "TMPDIR" }, "/tmp")) do
    for _ = 1, 100 do
      made = made + 1
      local tag = tostring({}):gsub("^.*0x", "")
      local path = ("%s/flatql-%s-%d-%d"):format(dir, tag, os.time(), made)
      local fd = C.flatql_open(path, P.O_RDWR + P.O_CREAT + P.O_EXCL, ffi.cast("int", 384)) -- 0600
      if fd >= 0 then
        C.flatql_close(fd)
        local f, err = io.open(path, "r+b")
        os.remove(path)
        if f then
          return stdlib.temporary(f)
        end
        why = err
        break
      end
      local again = ffi.errno() == P.EEXIST
      why = select(2, failure(path))
      if not again then
        break
      end
    end
  end
  return nil, why
end

local locks = lockfile.new({
  open = function(path)
    local fd = C.flatql_open(path, P.O_RDWR + P.O_CREAT, ffi.cast("int", 420)) -- 0644
    if fd < 0 then
      local _, err = failure(path)
      return nil, err
    end
    return fd
  end,
  lock = function(fd, exclusive, start, len)
    local fl = ffi.new("flatql_flock")
    fl.l_type = exclusive and P.F_WRLCK or P.F_RDLCK
    fl.l_whence = 0
    fl.l_start = start
    fl.l_len = len
    if C.flatql_fcntl(fd, P.F_SETLK, fl) == 0 then
      return true
    end
    local e = ffi.errno()
    if e == P.EAGAIN or e == P.EACCES then
      return false
    end
    return nil, ffi.string(C.flatql_strerror(e))
  end,
  unlock = function(fd, start, len)
    local fl = ffi.new("flatql_flock")
    fl.l_type = P.F_UNLCK
    fl.l_whence = 0
    fl.l_start = start
    fl.l_len = len
    C.flatql_fcntl(fd, P.F_SETLK, fl)
  end,
})

function M.lock(path, mode)
  local key = M.abspath(path)
  return locks.lock(key, path, mode)
end

function M.unlock(path)
  return locks.unlock(M.abspath(path))
end

---EXCLUSIVE back to the level held before (lockfile.lua downgrade).
function M.downgrade(path, mode)
  return locks.downgrade(M.abspath(path), mode)
end

M._locks = locks

function M.capabilities()
  return {
    listdir = true,
    mkdir = true,
    rmdir = true,
    atomic_replace = true,
    sync = true,
    stat = true,
    lock = true,
    abspath = true,
  }
end

return M
