-- ZIP archives (APPNOTE.TXT), what a workbook is (codec/xlsx/): the entries of the central
-- directory, an entry's bytes, and the archive written again with some of them changed. An
-- entry that did not change keeps its compressed bytes, its place and its date.
--
--   archive { bytes, entries = { entry... }, by_name = { [lowercased name] = entry }, comment }
--   entry   { name, method (0 stored, 8 deflated), crc, csize, size, time, attrs, at }
--           at: where its data begins in the archive's bytes
local M = {}

local deflate = require("flatql.codec.deflate")

local byte, char, sub = string.byte, string.char, string.sub
local floor = math.floor
local concat = table.concat

local function u16(s, i)
  local a, b = byte(s, i, i + 1)
  return a + b * 256
end

local function u32(s, i)
  local a, b, c, d = byte(s, i, i + 3)
  return a + b * 256 + c * 65536 + d * 16777216
end

local function p16(v)
  return char(v % 256, floor(v / 256) % 256)
end

local function p32(v)
  return p16(v % 65536) .. p16(floor(v / 65536))
end

---Whether bytes begin as a ZIP archive does.
---@param s string
---@return boolean
function M.is(s)
  local h = sub(s, 1, 4)
  return h == "PK\3\4" or h == "PK\5\6"
end

-- Where the end of central directory record is: the last one whose comment ends the file.
local function ending(s)
  local least = math.max(1, #s - 21 - 65535)
  for i = #s - 21, least, -1 do
    if byte(s, i) == 0x50 and sub(s, i, i + 3) == "PK\5\6" and i + 21 + u16(s, i + 20) <= #s then
      return i
    end
  end
end

---The entries of an archive; nil and why when it is none, or damaged.
---@param s string
---@return table? archive, string? err
function M.read(s)
  local e = #s >= 22 and ending(s)
  if not e then
    return nil, "not a ZIP archive, or cut short"
  end
  local count, size, start = u16(s, e + 10), u32(s, e + 12), u32(s, e + 16)
  if count == 65535 or size == 4294967295 or start == 4294967295 then
    return nil, "a ZIP64 archive"
  elseif u16(s, e + 4) ~= 0 then
    return nil, "a part of a split archive"
  end
  -- Bytes put before the archive; ZIP64 records may be between the directory and its end, as
  -- programs that write as they go have them, whatever the sizes.
  local shift = 0
  if count > 0 and sub(s, start + 1, start + 4) ~= "PK\1\2" then
    shift = e - 1 - size - start
  end
  local out =
    { bytes = s, entries = {}, by_name = {}, comment = sub(s, e + 22, e + 21 + u16(s, e + 20)) }
  local i = start + shift + 1
  if shift < 0 or i < 1 then
    return nil, "its directory is damaged"
  end
  for _ = 1, count do
    if i + 45 > e or sub(s, i, i + 3) ~= "PK\1\2" then
      return nil, "its directory is damaged"
    end
    local flags, nlen = u16(s, i + 8), u16(s, i + 28)
    local entry = {
      name = sub(s, i + 46, i + 45 + nlen),
      method = u16(s, i + 10),
      time = sub(s, i + 12, i + 15),
      crc = u32(s, i + 16),
      csize = u32(s, i + 20),
      size = u32(s, i + 24),
      attrs = sub(s, i + 36, i + 41),
      utf8 = floor(flags / 2048) % 2 == 1,
    }
    local at = u32(s, i + 42) + shift + 1
    if flags % 2 == 1 then
      return nil, "an encrypted archive"
    elseif entry.csize == 4294967295 or entry.size == 4294967295 then
      return nil, "a ZIP64 archive"
    elseif at + 29 > #s or sub(s, at, at + 3) ~= "PK\3\4" then
      return nil, ("%s is not where the directory says"):format(entry.name)
    end
    entry.at = at + 30 + u16(s, at + 26) + u16(s, at + 28)
    if entry.at + entry.csize - 1 > #s then
      return nil, ("%s is cut short"):format(entry.name)
    end
    local key = entry.name:lower()
    if out.by_name[key] then
      return nil, ("%s is there twice"):format(entry.name)
    end
    out.by_name[key] = entry
    out.entries[#out.entries + 1] = entry
    i = i + 46 + nlen + u16(s, i + 30) + u16(s, i + 32)
  end
  return out
end

---The bytes of an entry, by its name (ASCII case aside); nil when there is none, and why when it
---is damaged.
---@param archive table
---@param name string
---@return string? data, string? err
function M.data(archive, name)
  local entry = archive.by_name[name:lower()]
  if not entry then
    return nil
  end
  local data, err
  if entry.method == 0 then
    data = sub(archive.bytes, entry.at, entry.at + entry.csize - 1)
  elseif entry.method == 8 then
    data, err = deflate.inflate(archive.bytes, entry.at, entry.size)
  else
    err = ("compressed by method %d, not DEFLATE"):format(entry.method)
  end
  if data and (#data ~= entry.size or deflate.crc32(data) ~= entry.crc) then
    data, err = nil, "its checksum does not fit"
  end
  if not data then
    return nil, ("%s: %s"):format(entry.name, err)
  end
  return data
end

-- 1980-01-01 00:00, as Excel writes it: an archive's bytes do not depend on when it is written.
local EPOCH = "\0\0\33\0"

---An archive's bytes with some entries changed: changes[name] is an entry's new bytes, or false
---to leave it out; names it has none of are added, in the order of added.
---@param archive table? nil: a new one
---@param changes table<string, string|false>
---@param added string[]? the names of the new ones, in order
---@return string
function M.write(archive, changes, added)
  local by_key = {}
  for name, data in pairs(changes) do
    by_key[name:lower()] = data
  end
  local out, dir, at, count = {}, {}, 0, 0
  local function add(entry, data)
    local head = concat({
      p16(20),
      p16(entry.utf8 and 2048 or 0),
      p16(entry.method),
      entry.time,
      p32(entry.crc),
      p32(entry.csize),
      p32(entry.size),
      p16(#entry.name),
      p16(0),
    })
    out[#out + 1] = "PK\3\4" .. head .. entry.name
    out[#out + 1] = data
    dir[#dir + 1] = concat({ "PK\1\2", p16(20), head, p32(0), entry.attrs, p32(at), entry.name })
    at = at + 30 + #entry.name + #data
    count = count + 1
  end
  local function fresh(name, data, old)
    local packed, method = deflate.deflate(data), 8
    if #packed >= #data then
      packed, method = data, 0
    end
    add({
      name = name,
      method = method,
      crc = deflate.crc32(data),
      csize = #packed,
      size = #data,
      time = old and old.time or EPOCH,
      attrs = old and old.attrs or "\0\0\0\0\0\0",
      utf8 = old and old.utf8 or name:find("[\128-\255]") ~= nil,
    }, packed)
  end
  for _, entry in ipairs(archive and archive.entries or {}) do
    local new = by_key[entry.name:lower()]
    if new == nil then
      ---@cast archive -nil
      add(entry, sub(archive.bytes, entry.at, entry.at + entry.csize - 1))
    elseif new then
      fresh(entry.name, new, entry)
    end
  end
  for _, name in ipairs(added or {}) do
    if by_key[name:lower()] and not (archive and archive.by_name[name:lower()]) then
      fresh(name, by_key[name:lower()])
    end
  end
  local comment = archive and archive.comment or ""
  local directory = concat(dir)
  out[#out + 1] = directory
  out[#out + 1] = concat({
    "PK\5\6\0\0\0\0",
    p16(count),
    p16(count),
    p32(#directory),
    p32(at),
    p16(#comment),
    comment,
  })
  return concat(out)
end

return M
