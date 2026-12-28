-- A workbook as a database (codec/xlsx/): its sheets are the tables. A database of a unit that is
-- one has info.book = { path, ext, file } in Dbs.dirs, and no files of its own; its stores share
-- the workbook's text and stamp, kept here once for the unit:
--
--   dbs.books[path] = { file, ext, source (the bytes; nil: no such file), stamp, book (parsed),
--                       view, noted }
--
-- A transaction that makes, drops or renames tables only changes view, the list of the sheets
-- there are to be ({ name, sheet, blank? } each): a new list each time, so that its undo puts the
-- one before back. The commit makes the workbook so (codec/xlsx/package.lua).
local M = {}

local E = require("flatql.error")
local book = require("flatql.codec.xlsx.book")
local pkg = require("flatql.codec.xlsx.package")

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
    entry.book = book.open(text, at.path)
  else
    entry.book = book.new(at.ext, at.path)
  end
  dbs.books[at.path] = entry
  return entry
end

---The sheets there are, as the transaction has them.
---@param entry table
---@return table[]
function M.view(entry)
  if entry.view then
    return entry.view
  end
  local out = {}
  for i, sheet in ipairs(entry.book.sheets) do
    out[i] = { name = sheet.name, sheet = sheet }
  end
  return out
end

---The sheet of a name, a table or not.
---@param entry table
---@param name string
---@return table? slot
function M.slot(entry, name)
  for _, slot in ipairs(M.view(entry)) do
    if slot.name:lower() == name:lower() then
      return slot
    end
  end
  return nil
end

---Whether a sheet has nothing in it, so that a new table may take its place.
---@param entry table
---@param slot table
---@return boolean
function M.blank(entry, slot)
  if slot.sheet.new then
    return slot.blank == true
  end
  local _, _, blank = entry.book:check(slot.sheet)
  return blank == true and next(entry.book:rels(slot.sheet.part)) == nil
end

---The sheet of a table: as an entry of a directory's files, and the workbook it is in.
---@param entry table
---@param info table
---@param name string
---@return table? file { name, path, ext, file, sheet, entry }
function M.sheet(entry, info, name)
  local slot = M.slot(entry, name)
  local sheet = slot and slot.sheet
  if not slot or not sheet or sheet.new then
    return nil
  end
  local at = info.book
  return {
    name = slot.name,
    path = at.path,
    ext = at.ext,
    file = at.file,
    sheet = sheet,
    entry = entry,
  }
end

---The store of a declared table without a sheet: one the transaction made (it is to have one), or
---whose sheet somebody took out of the workbook (it gets one when it is written).
---@param dbs table
---@param info table
---@param def table
---@param fmt table
---@param stamp fun(fs: table, path: string): any
---@return table store
function M.store(dbs, info, def, fmt, stamp)
  local entry = M.entry(dbs, info, stamp)
  local slot = M.slot(entry, def.name)
  local sheet = slot and slot.sheet or book.sheet(def.name)
  local st = require("flatql.storage").empty(fmt, def, {
    file = info.book.path,
    options = def.format_options,
    book = entry.book,
    sheet = sheet,
  })
  st.ext, st.stamp, st.owner, st.book = info.book.ext, entry.stamp, dbs, entry
  st.load_opts =
    { book = entry.book, sheet = sheet, file = info.book.path, name = def.name, def = def }
  return st
end

---A workbook that CREATE DATABASE makes, written at the commit; source: what is in the file, of
---one dropped before in the transaction.
---@param path string
---@param ext string
---@param source string|false?
---@return table entry
function M.made(path, ext, source)
  return { file = path, ext = ext, source = source or nil, book = book.new(ext, path), view = {} }
end

