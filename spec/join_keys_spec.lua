-- The keys of a hash join (join.lua key_of): for each two types of columns the join gives the rows,
-- in their order, that comparing each pair gives (an ON that is no `=` between the tables).
local flatql = require("flatql")

local COLUMNS = {
  { "none", "", "0, 1, 1, 2.5, -0.0, 'a', '1', '', 'nnan', x'61', x'', 1e300, 9007199254740991" },
  { "int", "INTEGER", "0, 1, 1, -1, 9007199254740991, 3" },
  { "real", "REAL", "0.0, -0.0, 1.0, 2.5, 1e300, 0.1, 9e999, -9e999" },
  { "dec", "DECIMAL(20, 5)", "0, 1, 1.00000, 2.5, 0.1, 123456789012345.12345" },
  { "decfloat", "DECFLOAT", "0, 1, 1.0, 2.5, 0.1, 1e300" },
  { "bool", "BOOLEAN", "true, false, true" },
  { "text", "TEXT", "'a', 'A', 'a ', '1', '2020-01-01', '', 'nnan', 'n1', 'a'" },
  { "datetext", "TEXT", "'2020-01-01', '2020-01-01 00:00:00', '2021-05-05 10:00', '2020-1-1'" },
  {
    "dates",
    "",
    "1, DATE '2020-01-01', '2020-01-01', '2020-01-01 00:00', TIMESTAMP '2020-01-01 00:00'",
  },
  { "zones", "", "TIMESTAMPTZ '2020-01-01 00:00+00', '2020-01-01 02:00+02', DATE '2020-01-01'" },
  { "nocase", "TEXT COLLATE NOCASE", "'a', 'A', 'b', 'B', '1'" },
  { "rtrim", "TEXT COLLATE RTRIM", "'a', 'a  ', 'A', ''" },
  { "blob", "BLOB", "x'61', x'', x'00ff', x'61'" },
  { "date", "DATE", "'2020-01-01', '2021-05-05', '2020-01-01'" },
  { "ts", "TIMESTAMP", "'2020-01-01 00:00:00', '2021-05-05 10:00:00'" },
  { "tstz", "TIMESTAMPTZ", "'2020-01-01 00:00:00+00', '2020-01-01 02:00:00+02'" },
  { "json", "JSON", [['{"a": 1}', '{"a":1}', '[1,2]', '1']] },
}

local function rows(db, sql)
  local ok, out = pcall(function() ---@type boolean, any
    local list = {}
    for r in db:rows(sql) do
      list[#list + 1] = tostring(r[1]) .. "," .. tostring(r[2])
    end
    return table.concat(list, " ")
  end)
  -- (a text that is no date is an error; which one is met first may differ)
  return ok and out or "error: " .. tostring(out.message or out):gsub(': "[^"]*"$', "")
end

describe("hash join keys", function()
  local db = assert(flatql.open(":memory:"))
  local made = {}
  for _, c in ipairs(COLUMNS) do
    -- (a type whose values this column does not take is left out below)
    local ok, err = db:exec(([[CREATE TABLE t_%s (id INTEGER PRIMARY KEY, k %s, n INTEGER);
      INSERT INTO t_%s (k) VALUES (%s), (NULL), (NULL);
      UPDATE t_%s SET n = id %% 2]]):format(c[1], c[2], c[1], c[3]:gsub(", ", "), ("), c[1]))
    assert(ok, c[1] .. ": " .. tostring(err and err.message))
    made[#made + 1] = c[1]
  end

  for _, a in ipairs(made) do
    it("of " .. a, function()
      for _, b in ipairs(made) do
        for _, how in ipairs({ "JOIN", "LEFT JOIN", "FULL JOIN" }) do
          for _, more in ipairs({ "", " AND a.n = b.n" }) do
            local sql = ("SELECT a.id, b.id FROM t_%s a %s t_%s b ON "):format(a, how, b)
            local hashed = rows(db, sql .. "a.k = b.k" .. more)
            local compared = rows(db, sql .. "(a.k = b.k) IS TRUE" .. more:gsub("=", "+ 0 ="))
            assert.are.equal(compared, hashed, sql .. more)
          end
        end
      end
    end)
  end
end)
