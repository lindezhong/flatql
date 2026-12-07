-- json_array_insert(J, PATH, VALUE, ...) (jsonSetFunc, SQLite 3.55): VALUE inserted
-- before the array element at PATH (or appended at [#]).
local json = require("flatql.json")

return {
  nargs = -1,
  min_nargs = 1,
  deterministic = true,
  affinity = "json",
  fn = function(_, j, ...)
    return json.edit("array_insert", "ains", j, ...)
  end,
}