---The names of the sheets that are tables, in the workbook's order.
---@param entry table
---@return string[]
function M.names(entry)
  local out = {}
  for _, slot in ipairs(M.view(entry)) do
    if not slot.sheet.new and entry.book:check(slot.sheet) then
      out[#out + 1] = slot.name
    end
  end
  return out
end

---The sheets that are no tables, but blank ones: their names.
---@param entry table
---@return string[]
function M.strangers(entry)
  local out = {}
  for _, slot in ipairs(M.view(entry)) do
    if not slot.sheet.new then
      local ok, _, blank = entry.book:check(slot.sheet)
      if not (ok or blank) then
        out[#out + 1] = slot.name
      end
    end
  end
  return out
end

-- Another list of sheets; its undo.
local function set(entry, view)
  local was = entry.view
  entry.view = view
  return function()
    entry.view = was
  end
end

---A sheet to be made for a table; a blank one of the name, or the only one, gives way.
---@param entry table
---@param name string
---@return fun() undo
function M.add(entry, name)
  pkg.check_name(name)
  local view, out = M.view(entry), {}
  for _, slot in ipairs(view) do
    local same = slot.name:lower() == name:lower()
    if not (same or #view == 1) or not M.blank(entry, slot) then
      if same then
        E.raise("ERROR", "the workbook %s has a sheet %s already", entry.file, slot.name)
      end
      out[#out + 1] = slot
    end
  end
  out[#out + 1] = { name = name, sheet = book.sheet(name) }
  return set(entry, out)
end

---@param entry table
---@param name string
---@return fun() undo
function M.remove(entry, name)
  local out = {}
  for _, slot in ipairs(M.view(entry)) do
    if slot.name:lower() ~= name:lower() then
      out[#out + 1] = slot
    end
  end
  return set(entry, out)
end

---@param entry table
---@param old string
---@param new string
---@return fun() undo
function M.rename(entry, old, new)
  local out = {}
  for i, slot in ipairs(M.view(entry)) do
    local same = slot.name:lower() == old:lower()
    out[i] = same and { name = new, sheet = slot.sheet } or slot
  end
  return set(entry, out)
end

---Whether a name can be a new sheet's; raises when not.
---@param entry table
---@param name string
---@param but string? the sheet that is to have it
function M.check_name(entry, name, but)
  pkg.check_name(name)
  local slot = M.slot(entry, name)
  if slot and slot.name:lower() ~= (but or ""):lower() then
    E.raise("ERROR", "the workbook %s has a sheet %s already", entry.file, slot.name)
  end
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
  for _, st in ipairs(stores) do -- a declared table whose sheet somebody took out
    if st.load_opts.sheet.new and not M.slot(entry, st.def.name) then
      M.add(entry, st.def.name)
      entry.view[#entry.view].sheet = st.load_opts.sheet
    end
  end
  local noted, view = entry.noted, entry.view
  entry.noted = nil
  local docs = {}
  for i, st in ipairs(stores) do
    docs[i] = st.doc
  end
  table.sort(docs, function(a, b)
    return (a.sheet.part or a.sheet.name) < (b.sheet.part or b.sheet.name)
  end)
  entry.docs = docs
  if view or not entry.source then
    -- (Excel opens no workbook without a sheet that is seen)
    local list, seen = {}, false
    for i, slot in ipairs(M.view(entry)) do
      list[i], seen = slot, seen or not slot.sheet.hidden
    end
    if not seen then
      local name, n = "Sheet1", 1
      while M.slot(entry, name) do
        n = n + 1
        name = "Sheet" .. n
      end
      list[#list + 1] = { name = name, sheet = book.sheet(name), blank = true }
    end
    view = list
  end
  return entry.book:write(docs, noted, view)
end

---How long the text of a table's sheet is, as the workbook has it.
---@param st table
---@return integer
function M.sheet_bytes(st)
  local part = st.load_opts.sheet.part
  local e = part and st.book.book.archive.by_name[part:lower()]
  return e and e.size or 0
end

---A copy of a database as a workbook's bytes (VACUUM INTO): of a workbook its own, tidied; of
---another database a new one, a sheet for each table.
---@param dbs table
---@param info table? the database's place
---@param file string the copy's name
---@param ext string
---@param tables table[] { sc, def, st } each
---@param stamp fun(fs: table, path: string): any
---@return string
function M.copy(dbs, info, file, ext, tables, stamp)
  local rows = require("flatql.codec.xlsx.rows")
  local entry = info and info.book and M.entry(dbs, info, stamp)
  local docs, noted, view = {}, {}, {}
  if entry and entry.source then
    local b = book.open(entry.source, entry.file)
    for _, sheet in ipairs(b.sheets) do
      if b:check(sheet) then
        docs[#docs + 1] = assert(rows.parse(b, sheet))
        rows.tidy(docs[#docs])
      end
    end
    return b:write(docs)
  end
  local b = book.new(ext, file)
  local fmt = assert(dbs.realm:format(ext))
  local storage = require("flatql.storage")
  for _, t in ipairs(tables) do
    pkg.check_name(t.def.name)
    local sheet = book.sheet(t.def.name)
    local st = storage.empty(fmt, t.def, { file = file, book = b, sheet = sheet })
    st.rows, st.history = t.st and t.st.rows or {}, t.st and t.st.history
    storage.sync(st)
    st.doc.tidy = true
    docs[#docs + 1], view[#view + 1] = st.doc, { name = t.def.name, sheet = sheet }
    local _, _, notes = dbs:describe(t.sc, t.def, st, file)
    noted[#noted + 1] = notes and { sheet = sheet, notes = notes } or nil
  end
  if not view[1] then
    view[1] = { name = "Sheet1", sheet = book.sheet("Sheet1"), blank = true }
  end
  return b:write(docs, noted, view)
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
  entry.docs, entry.view = nil, nil
  for _, sheet in ipairs(entry.book.sheets) do
    sheet.new = nil
  end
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
