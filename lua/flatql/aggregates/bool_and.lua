-- bool_and(X) (PostgreSQL's; the standard's EVERY, T031): TRUE when every non-NULL X is
-- true, NULL with none; bool_or (any) when some is. As BOOLEANs.
local T = require("flatql.types")

local function make(all)
  return {
    nargs = 1,
    init = function()
      return { yes = 0, no = 0 }
    end,
    step = function(_, st, x)
      if x ~= T.NULL then
        if T.truth(x) then
          st.yes = st.yes + 1
        else
          st.no = st.no + 1
        end
      end
      return st
    end,
    inverse = function(_, st, x)
      if x ~= T.NULL then
        if T.truth(x) then
          st.yes = st.yes - 1
        else
          st.no = st.no - 1
        end
      end
      return st
    end,
    final = function(_, st)
      if st.yes + st.no == 0 then
        return T.NULL
      elseif all then
        return st.no == 0
      end
      return st.yes > 0
    end,
  }
end

local d = make(true)

return {
  nargs = 1,
  init = d.init,
  step = d.step,
  inverse = d.inverse,
  final = d.final,
  make = make, -- bool_or's, every's, any's, some's
}
