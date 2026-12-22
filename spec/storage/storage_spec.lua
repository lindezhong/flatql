-- Storage: a file's text as rows (declared types checked, or types inferred), and the
-- rows' changes back into the text, only where they changed (golden).
local S = require("flatql.storage")
local T = require("flatql.types")
local catalog = require("flatql.catalog")
local parser = require("flatql.parser")
local helpers = require("spec.helpers")
local R = require("flatql.realm").new()

local function format(ext)
  return R:format(ext)
end

local function def_of(sql)
  local cat = catalog.new()
  cat:add_table("main", parser.parse(sql)[1])
  return cat:def("main", parser.parse(sql)[1].name)
end

local function load(text, ext, def)
  return S.load(text, assert(format(ext)), {
    file = "t." .. ext,
    name = "t",
    def = def,
  })
end

local function types(store)
  local out = {}
  for i, c in ipairs(store.def.columns) do
    out[i] = c.name .. ":" .. c.affinity
  end
  return table.concat(out, " ")
end

local function err(f)
  local ok, e = pcall(f)
  assert(not ok, "no error")
  return ("%s %s:%s %s"):format(e.code, tostring(e.line), tostring(e.col), e.message)
end

describe("storage", function()
  it("infers the narrowest types (design 7.7)", function()
    assert.are.equal(
      "i:INTEGER r:REAL b:BOOLEAN s:TEXT j:JSON m:ANY n:ANY",
      types(
        load(
          '[{"i": 1, "r": 1, "b": true, "s": "x", "j": [1], "m": 1, "n": null}, {"i": 2, "r": 2.5, "b": false, "s": "y", "j": {}, "m": "x"}]',
          "json"
        )
      )
    )
    assert.are.equal(
      "i:INTEGER r:REAL b:BOOLEAN t:TEXT z:TEXT x:TEXT",
      types(load("i,r,b,t,z,x\r\n1,1,true,007,,1.50\r\n-2,2.5,false,a,,2\r\n", "csv"))
    )
    assert.are.equal(
      "a:INTEGER b:JSON",
      types(load("- a: 1\n  b:\n    k: v\n- a: 2\n  b: [1]\n", "yaml"))
    )
    local st = load('[{"r": 1}, {"r": 2.5}]', "json")
    assert.are.equal("real", T.typeof(st.rows[1][1]))
  end)

  it("checks the data against declared types, saying where", function()
    local def = def_of("CREATE TABLE t (id INTEGER PRIMARY KEY, n INT, d BLOB)")
    local st = load('[{"id": 1, "n": "2", "d": "AP8="}]', "json", def)
    assert.are.same({ 1, 2 }, { st.rows[1][1], st.rows[1][2] })
    assert.are.equal("\0\255", st.rows[1][3].s)
    assert.are.equal(
      "CORRUPT 3:3 column n: TEXT value x does not fit its type INT",
      err(function()
        load('[\n  {"id": 1},\n  {"id": 2, "n": "x"}\n]', "json", def)
      end)
    )
    assert.are.equal(
      'CORRUPT nil:nil the data has a column "extra" the table t does not declare',
      err(function()
        load('[{"id": 1, "extra": 2}]', "json", def)
      end)
    )
    assert.are.equal(
      'CORRUPT nil:nil column name case differs: the data has "N", the table declares "n"',
      err(function()
        load('[{"id": 1, "N": 2}]', "json", def)
      end)
    )
    assert.are.equal(
      "CORRUPT 1:2 the integer 9007199254740993 is beyond flatql's range (+-(2^53-1)); write it as 9007199254740993.0 or text",
      err(function()
        load('[{"id": 9007199254740993}]', "json")
      end)
    )
    assert.are.equal(
      "CORRUPT nil:nil duplicate column name: Name and name",
      err(function()
        load("Name,name\r\nx,y\r\n", "csv")
      end)
    )
  end)

  it("reads and writes decimals by their digits, an ANY column's REALs with an exponent", function()
    local def = def_of("CREATE TABLE t (d DECIMAL(6, 2), n NUMERIC, a ANY)")
    local text = table.concat({
      "[",
      '  {"d": 1.5, "n": 123456789012345678901234567890, "a": 1.50},',
      '  {"d": 7, "n": 0.10, "a": 1.5e0},',
      '  {"d": 1.2345, "n": 1e3, "a": 2}',
      "]",
      "",
    }, "\n")
    local st = load(text, "json", def)
    local got = {}
    for i, row in ipairs(st.rows) do
      got[i] = ("%s %s %s %s"):format(
        T.totext(row[1]),
        T.totext(row[2]),
        T.totext(row[3]),
        T.typeof(row[3])
      )
    end
    assert.are.same({
      "1.50 123456789012345678901234567890 1.50 decimal",
      "7.00 0.10 1.5 real",
      "1.2345 1000 2 integer", -- more digits than declared stay
    }, got)
    assert.is_false(S.sync(st))
    -- The same number of another scale is another value; a REAL there keeps its type.
    st.rows[2][2] = T.decimal("0.1")
    st.rows[3][3] = T.real(2)
    assert.is_true(S.sync(st))
    local out = S.text(st)
    assert.are.equal((text:gsub("0%.10,", "0.1,"):gsub('"a": 2}', '"a": 2.0e0}')), out)
    local again = load(out, "json", def)
    assert.are.equal("real", T.typeof(again.rows[3][3]))
    -- An integer too large is one of a DECIMAL column only.
    for _, sql in ipairs({ "CREATE TABLE t (n REAL)", "CREATE TABLE t (n INTEGER)" }) do
      assert.matches(
        "the integer 9007199254740993 is beyond flatql's range",
        err(function()
          load('[{"n": 9007199254740993}]', "json", def_of(sql))
        end),
        1,
        true
      )
    end
  end)

  it("reads the same rows without a CST (load_fast), and makes one when asked", function()
    local samples = {
      {
        "json",
        '// c\n[{"i": 1, "r": 2.5, "s": "x\\n", "b": true, "j": {"k": [1, null]}, "n": null},\n'
          .. ' {"i": -3, "r": 1e2, "s": "", "b": false, "j": [], "m": "only here"},]',
      },
      { "csv", 'a,b,c\r\n1,"x, y",\r\n2.5,"",true\r\n' },
      {
        "yaml",
        "- a: 1\n  b:\n    k: [1, 2]\n  c: 'q'\n- a: x  # c\n  b: [true]\n  c: |\n    l\n",
      },
    }
    local function dump(st)
      local out = { types(st) }
      for _, row in ipairs(st.rows) do
        local t = {}
        for i = 1, #st.def.columns do
          local v = row[i]
          t[i] = T.typeof(v) .. ":" .. tostring(T.totext(v))
        end
        out[#out + 1] = table.concat(t, " ")
      end
      return table.concat(out, "\n")
    end
    for _, sm in ipairs(samples) do
      local ext, text = sm[1], sm[2]
      local opts = { file = "t." .. ext, name = "t" }
      local full = S.load(text, assert(format(ext)), opts)
      local fast = S.load_fast(text, assert(format(ext)), opts)
      assert.is_true(fast.lazy)
      assert.is_nil(fast.doc)
      assert.are.equal(dump(full), dump(fast), ext)
      local first = fast.rows[1]
      S.materialize(fast, text, { file = "t." .. ext, name = "t", def = fast.def })
      assert.is_nil(fast.lazy)
      assert.are_not.equal(first, fast.rows[1])
      assert.are.equal(dump(full), dump(fast), ext)
      assert.is_false(S.sync(fast))
      assert.are.equal(text, S.text(fast))
    end
    local def = def_of("CREATE TABLE t (id INTEGER PRIMARY KEY, n INT)")
    local bad = '[\n  {"id": 1},\n  {"id": 2, "n": "x"}\n]'
    local function fast_err(text, d)
      return err(function()
        S.load_fast(text, assert(format("json")), { file = "t.json", name = "t", def = d })
      end)
    end
    assert.are.equal(
      "CORRUPT 3:3 column n: TEXT value x does not fit its type INT",
      fast_err(bad, def)
    )
    assert.are.equal(
      "CORRUPT 1:2 the integer 9007199254740993 is beyond flatql's range (+-(2^53-1)); write it as 9007199254740993.0 or text",
      fast_err('[{"id": 9007199254740993}]')
    )
  end)

  it("writes back only what changed (golden)", function()
    local out = {}
    local function case(title, ext, text, def, edit)
      local st = load(text, ext, def)
      edit(st)
      local changed = S.sync(st)
      out[#out + 1] = ("=== %s (%s)\n%s\n--- after\n%s"):format(
        title,
        changed and "changed" or "unchanged",
        text,
        S.text(st)
      )
    end
    local function update(st, i, cid, v)
      local old = st.rows[i]
      local new = {}
      for k = 1, #old do
        new[k] = old[k]
      end
      new[cid] = v
      st.rows[i] = new
      S.replaced(st, old, new)
    end
    local def = def_of("CREATE TABLE t (id INTEGER PRIMARY KEY, price REAL, note TEXT, meta JSON)")
    case(
      "a value set to what it is: nothing",
      "json",
      '[\n  {"id": 1, "price": 1.50, "note": "x"}\n]\n',
      def,
      function(st)
        update(st, 1, 2, T.real(1.5))
        update(st, 1, 3, "x")
      end
    )
    case(
      "update, delete, insert; missing keys stay missing",
      "json",
      [[
// prices
[
  {"id": 1, "price": 1.50, "note": "x"},  // one
  {"id": 2, "price": 2e1, "note": null},
  {"id": 3, "note": "three"}
]
]],
      def,
      function(st)
        update(st, 1, 2, T.real(1.75))
        update(st, 3, 4, T.json('{"k": [1, 2]}'))
        table.remove(st.rows, 2)
        st.rows[#st.rows + 1] = { 4, T.real(4), "new", T.NULL }
      end
    )
    case("csv", "csv", 'id,price,note\r\n1,1.50,x\r\n2,3,"y, z"\r\n', nil, function(st)
      update(st, 2, 3, "now")
      st.rows[#st.rows + 1] = { 3, T.real(0.5), T.NULL }
    end)
    case("yaml", "yaml", "- id: 1\n  meta:\n    a: 1\n  note: x  # kept\n", nil, function(st)
      update(st, 1, 2, T.json('{"a": 2}'))
      st.rows[#st.rows + 1] = { 2, T.json('[1, {"b": true}]'), "yes" }
    end)
    helpers.golden("storage/writeback", table.concat(out, "\n"))
  end)
end)
