-- The command line (cli.lua): sessions run through cli.main with streams of strings, their
-- output compared with spec/golden/cli/*.txt (paths of the temporary directory written
-- <dir>); and bin/flatql once as a real process with stdin from a pipe.
local cli = require("flatql.cli")
local complete = require("flatql.complete").complete
local helpers = require("spec.helpers")

local function write(path, text)
  local f = assert(io.open(path, "wb"))
  f:write(text)
  f:close()
end

local function read(path)
  local f = io.open(path, "rb")
  if not f then
    return nil
  end
  local s = f:read("*a")
  f:close()
  return s
end

local function sink()
  local buf = {}
  return {
    write = function(self, ...)
      for i = 1, select("#", ...) do
        buf[#buf + 1] = tostring((select(i, ...)))
      end
      return self
    end,
    flush = function() end,
    close = function() end,
    text = function()
      return table.concat(buf)
    end,
  }
end

-- Run the command line: its status, stdout and stderr (input: lines for stdin).
local function run(args, input, interactive)
  local lines, i = {}, 0
  for l in ((input or "") .. "\n"):gmatch("([^\n]*)\n") do
    lines[#lines + 1] = l
  end
  if input == nil or input == "" then
    lines = {}
  end
  local out, err = sink(), sink()
  local env = {
    stdin = {
      read = function()
        i = i + 1
        return lines[i]
      end,
    },
    stdout = out,
    stderr = err,
    interactive = interactive or false,
  }
  local rc = cli.main(args, env)
  return rc, out.text(), err.text()
end

describe("complete (sqlite3_complete)", function()
  it("says whether text ends a statement", function()
    local yes = {
      "SELECT 1;",
      "SELECT 1; ",
      "SELECT 1; -- done\n",
      "SELECT ';';",
      'SELECT "a;b";',
      "SELECT [a;b];",
      "SELECT 1 /* ; */;",
      "SELECT 1;SELECT 2;",
      ";",
      "CREATE TRIGGER t AFTER INSERT ON x BEGIN SELECT 1; END;",
      "CREATE TRIGGER t AFTER INSERT ON x FOR EACH ROW BEGIN ATOMIC SELECT 1; END;",
      "CREATE TEMP TRIGGER t AFTER INSERT ON x FOR EACH ROW WHEN (new.a = ';') SELECT 1;",
      "CREATE TEMP TABLE t (a);",
      "EXPLAIN SELECT 1;",
      "CREATE FUNCTION f () RETURNS INT RETURN 1;",
      "CREATE FUNCTION f () RETURNS INT BEGIN ATOMIC SELECT 1; END;",
      "CREATE PROCEDURE p () BEGIN ATOMIC CREATE FUNCTION f () RETURNS INT BEGIN ATOMIC SELECT 1; END;"
        .. " CREATE TRIGGER t AFTER INSERT ON x BEGIN SELECT 1; END; END;",
      "CREATE PROCEDURE p () CREATE TRIGGER t AFTER INSERT ON x BEGIN SELECT 1; END;",
      "CREATE OR REPLACE FUNCTION f () RETURNS INT BEGIN ATOMIC RETURN CASE WHEN 1 THEN 2 END; END;",
      "CREATE PROCEDURE p () INSERT INTO t VALUES (1);",
      "CREATE PROCEDURE p () DROP TABLE IF EXISTS t;",
      "CREATE PROCEDURE p (while INT) SELECT 1;",
      "CREATE PROCEDURE p () BEGIN ATOMIC IF a THEN SELECT 1; END IF; END;",
      "CREATE PROCEDURE p () IF EXISTS (SELECT 1) THEN SELECT 1; ELSE SELECT 2; END IF;",
      "CREATE PROCEDURE p () WHILE a DO IF b THEN DROP TABLE IF EXISTS t; END IF; END WHILE; SELECT 1;",
      "REPLACE INTO t VALUES (1);",
      "CREATE TABLE function (a);",
    }
    local no = {
      "",
      "  ",
      "SELECT 1",
      "SELECT ';",
      "SELECT 1; -- done",
      "SELECT 1 /* ;",
      "SELECT 1; SELECT 2",
      "CREATE TRIGGER t AFTER INSERT ON x BEGIN SELECT 1;",
      "CREATE TRIGGER t AFTER INSERT ON x BEGIN SELECT 1; END",
      "CREATE TRIGGER t AFTER INSERT ON x FOR EACH ROW BEGIN ATOMIC SELECT 1;",
      "CREATE TRIGGER t AFTER INSERT ON x FOR EACH ROW SELECT 1",
      "SELECT [a;",
      "CREATE FUNCTION f () RETURNS INT BEGIN ATOMIC SELECT 1;",
      "CREATE PROCEDURE p () BEGIN ATOMIC CREATE FUNCTION f () RETURNS INT BEGIN ATOMIC SELECT 1; END;",
      "CREATE PROCEDURE p () CREATE TRIGGER t AFTER INSERT ON x BEGIN SELECT 1;",
      "CREATE OR REPLACE PROCEDURE p () BEGIN ATOMIC SELECT 1; END",
      "CREATE PROCEDURE p () BEGIN ATOMIC IF a THEN SELECT 1; END IF;",
      "CREATE PROCEDURE p () IF EXISTS (SELECT 1) THEN SELECT 1;",
      "CREATE PROCEDURE p () WHILE a DO IF b THEN SELECT 1; END IF;",
    }
    for _, s in ipairs(yes) do
      assert(complete(s), s)
    end
    for _, s in ipairs(no) do
      assert(not complete(s), s)
    end
  end)
