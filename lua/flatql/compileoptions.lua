-- What sqlite_compileoption_used() and sqlite_compileoption_get() report (ctime.c): the
-- options of SQLite's build that flatql behaves as, in SQLite's words and order.
local M = {
  "ENABLE_MATH_FUNCTIONS",
  "ENABLE_ORDERED_SET_AGGREGATES",
  "ENABLE_PERCENTILE",
  "ENABLE_UPDATE_DELETE_LIMIT",
  "OMIT_LOAD_EXTENSION",
  "SOUNDEX",
}

return M
