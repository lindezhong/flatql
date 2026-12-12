-- The total length of the strings: a window aggregate (inverse and value). inverse gives
-- nil for a string longer than 5 (the frame is then computed anew), and counts its calls.
local M = {
  nargs = 1,
  inverses = 0,
}

function M.init()
  return { n = 0 }
end

function M.step(_, st, s)
  if type(s) == "string" then
    st.n = st.n + #s
  end
  return st
end

function M.inverse(_, st, s)
  M.inverses = M.inverses + 1
  if type(s) == "string" then
    if #s > 5 then
      return nil
    end
    st.n = st.n - #s
  end
  return st
end

function M.value(_, st)
  return st.n
end

function M.final(_, st)
  return st.n
end

return M
