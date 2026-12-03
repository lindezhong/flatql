-- The list output mode (sqlite3's default): values joined by the separator ("|").
local function line(n, get, opts)
  local t = {}
  for i = 1, n do
    t[i] = get(i)
  end
  return table.concat(t, opts.separator) .. "\n"
end

return {
  header = function(names, opts)
    return line(#names, function(i)
      return names[i]
    end, opts)
  end,
  row = function(values, opts)
    return line(#opts.names, function(i)
      return opts.text(values[i])
    end, opts)
  end,
}
