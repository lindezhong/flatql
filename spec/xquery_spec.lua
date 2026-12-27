-- XQuery (xquery.lua, xqueryrun.lua): spec/xquery.test has an expression a line, evaluated on
-- the document below, and after => its items: type:text of an atomic value, @name=value of an
-- attribute, the XML of another node; or !! and the error.
local atomic = require("flatql.xmlatomic")
local parse = require("flatql.xmlparse")
local run = require("flatql.xqueryrun")
local write = require("flatql.xmlwrite")

local DOCUMENT = [[
<lib xmlns:p="http://p"><book id="b1" year="1999"><title>Zeta</title><price>12.50</price></book>]] .. [[<book id="b2" year="2005"><title>Alpha <i>x</i></title><price>8</price><p:note>n</p:note>]] .. [[</book><!--c--><?pi v?><book id="b3"><title>Mid</title><price>20</price></book></lib>]]

local function shown(x)
  if x.kind == "atomic" then
    return x.type .. ":" .. atomic.text(x)
  elseif x.kind == "attribute" then
    return "@" .. x.name .. "=" .. x.value
  end
  return (write.write({ x }):gsub(' xmlns:p="http://p"', ""))
end

local function result(expression, doc)
  local ok, r = pcall(function()
    local q = run.prepare(expression, { vars = { "x" } })
    local env = { [q.vars.x] = { atomic.integer(3), atomic.integer(5) } }
    local out = {}
    for i, x in ipairs(q.run(env, doc, {})) do
      out[i] = shown(x)
    end
    return table.concat(out, " | ")
  end)
  return ok and r or "!! " .. (type(r) == "table" and r.message or tostring(r))
end

describe("XQuery", function()
  local doc = parse.parse(DOCUMENT, {})
  local title, expression
  for line in io.lines("spec/xquery.test") do
    if line:find("^# ") then
      title = line:sub(3)
    elseif line:find("^=> ?") then
      local e, want = expression, line:gsub("^=> ?", "")
      it(title .. ": " .. e, function()
        assert.are.equal(want, result(e, doc))
      end)
    elseif line ~= "" then
      expression = line
    end
  end
end)
