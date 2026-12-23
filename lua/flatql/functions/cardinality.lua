-- cardinality(a) (the standard's S091 and S271, 9075-2 6.28): how many elements an array or a
-- multiset has, NULLs counted.
local T = require("flatql.types")

return {
  nargs = 1,
  deterministic = true,
  returns_null_on_null = true,
  affinity = "integer",
  fn = function(_, a)
    if not T.is_collection(a) then
      local E = require("flatql.error")
      E.raise("ERROR", "function cardinality(%s) does not exist", T.type_name(a))
    end
    return a.n
  end,
}