end)

describe("cli", function()
  local dir
  before_each(function()
    dir = helpers.tmpdir()
    write(
      dir .. "/notes.json",
      '// my notes\n[\n  {"id": 1, "title": "买菜", "done": false, "tags": ["home"]},\n'
        .. '  {"id": 2, "title": "write, \\"docs\\"", "done": true, "tags": null}\n]\n'
    )
    write(dir .. "/prices.csv", "item,price\r\napple,1.5\r\npear,\r\n")
  end)
  after_each(function()
    helpers.rmdir(dir)
  end)

  -- One golden file: each case's command, status, stdout and stderr.
  local function transcript(name, cases)
    local out = {}
    for _, c in ipairs(cases) do
      local rc, o, e = run(c.args, c.input, c.interactive)
      local shown = {}
      for k, a in ipairs(c.args) do
        shown[k] = a:find("[%s;]") and ("'" .. a .. "'") or a
      end
      local text = ("$ flatql %s%s\n%s"):format(
        table.concat(shown, " "),
        c.input and (" <<\n" .. c.input .. "\n<<") or "",
        o
      )
      if e ~= "" then
        text = text .. "[stderr]\n" .. e
      end
      text = text .. ("[status %d]\n"):format(rc)
      local d = dir:gsub("%p", "%%%0")
      out[#out + 1] = (text:gsub(d, "<dir>"))
    end
    helpers.golden("cli/" .. name, table.concat(out, "\n"))
  end

  it("shows results in every output mode", function()
    local q = "SELECT id, title, done, tags, NULL AS n, 0.5 * id AS half FROM notes"
    local cases = {}
    for _, m in ipairs({ "list", "csv", "json", "table", "yaml", "line" }) do
      cases[#cases + 1] = { args = { "-" .. m, dir, q } }
    end
    cases[#cases + 1] = { args = { "-header", "-separator", ", ", "-nullvalue", "-", dir, q } }
    cases[#cases + 1] = { args = { "-csv", "-header", dir, "SELECT * FROM prices" } }
    cases[#cases + 1] = { args = { "-table", dir, "SELECT * FROM notes WHERE id > 5" } }
    local arrays = "SELECT ARRAY[1, NULL] AS a, ARRAY['x y', 'q\"'] AS b, ARRAY[ARRAY[1.5]] AS c,"
      .. " ARRAY[DATE '2024-01-31'] AS d, ARRAY[X'00FF'] AS e"
    for _, m in ipairs({ "csv", "json", "table", "yaml" }) do
      cases[#cases + 1] = { args = { "-" .. m, dir, arrays } }
    end
    transcript("modes", cases)
  end)

  it("runs dot commands", function()
    write(dir .. "/script.sql", "CREATE TABLE logged (a);\n.print read a script\n")
    transcript("dot", {
      { args = { dir, ".tables", ".databases" } },
      {
        args = { dir },
        input = table.concat({
          "CREATE TABLE tasks (id INTEGER PRIMARY KEY, name TEXT NOT NULL COLLATE NOCASE,",
          "  due TEXT DEFAULT 'never', UNIQUE (name, due),",
          "  CONSTRAINT dated CHECK (due <> '')) USING csv WITH (delimiter = ';');",
          "CREATE VIEW open_tasks AS SELECT name FROM tasks WHERE due <> 'never';",
          "CREATE TEMP TABLE scratch (a);",
          ".schema",
          ".schema n%",
          ".mode table",
          ".headers on",
          ".show",
          "SELECT name, type_source FROM flatql.table_list WHERE schema = 'main';",
          ".mode nope",
          ".frobnicate",
          ".h off",
          ".head off",
          "SELECT 1 AS x;",
          "INSERT INTO tasks (name) VALUES ('write') RETURNING id, name, due;",
          "DELETE FROM tasks WHERE name = 'nothing' RETURNING id;",
          ".use flatql",
          ".tables",
        }, "\n"),
      },
      {
        args = { dir },
        input = table.concat({
          ".import " .. dir .. "/prices.csv fruit",
          "CREATE VIEW cheap AS SELECT item FROM fruit WHERE price < 2;",
          ".mode csv",
          "SELECT item, price, typeof(price) FROM fruit;",
          "CREATE DATABASE sales; CREATE TABLE sales.o (id INTEGER PRIMARY KEY, n REAL);",
          "INSERT INTO sales.o VALUES (1, 2.5);",
          ".save " .. dir .. "/copy",
          ".open " .. dir .. "/copy",
          ".tables",
          ".databases",
          "SELECT * FROM sales.o;",
          ".schema fruit",
          ".schema cheap",
          "SELECT * FROM cheap;",
          ".output " .. dir .. "/out.txt",
          "SELECT count(*) FROM notes;",
          ".output",
          ".read " .. dir .. "/script.sql",
          ".tables",
        }, "\n"),
      },
      {
        args = { dir },
        input = table.concat({
          "CREATE TABLE p (id INTEGER PRIMARY KEY, a); CREATE INDEX pa ON p (a);",
          "EXPLAIN QUERY PLAN SELECT * FROM p WHERE a = 1 ORDER BY id DESC;",
          ".mode json",
          "EXPLAIN QUERY PLAN SELECT a, (SELECT count(*) FROM p AS q WHERE q.a = p.a) FROM p"
            .. " UNION SELECT 1, 2;",
          ".eqp on",
          "INSERT INTO p (a) VALUES (7);",
          "SELECT * FROM p WHERE id = 1;",
          ".eqp off",
          ".changes on",
          "INSERT INTO p (a) VALUES (8), (9); SELECT 1 AS one;",
          "SELECT count(*) AS n FROM p;",
          ".changes off",
          "DELETE FROM p;",
        }, "\n"),
      },
    })
    assert.are.equal("2\r\n", read(dir .. "/out.txt"))
  end)

  it(".save copies every object, the values of sequences and the rows as they are", function()
    local made = table.concat({
      [=[CREATE DOMAIN posint AS integer CHECK (value > 0);]=],
      [=[CREATE TYPE usd AS decimal(10, 2);]=],
      [=[CREATE TYPE addr AS (street text, zip integer) NOT FINAL METHOD z2 () RETURNS integer;]=],
      [=[CREATE METHOD z2 () FOR addr RETURN SELF.zip * 2;]=],
      [=[CREATE TYPE xaddr UNDER addr AS (more text) NOT FINAL;]=],
      [=[CREATE SEQUENCE sq START 5;]=],
      [=[SELECT nextval('sq');]=],
      [=[CREATE FUNCTION twice (n integer) RETURNS integer DETERMINISTIC RETURN n * 2;]=],
      [=[CREATE TABLE log (m text);]=],
      [=[CREATE TABLE a (n posint PRIMARY KEY, w text DEFAULT 'dd', UNIQUE (w, n));]=],
      [=[CREATE TRIGGER tr AFTER INSERT ON a BEGIN INSERT INTO log VALUES ('new'); END;]=],
      [=[CREATE TABLE b (p usd, h addr, g integer GENERATED ALWAYS AS (twice(k)) STORED, k]=],
      [=[  integer, r integer REFERENCES a (n));]=],
      [=[CREATE INDEX bi ON b (k) WHERE k > 0;]=],
      [=[CREATE TABLE d (i integer GENERATED ALWAYS AS IDENTITY, x serial, y integer);]=],
      [=[CREATE TABLE au (id integer PRIMARY KEY AUTOINCREMENT, y integer);]=],
      [=[CREATE TABLE people OF addr (REF IS oid SYSTEM GENERATED);]=],
      [=[CREATE TABLE rr (r REF(addr) SCOPE people);]=],
      [=[CREATE TABLE ver (a integer, s timestamp(6) GENERATED ALWAYS AS ROW START, e]=],
      [=[  timestamp(6) GENERATED ALWAYS AS ROW END, PERIOD FOR SYSTEM_TIME (s, e)) WITH SYSTEM]=],
      [=[  VERSIONING;]=],
      [=[INSERT INTO a (n) VALUES (1), (2);]=],
      [=[INSERT INTO b (p, h, k, r) VALUES (CAST(5 AS usd), NEW addr().zip(3), 4, 1), (NULL, NEW]=],
      [=[  xaddr().zip(7).more('m'), 5, 2);]=],
      [=[INSERT INTO d (y) VALUES (1), (2);]=],
      [=[INSERT INTO au (y) VALUES (1), (2), (3);]=],
      [=[DELETE FROM au WHERE id = 3;]=],
      [=[INSERT INTO people (street) VALUES ('Main');]=],
      [=[INSERT INTO rr SELECT oid FROM people;]=],
      [=[INSERT INTO ver (a) VALUES (1);]=],
      [=[UPDATE ver SET a = 2;]=],
      [=[CREATE VIEW v AS SELECT twice(y) AS t FROM d;]=],
      [=[CREATE MATERIALIZED VIEW mv AS SELECT y FROM d;]=],
      [=[CREATE ASSERTION aa CHECK (NOT EXISTS (SELECT 1 FROM d WHERE y > 100));]=],
      [=[COMMENT ON TABLE a IS 'a table';]=],
      [=[CREATE DATABASE sales;]=],
      [=[CREATE DOMAIN sales.neg AS integer CHECK (value < 0);]=],
      [=[CREATE TABLE sales.o (n sales.neg, v integer GENERATED ALWAYS AS IDENTITY);]=],
      [=[INSERT INTO sales.o (n) VALUES (-1);]=],
    }, "\n")
    local asked = table.concat({
      [=[SELECT * FROM a;]=],
      [=[SELECT count(*) FROM log;]=],
      [=[INSERT INTO a (n) VALUES (-1);]=],
      [=[INSERT INTO a (n) VALUES (9);]=],
      [=[SELECT count(*) FROM log;]=],
      [=[SELECT p, h, h.z2(), h IS OF (xaddr), g, k, r FROM b;]=],
      [=[INSERT INTO b (r) VALUES (77);]=],
      [=[INSERT INTO d (y) VALUES (3);]=],
      [=[SELECT * FROM d;]=],
      [=[INSERT INTO au (y) VALUES (4);]=],
      [=[SELECT * FROM au;]=],
      [=[SELECT nextval('sq');]=],
      [=[SELECT r->street FROM rr;]=],
      [=[INSERT INTO people (street) VALUES ('Side');]=],
      [=[SELECT * FROM people;]=],
      [=[SELECT a FROM ver;]=],
      [=[SELECT count(*) FROM ver FOR SYSTEM_TIME FROM timestamp '2000-01-01 00:00:00' TO]=],
      [=[  timestamp '2999-01-01 00:00:00';]=],
      [=[SELECT * FROM v;]=],
      [=[SELECT * FROM mv;]=],
      [=[INSERT INTO d (y) VALUES (300);]=],
      [=[SELECT description FROM flatql.comments;]=],
      [=[INSERT INTO sales.o (n) VALUES (1);]=],
      [=[INSERT INTO sales.o (n) VALUES (-2);]=],
      [=[SELECT * FROM sales.o;]=],
      [=[PRAGMA integrity_check;]=],
    }, "\n")
    local at = dir .. "/whole"
    local rc, _, err = run({}, made .. "\n.save " .. at)
    assert.are.equal("0 ", rc .. " " .. err)
    -- What the copy answers is what the session does.
    local _, all = run({}, made .. "\n" .. asked)
    local _, first = run({}, made)
    local _, copy, wrong = run({ at }, asked)
    assert.are.equal(all:sub(#first + 1), copy)
    local count = select(2, wrong:gsub("Error: near", ""))
    assert.are.equal(4, count) -- the domains', the foreign key and the assertion
    -- Not over what is there; and without the rows of servers.
    _, _, err = run({}, "CREATE TABLE a (n integer);\n.save " .. at)
    assert.are.equal("Error: a already exists\n", err)
    _, _, err = run(
      {},
      "CREATE FOREIGN DATA WRAPPER w HANDLER file_fdw_handler;\n"
        .. "CREATE SERVER s FOREIGN DATA WRAPPER w;\n"
        .. "CREATE FOREIGN TABLE f (a integer) SERVER s OPTIONS (filename 'x.csv');\n"
        .. "CREATE TABLE own (a integer);\n.save "
        .. at
        .. "2"
    )
    assert.are.equal("note: foreign table f not saved\n", err)
    local _, tables = run({ at .. "2" }, ".tables")
    assert.are.equal("own\n", tables)
  end)

  it("reports errors with their lines, and stops at the first with -bail", function()
    transcript("errors", {
      { args = { dir }, input = "SELECT 1;\nSELECT\n  nope;\nSELECT 2;" },
      { args = { "-bail", dir }, input = "SELECT 1;\nSELECT nope;\nSELECT 2;" },
      { args = { dir, "SELECT 1", "SELECT nope", "SELECT 2" } },
      { args = { dir }, input = "SELECT 'unfinished" },
      { args = { "-readonly", dir, "INSERT INTO notes (id) VALUES (3)" } },
      { args = { dir .. "/missing.csv", "-readonly" } },
      { args = { "-nope" } },
      { args = { "-version" } },
    })
  end)

  it("loads extensions from -ext-dir, with their output modes", function()
    local ext = "spec/fixtures/extensions"
    local rc, out, err = run(
      { "-ext-dir", ext, ":memory:" },
      ".mode pipes\n.load strkit\n.mode pipes\n.headers on\nSELECT slugify('A B') AS s, 1 AS n;"
    )
    assert.are.equal(1, rc) -- the first .mode pipes failed: no extension had it yet
    assert.are.equal("| s | n |\n| a-b | 1 |\n", out)
    assert.matches("unknown mode pipes: csv, json, line, list, table, yaml", err, 1, true)
    local rc2, _, err2 = run({ ":memory:", ".load strkit" })
    assert.are.equal(1, rc2)
    assert.matches("extension strkit is not in the search path (none given)", err2, 1, true)
    local rc3, out3 = run({ "-check-ext", "example/extensions/textkit" })
    assert.are.equal(0, rc3)
    assert.are.equal("textkit 1.0 (flatql_api 1): 10 objects, 3 samples, 0 problems\n", out3)
    local rc4, _, err4 = run({ "-check-ext", ext .. "/withfmt" })
    assert.are.equal(0, rc4, err4)
  end)

  it("prompts on a terminal", function()
    transcript("interactive", {
      {
        args = { dir },
        input = "SELECT 1,\n  2;\nUSE flatql;\nSELECT count(*) FROM tables;\n.quit",
        interactive = true,
      },
      { args = {}, input = ".exit 3", interactive = true },
    })
  end)

  it("runs as a command, reading a pipe", function()
    local cmd = ("printf 'SELECT 1;\\nSELECT 2;\\n' | '%s' bin/flatql '%s'"):format(
      helpers.interpreter(),
      dir
    )
    if helpers.windows then
      return
    end
    local p = assert(io.popen(cmd))
    local out = p:read("*a")
    p:close()
    assert.are.equal("1\n2\n", out)
  end)
end)
