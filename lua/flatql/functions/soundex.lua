-- soundex(X) (func.c soundexFunc, SQLITE_SOUNDEX): X's first ASCII letter, upper case, then
-- the codes of the consonants after it (a letter's code repeated once, a vowel ending a
-- run), to 4 characters with 0s; '?000' without a letter (NULL too). As SQLite, a byte of
-- X is looked up by its low 7 bits.
local T = require("flatql.types")

local CODE = {}
for i = 0, 127 do
  CODE[i] = 0
end
for letters, code in pairs({ BFPV = 1, CGJKQSXZ = 2, DT = 3, L = 4, MN = 5, R = 6 }) do
  for c in letters:gmatch(".") do
    CODE[c:byte()] = code
    CODE[c:lower():byte()] = code
  end
end

return {
  nargs = 1,
  deterministic = true,
  fn = function(_, x)
    local s
    if x == T.NULL then
      s = ""
    elseif T.is_blob(x) then
      s = x.s
    else
      s = T.totext(x) --[[@as string]]
    end
    s = s:match("^[^%z]*") -- sqlite3_value_text: up to a NUL
    local i = s:find("[A-Za-z]")
    if not i then
      return "?000"
    end
    local out = { s:sub(i, i):upper() }
    local prev = CODE[s:byte(i) % 128]
    while #out < 4 and i <= #s do
      local code = CODE[s:byte(i) % 128]
      if code > 0 then
        if code ~= prev then
          prev = code
          out[#out + 1] = tostring(code)
        end
      else
        prev = 0
      end
      i = i + 1
    end
    return (table.concat(out) .. "000"):sub(1, 4)
  end,
}
