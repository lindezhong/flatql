-- four(a, b, c, d): how many rows of each table a virtual processor has.
local params = {}
for i, name in ipairs({ "a", "b", "c", "d" }) do
  params[i] = { name = name, table = true }
end
return {
  columns = { "sizes" },
  params = params,
  rows = function(_, args)
    local n = {}
    for i, t in ipairs(args) do
      n[i] = #t.rows
    end
    return { { table.concat(n, "-") } }
  end,
}
