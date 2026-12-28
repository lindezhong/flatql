-- The FFI fs backend on Windows (ARCHITECTURE.md#fs-backends, design 12.2): Win32 through
-- LuaJIT's ffi (kernel32), x64 and arm64. Paths are UTF-8 for flatql and UTF-16 for
-- Windows; every declaration is under a flatql_ name redirected to the Win32 symbol, so
-- other code declaring them never clashes. A failure another program can cause (a file
-- held open by an editor or an antivirus) is retried as SQLite does (os_win.c
-- winRetryIoerr: up to 10 times, waiting 25 ms more each time). A directory created with
-- a name starting with "." gets the hidden attribute.
local M = {}

local lockfile = require("flatql.fs.lockfile")
local stdlib = require("flatql.fs.stdlib")

M.name = "ffi"
M.windows = true

local ffi, C

local DECL = [[
typedef struct { uint32_t low; uint32_t high; } flatql_filetime;
typedef struct {
  uint32_t attributes; flatql_filetime created; flatql_filetime accessed;
  flatql_filetime written; uint32_t size_high; uint32_t size_low; uint32_t reserved0;
  uint32_t reserved1; uint16_t name[260]; uint16_t alternate[14]; uint8_t flatql_pad[64];
} flatql_find_data;
typedef struct {
  uint32_t attributes; flatql_filetime created; flatql_filetime accessed;
  flatql_filetime written; uint32_t volume; uint32_t size_high; uint32_t size_low;
  uint32_t links; uint32_t index_high; uint32_t index_low; uint8_t flatql_pad[32];
} flatql_file_info;
typedef struct {
  uintptr_t internal; uintptr_t internal_high; uint32_t offset; uint32_t offset_high;
  void *event;
} flatql_overlapped;
void *flatql_CreateFileW(const uint16_t *name, uint32_t access, uint32_t share, void *sa,
  uint32_t creation, uint32_t flags, void *template) __asm__("CreateFileW");
int flatql_CloseHandle(void *h) __asm__("CloseHandle");
int flatql_ReadFile(void *h, void *buf, uint32_t n, uint32_t *got, void *ov) __asm__("ReadFile");
int flatql_WriteFile(void *h, const void *buf, uint32_t n, uint32_t *put, void *ov)
  __asm__("WriteFile");
int flatql_GetFileSizeEx(void *h, int64_t *size) __asm__("GetFileSizeEx");
int flatql_DeleteFileW(const uint16_t *name) __asm__("DeleteFileW");
int flatql_MoveFileExW(const uint16_t *from, const uint16_t *to, uint32_t flags)
  __asm__("MoveFileExW");
uint32_t flatql_GetFileAttributesW(const uint16_t *name) __asm__("GetFileAttributesW");
int flatql_SetFileAttributesW(const uint16_t *name, uint32_t attrs) __asm__("SetFileAttributesW");
int flatql_CreateDirectoryW(const uint16_t *name, void *sa) __asm__("CreateDirectoryW");
int flatql_RemoveDirectoryW(const uint16_t *name) __asm__("RemoveDirectoryW");
void *flatql_FindFirstFileW(const uint16_t *pattern, flatql_find_data *data)
  __asm__("FindFirstFileW");
int flatql_FindNextFileW(void *h, flatql_find_data *data) __asm__("FindNextFileW");
int flatql_FindClose(void *h) __asm__("FindClose");
int flatql_FlushFileBuffers(void *h) __asm__("FlushFileBuffers");
uint32_t flatql_GetLastError(void) __asm__("GetLastError");
void flatql_Sleep(uint32_t ms) __asm__("Sleep");
void flatql_GetSystemTimeAsFileTime(flatql_filetime *t) __asm__("GetSystemTimeAsFileTime");
void *flatql_GetStdHandle(uint32_t which) __asm__("GetStdHandle");
int flatql_GetConsoleMode(void *h, uint32_t *mode) __asm__("GetConsoleMode");
int flatql_LockFileEx(void *h, uint32_t flags, uint32_t reserved, uint32_t low, uint32_t high,
  flatql_overlapped *ov) __asm__("LockFileEx");
int flatql_UnlockFileEx(void *h, uint32_t reserved, uint32_t low, uint32_t high,
  flatql_overlapped *ov) __asm__("UnlockFileEx");
int flatql_GetFileInformationByHandle(void *h, flatql_file_info *info)
  __asm__("GetFileInformationByHandle");
uint32_t flatql_GetTempPathW(uint32_t n, uint16_t *buf) __asm__("GetTempPathW");
uint32_t flatql_GetFullPathNameW(const uint16_t *name, uint32_t n, uint16_t *buf,
  uint16_t **file) __asm__("GetFullPathNameW");
int flatql_MultiByteToWideChar(uint32_t cp, uint32_t flags, const char *s, int n, uint16_t *w,
  int wn) __asm__("MultiByteToWideChar");
int flatql_WideCharToMultiByte(uint32_t cp, uint32_t flags, const uint16_t *w, int wn, char *s,
  int n, const char *def, int *used) __asm__("WideCharToMultiByte");
]]

local CP_UTF8, MB_ERR_INVALID_CHARS = 65001, 8
local GENERIC_READ, GENERIC_WRITE = 0x80000000, 0x40000000
local SHARE_ALL = 7 -- FILE_SHARE_READ | WRITE | DELETE
local CREATE_NEW, CREATE_ALWAYS, OPEN_EXISTING, OPEN_ALWAYS = 1, 2, 3, 4
local FILE_ATTRIBUTE_HIDDEN, FILE_ATTRIBUTE_DIRECTORY, FILE_ATTRIBUTE_NORMAL = 2, 16, 128
local FILE_FLAG_BACKUP_SEMANTICS = 0x02000000
local FILE_ATTRIBUTE_TEMPORARY, FILE_FLAG_DELETE_ON_CLOSE = 0x100, 0x04000000
local MOVEFILE_REPLACE_EXISTING, MOVEFILE_WRITE_THROUGH = 1, 8
local LOCKFILE_FAIL_IMMEDIATELY, LOCKFILE_EXCLUSIVE_LOCK = 1, 2
local INVALID_FILE_ATTRIBUTES = 0xFFFFFFFF

-- Errors another program can cause, worth a retry (os_win.c winRetryIoerr).
local RETRY = {
  [5] = true, -- ERROR_ACCESS_DENIED
  [32] = true, -- ERROR_SHARING_VIOLATION
  [33] = true, -- ERROR_LOCK_VIOLATION
  [55] = true, -- ERROR_DEV_NOT_EXIST
  [64] = true, -- ERROR_NETNAME_DELETED
  [121] = true, -- ERROR_SEM_TIMEOUT
  [1231] = true, -- ERROR_NETWORK_UNREACHABLE
}
local KIND = {
  [2] = "notfound", -- ERROR_FILE_NOT_FOUND
  [3] = "notfound", -- ERROR_PATH_NOT_FOUND
  [5] = "denied",
  [32] = "denied",
  [80] = "exists", -- ERROR_FILE_EXISTS
  [183] = "exists", -- ERROR_ALREADY_EXISTS
  [145] = "io", -- ERROR_DIR_NOT_EMPTY
}

function M.available()
  local ok, jit_ffi = pcall(require, "ffi")
  if not ok or not jit_ffi then
    return false, "not LuaJIT"
  end
  if jit_ffi.os ~= "Windows" then
    return false, "not Windows (ffi_posix)"
  end
  if jit_ffi.arch ~= "x64" and jit_ffi.arch ~= "arm64" then
    return false, "no FFI declarations for Windows " .. jit_ffi.arch
  end
  ffi = jit_ffi
  C = ffi.C
  if not pcall(ffi.typeof, "flatql_find_data") then
    local dok, err = pcall(ffi.cdef, DECL)
    if not dok then
      return false, "ffi.cdef: " .. tostring(err)
    end
  end
  return true
end

local INVALID_HANDLE = nil

local function invalid(h)
  INVALID_HANDLE = INVALID_HANDLE or ffi.cast("void *", -1)
  return h == INVALID_HANDLE or h == nil
end

---UTF-8 to a NUL-terminated UTF-16 buffer (nil for invalid UTF-8).
local function wide(s)
  local n = C.flatql_MultiByteToWideChar(CP_UTF8, MB_ERR_INVALID_CHARS, s, #s, nil, 0)
  if n == 0 and #s > 0 then
    return nil
  end
  local w = ffi.new("uint16_t[?]", n + 1)
  if n > 0 then
    C.flatql_MultiByteToWideChar(CP_UTF8, MB_ERR_INVALID_CHARS, s, #s, w, n)
  end
  w[n] = 0
  return w
end
M._wide = wide

---A NUL-terminated UTF-16 buffer to UTF-8.
local function narrow(w)
  local n = C.flatql_WideCharToMultiByte(CP_UTF8, 0, w, -1, nil, 0, nil, nil)
  if n <= 1 then
    return ""
  end
  local s = ffi.new("char[?]", n)
  C.flatql_WideCharToMultiByte(CP_UTF8, 0, w, -1, s, n, nil, nil)
  return ffi.string(s, n - 1)
end
M._narrow = narrow

local function failure(what, code)
  code = code or C.flatql_GetLastError()
  return nil, ("%s: Windows error %d"):format(what, code), KIND[code] or "io"
end

-- Call f until it succeeds or fails with an error not worth a retry: true, or false and
-- the error code.
local function attempt(f)
  local n = 0
  while true do
    if f() then
      return true
    end
    local code = C.flatql_GetLastError()
    if not RETRY[code] or n >= 10 then
      return false, code
    end
    n = n + 1
    C.flatql_Sleep(25 * n)
  end
end

local function path_w(path)
  local w = wide(path)
  if not w then
    return nil, path .. ": not valid UTF-8", "io"
  end
  return w
end

local function open(path, access, share, creation, flags)
  local w, err, kind = path_w(path)
  if not w then
    return nil, err, kind
  end
  local h
  local ok, code = attempt(function()
    h = C.flatql_CreateFileW(w, access, share, nil, creation, flags, nil)
    return not invalid(h)
  end)
  if not ok then
    return failure(path, code)
  end
  return h
end

function M.read(path)
  local h, err, kind = open(path, GENERIC_READ, SHARE_ALL, OPEN_EXISTING, FILE_ATTRIBUTE_NORMAL)
  if not h then
    return nil, err, kind
  end
  local size = ffi.new("int64_t[1]")
  if C.flatql_GetFileSizeEx(h, size) == 0 then
    local r1, r2, r3 = failure(path)
    C.flatql_CloseHandle(h)
    return r1, r2, r3
  end
  local total = tonumber(size[0])
  local buf = ffi.new("uint8_t[?]", total > 0 and total or 1)
  local got = ffi.new("uint32_t[1]")
  local done = 0
  while done < total do
    local chunk = math.min(total - done, 0x40000000)
    if C.flatql_ReadFile(h, buf + done, chunk, got, nil) == 0 then
      local r1, r2, r3 = failure(path)
      C.flatql_CloseHandle(h)
      return r1, r2, r3
    end
    if got[0] == 0 then
      break
    end
    done = done + got[0]
  end
  C.flatql_CloseHandle(h)
  return ffi.string(buf, done)
end

-- A handle as a temporary file (stdlib.temporary): read and written at an offset.
local function temporary(h, path)
  h = ffi.gc(h, C.flatql_CloseHandle)
  local size, done = 0, ffi.new("uint32_t[1]")
  local function at(from)
    local ov = ffi.new("flatql_overlapped")
    ov.offset, ov.offset_high = from % 2 ^ 32, math.floor(from / 2 ^ 32)
    return ov
  end
  return {
    append = function(s)
      if C.flatql_WriteFile(h, s, #s, done, at(size)) == 0 or done[0] ~= #s then
        return failure(path)
      end
      size = size + #s
      return true
    end,
    read = function(from, n)
      local buf = ffi.new("uint8_t[?]", n)
      if C.flatql_ReadFile(h, buf, n, done, at(from)) == 0 then
        return failure(path)
      end
      return ffi.string(buf, done[0])
    end,
    close = function()
      return C.flatql_CloseHandle(ffi.gc(h, nil)) ~= 0
    end,
  }
end

local made = 0 -- (temporary files, for their names)

---A new temporary file, which Windows deletes when it is closed, also at the process's end.
function M.tempfile()
  local n = C.flatql_GetTempPathW(0, nil)
  local w = ffi.new("uint16_t[?]", n + 1)
  C.flatql_GetTempPathW(n + 1, w)
  local why
  for _, dir in ipairs(stdlib.temp_dirs({ "TMP", "TEMP" }, narrow(w))) do
    for _ = 1, 100 do
      made = made + 1
      local tag = tostring({}):gsub("^.*0x", "")
      local path = ("%s\\flatql-%s-%d-%d"):format(dir:gsub("[\\/]$", ""), tag, os.time(), made)
      local flags = FILE_ATTRIBUTE_TEMPORARY + FILE_FLAG_DELETE_ON_CLOSE
      local h, err, kind = open(path, GENERIC_READ + GENERIC_WRITE, 0, CREATE_NEW, flags)
      if h then
        return temporary(h, path)
      end
      why = err
      if kind ~= "exists" then
        break
      end
    end
  end
  return nil, why
end

function M.write(path, data)
  local h, err, kind = open(path, GENERIC_WRITE, 1, CREATE_ALWAYS, FILE_ATTRIBUTE_NORMAL)
  if not h then
    return nil, err, kind
  end
  local put = ffi.new("uint32_t[1]")
  local done, total = 0, #data
  while done < total do
    local chunk = math.min(total - done, 0x40000000)
    if C.flatql_WriteFile(h, ffi.cast("const char *", data) + done, chunk, put, nil) == 0 then
      local r1, r2, r3 = failure(path)
      C.flatql_CloseHandle(h)
      return r1, r2, r3
    end
    done = done + put[0]
  end
  if C.flatql_CloseHandle(h) == 0 then
    return failure(path)
  end
  return true
end

local function simple(path, f)
  local w, err, kind = path_w(path)
  if not w then
    return nil, err, kind
  end
  local ok, code = attempt(function()
    return f(w) ~= 0
  end)
  if not ok then
    return failure(path, code)
  end
  return true
end

function M.remove(path)
  return simple(path, C.flatql_DeleteFileW)
end

local function move(from, to, flags)
  local wf, err, kind = path_w(from)
  if not wf then
    return nil, err, kind
  end
  local wt
  wt, err, kind = path_w(to)
  if not wt then
    return nil, err, kind
  end
  local ok, code = attempt(function()
    return C.flatql_MoveFileExW(wf, wt, flags) ~= 0
  end)
  if not ok then
    return failure(from .. " -> " .. to, code)
  end
  return true
end

---Rename; fails when the target exists (use replace).
function M.rename(from, to)
  return move(from, to, MOVEFILE_WRITE_THROUGH)
end

---Replace target by tmp in one step (MoveFileExW with MOVEFILE_REPLACE_EXISTING).
function M.replace(tmp, target)
  return move(tmp, target, MOVEFILE_REPLACE_EXISTING + MOVEFILE_WRITE_THROUGH)
end

function M.exists(path)
  local w = wide(path)
  if not w then
    return nil
  end
  local a = C.flatql_GetFileAttributesW(w)
  if a == INVALID_FILE_ATTRIBUTES then
    return nil
  end
  return math.floor(a / FILE_ATTRIBUTE_DIRECTORY) % 2 == 1 and "directory" or "file"
end

function M.listdir(path)
  local w, err, kind = path_w((path:gsub("[\\/]$", "")) .. "\\*")
  if not w then
    return nil, err, kind
  end
  local data = ffi.new("flatql_find_data")
  local h = C.flatql_FindFirstFileW(w, data)
  if invalid(h) then
    return failure(path)
  end
  local names = {}
  repeat
    local name = narrow(data.name)
    if name ~= "." and name ~= ".." then
      names[#names + 1] = name
    end
  until C.flatql_FindNextFileW(h, data) == 0
  C.flatql_FindClose(h)
  table.sort(names)
  return names
end

function M.mkdir(path)
  local ok, err, kind = simple(path, function(w)
    return C.flatql_CreateDirectoryW(w, nil)
  end)
  if not ok then
    return nil, err, kind
  end
  local base = path:gsub("[\\/]$", ""):match("([^\\/]+)$") or ""
  if base:sub(1, 1) == "." then
    C.flatql_SetFileAttributesW(wide(path), FILE_ATTRIBUTE_HIDDEN)
  end
  return true
end

function M.rmdir(path)
  return simple(path, C.flatql_RemoveDirectoryW)
end

---FlushFileBuffers on a file. A directory needs none (NTFS journals its entries; SQLite
---does not sync directories on Windows either).
function M.sync(path)
  if M.exists(path) == "directory" then
    return true
  end
  local h, err, kind = open(path, GENERIC_WRITE, SHARE_ALL, OPEN_EXISTING, FILE_ATTRIBUTE_NORMAL)
  if not h then
    return nil, err, kind
  end
  local ok = C.flatql_FlushFileBuffers(h) ~= 0
  local r1, r2, r3
  if not ok then
    r1, r2, r3 = failure(path)
  end
  C.flatql_CloseHandle(h)
  if not ok then
    return r1, r2, r3
  end
  return true
end

---The time in milliseconds since 1970 (from 100 ns ticks since 1601).
function M.clock()
  local t = ffi.new("flatql_filetime")
  C.flatql_GetSystemTimeAsFileTime(t)
  return math.floor((t.high * 4294967296 + t.low) / 10000) - 11644473600000
end

function M.sleep(ms)
  C.flatql_Sleep(ms)
end

---Whether a standard stream ("stdin", "stdout") is a console (GetConsoleMode succeeds).
function M.isatty(stream)
  -- STD_INPUT_HANDLE (DWORD)-10, STD_OUTPUT_HANDLE (DWORD)-11
  local h = C.flatql_GetStdHandle(stream == "stdin" and 4294967286 or 4294967285)
  local mode = ffi.new("uint32_t[1]")
  return C.flatql_GetConsoleMode(h, mode) ~= 0
end

---{ size, mtime (seconds since 1970), mtime_nsec, inode (the file index, as text) }.
function M.stat(path)
  local h, err, kind = open(path, 0, SHARE_ALL, OPEN_EXISTING, FILE_FLAG_BACKUP_SEMANTICS)
  if not h then
    return nil, err, kind
  end
  local info = ffi.new("flatql_file_info")
  local ok = C.flatql_GetFileInformationByHandle(h, info) ~= 0
  C.flatql_CloseHandle(h)
  if not ok then
    return failure(path)
  end
  local u64 = ffi.typeof("uint64_t")
  local two32, tick = u64(4294967296), u64(10000000)
  local t = u64(info.written.high) * two32 + info.written.low -- 100 ns since 1601
  local index = u64(info.index_high) * two32 + info.index_low
  return {
    size = info.size_high * 4294967296 + info.size_low,
    mtime = tonumber(t / tick) - 11644473600,
    mtime_nsec = tonumber(t % tick) * 100,
    inode = (tostring(index):gsub("U?LL$", "")),
  }
end

function M.abspath(path)
  local w, err, kind = path_w(path)
  if not w then
    return nil, err, kind
  end
  local n = C.flatql_GetFullPathNameW(w, 0, nil, nil)
  if n == 0 then
    return failure(path)
  end
  local buf = ffi.new("uint16_t[?]", n + 1)
  if C.flatql_GetFullPathNameW(w, n + 1, buf, nil) == 0 then
    return failure(path)
  end
  return narrow(buf)
end

local function overlapped(start)
  local ov = ffi.new("flatql_overlapped")
  ov.offset = start
  return ov
end

local locks = lockfile.new({
  windows = true,
  open = function(path)
    local h, err = open(path, GENERIC_READ + GENERIC_WRITE, SHARE_ALL, OPEN_ALWAYS, 0)
    return h, err
  end,
  lock = function(h, exclusive, start, len)
    local flags = LOCKFILE_FAIL_IMMEDIATELY + (exclusive and LOCKFILE_EXCLUSIVE_LOCK or 0)
    if C.flatql_LockFileEx(h, flags, 0, len, 0, overlapped(start)) ~= 0 then
      return true
    end
    local code = C.flatql_GetLastError()
    if code == 33 or code == 997 then -- ERROR_LOCK_VIOLATION, ERROR_IO_PENDING
      return false
    end
    return nil, ("Windows error %d"):format(code)
  end,
  unlock = function(h, start, len)
    C.flatql_UnlockFileEx(h, 0, len, 0, overlapped(start))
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
