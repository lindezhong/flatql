-- A workbook as a database (codec/xlsx/): its sheets are the tables. A database of a unit that is
-- one has info.book = { path, ext, file } in Dbs.dirs, and no files of its own; its stores share
-- the workbook's text and stamp, kept here once for the unit:
--
--   dbs.books[path] = { file, ext, source (the bytes; nil: no such file), stamp, book (parsed) }
local M = {}

local E = require("flatql.error")

---A database's place in Dbs.dirs when it is a workbook.
---@param name string
---@param dir string the directory the workbook is in
---@param path string
---@param ext string
---@param origin string?
---@return table info
function M.info(name, dir, path, ext, origin)
  return {
    name = name,
    path = dir,
    files = {},
    origin = origin,
    book = { path = path, ext = ext:lower(), file = path:match("([^/\\]+)$") },
  }
end

---The workbook of a database, read when it is first asked for.
---@param dbs table the unit
---@param info table
---@param stamp fun(fs: table, path: string): any what tells a file's change (databases.lua)
---@return table entry
function M.entry(dbs, info, stamp)
  local at = info.book
  local entry = dbs.books[at.path]
  if entry then
    return entry
  end
  entry = { file = at.path, ext = at.ext, stamp = stamp(dbs.fs, at.path) }
  if dbs.fs.exists(at.path) == "file" then
    local text, err = dbs.fs.read(at.path)
    if not text then
      E.raise("IOERR", "%s", tostring(err))
    end
    entry.source = text
    entry.book = require("flatql.codec.xlsx.book").open(text, at.path)
  end
  dbs.books[at.path] = entry
  return entry
end

---The sheet of a table: as an entry of a directory's files, and the workbook it is in.
---@param entry table
---@param info table
---@param name string
---@return table? file { name, path, ext, file, sheet, entry }
function M.sheet(entry, info, name)
  local sheet = entry.book and entry.book.by_name[name:lower()]
  if not sheet then
    return nil
  end
  local at = info.book
  return {
    name = sheet.name,
    path = at.path,
    ext = at.ext,
    file = at.file,
    sheet = sheet,
    entry = entry,
  }
end

---The names of the sheets that are tables, in the workbook's order.
---@param entry table
---@return string[]
function M.names(entry)
  local out = {}
  for _, sheet in ipairs(entry.book and entry.book.sheets or {}) do
    if entry.book:check(sheet) then
      out[#out + 1] = sheet.name
    end
  end
  return out
end

---The notes a sheet's header cells are to have, for the commit's M.text.
---@param entry table
---@param sheet table
---@param notes table<string, string|false> by column
function M.note(entry, sheet, notes)
  entry.noted = entry.noted or {}
  table.insert(entry.noted, { sheet = sheet, notes = notes })
end

---The workbook's bytes with what a transaction changed: stores, those of its sheets it wrote.
---@param entry table
---@param stores table[]
---@return string
function M.text(entry, stores)
  local noted = entry.noted
  entry.noted = nil
  local docs = {}
  for i, st in ipairs(stores) do
    docs[i] = st.doc
  end
  table.sort(docs, function(a, b)
    return a.sheet.part < b.sheet.part
  end)
  entry.docs = docs
  return entry.book:write(docs, noted)
end

---The bytes M.text gave are in the file: all its tables stand for it now.
---@param entry table
---@param text string
---@param stamp any
---@param stores table<string, table> the unit's
---@return boolean dropped a table whose sheet names cells that moved is to be read again
function M.committed(entry, text, stamp, stores)
  entry.source, entry.stamp = text, stamp
  entry.book:written(text, entry.docs)
  entry.docs = nil
  local dropped = false
  for key, st in pairs(stores) do
    if st.book == entry then
      st.source, st.stamp, st.new, st.altered = text, stamp, nil, nil
      if st.load_opts.sheet.moved then
        stores[key], dropped = nil, true
      end
    end
  end
  for _, sheet in ipairs(entry.book.sheets) do
    if sheet.moved then
      sheet.moved, sheet.read = nil, nil
    end
  end
  return dropped
end

return M
