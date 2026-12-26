-- The SQLSTATE of an error (the standard's part 2, clause 24; PostgreSQL's errcodes.txt): five
-- characters, the first two its class. flatql.Error's field sqlstate asks for it when it is
-- read (error.lua), so raising an error costs nothing more.
--
-- It follows from the error's code (error.lua M.codes), and for the codes that say little from
-- its message: the first rule whose Lua pattern the message has. The class is the standard's
-- where it has one; the rest is often PostgreSQL's (its class 42 and 22P02 too). A new message
-- of a kind that is not here has its code's state.
local M = {}

-- By code.
local CODES = {
  ERROR = "42000", -- syntax error or access rule violation
  CONSTRAINT = "23000", -- integrity constraint violation
  MISMATCH = "22018", -- data exception: invalid character value for cast
  RANGE = "07001", -- dynamic SQL error: the parameters are not the statement's
  BUSY = "55P03", -- PostgreSQL's lock_not_available
  BUSY_SNAPSHOT = "40001", -- transaction rollback: serialization failure
  READONLY = "25006", -- invalid transaction state: read-only SQL-transaction
  READONLY_RECOVERY = "25006",
  CANTOPEN = "08001", -- connection exception: unable to establish it
  IOERR = "58030", -- PostgreSQL's io_error
  CORRUPT = "XX001", -- PostgreSQL's data_corrupted
  SYNTAX = "42601", -- PostgreSQL's syntax_error
  UNSUPPORTED = "0A000", -- feature not supported
  MISUSE = "HY000", -- the call-level interface's general error
  TOOBIG = "54000", -- PostgreSQL's program_limit_exceeded
}

-- By message, for the codes that have several.
local RULES = {
  CONSTRAINT = {
    { "^NOT NULL constraint failed", "23502" },
    { "does not allow null values$", "23502" },
    { "^UNIQUE constraint failed", "23505" },
    { "^FOREIGN KEY constraint failed", "23503" },
    { "^CHECK constraint failed", "23514" },
    { "violates check constraint", "23514" },
    { "^assertion .- violated$", "23514" },
    { "violates check option", "44000" }, -- with check option violation
  },
  MISMATCH = {
    { "^value too long for type", "22001" }, -- string data, right truncation
    { "^%a+ out of range$", "22003" }, -- numeric value out of range
    { "^numeric field overflow$", "22003" },
    { "^cannot convert ", "22P02" },
    { "^could not coerce ", "22P02" },
    { "^cannot CAST ", "42846" },
    { "^datatype mismatch$", "42804" },
  },
  ERROR = {
    -- 22: data exceptions.
    { "^division by zero$", "22012" },
    { "^invalid period value", "22020" },
    { "^AFTER MATCH SKIP TO ", "22000" }, -- (SQL:2016 has states of their own for it)
    { "^invalid row version", "2201H" },
    { "^invalid condition number$", "35000" }, -- GET DIAGNOSTICS'
    { "^null value not allowed for object key$", "22004" },
    { "parameter cannot be null$", "22004" },
    { "^date/time field value out of range", "22008" },
    { "^interval field value out of range", "22015" },
    { "^interval out of range", "22008" },
    { "^dates? .-out of range", "22008" },
    { "^time .-out of range", "22008" },
    { "^timestamp out of range", "22008" },
    { "^cannot subtract infinite dates$", "22008" },
    { "^time zone displacement out of range", "22009" },
    { "^time zone .- not recognized$", "22023" },
    { "^interval time zone ", "22023" },
    { "is out of range for type ", "22003" }, -- numeric value out of range
    { "^%a+ out of range$", "22003" },
    { "^input is out of range$", "22003" },
    { "^value overflows numeric format$", "22003" },
    { "^value overflows decfloat format$", "22003" },
    { "^NUMERIC %a+ .- must be between ", "22023" }, -- invalid parameter value
    { "^DECFLOAT precision must be 16 or 34$", "22023" },
    { "^length for type .- must be at least 1$", "22023" },
    { "^maximum cardinality of type ", "22023" },
    { "^precision for type float must be ", "22023" },
    { "^invalid NUMERIC type modifier$", "22023" },
    { "^cannot take square root ", "2201F" },
    { "^zero raised to a negative power ", "2201F" },
    { "^a negative number raised to ", "2201F" },
    { "^cannot take logarithm ", "2201E" },
    { "^argument of ntile ", "22014" },
    { "^second argument to nth_value ", "22016" },
    { "^count must be greater than zero$", "2201G" },
    { "^lower bound cannot equal upper bound$", "2201G" },
    { "^lower and upper bounds ", "2201G" },
    { "^negative substring length ", "22011" },
    { "^ESCAPE expression must be a single character$", "22019" },
    { "^invalid escape string$", "22025" },
    { "more than two escape%-double%-quote separators$", "2200C" },
    { "^invalid regular expression", "2201B" }, -- SIMILAR TO's; regex.lua says its own
    { "^invalid replacement string", "2201V" },
    { "^the pattern of translate_regex", "2201U" },
    { "^a regular expression with back%-references", "54001" },
    { " in .-%(%) must be at least ", "22023" },
    { "^sample percentage must be ", "2202H" },
    { "^duplicate JSON object key value", "22030" },
    { "is not recognized: ", "22031" },
    { "^malformed JSON$", "22032" },
    { "^JSON .-too deep$", "54000" },
    { "^a JSON path array subscript is out of bounds$", "22033" },
    { "^the JSON path .- must give a single item", "22034" },
    { "^no SQL/JSON item found", "22035" },
    { "^the JSON path item method .- can only be applied to a numeric value$", "22036" },
    { "^argument .- of the JSON path item method ", "22036" },
    { "^the JSON path item method ", "22036" },
    { "^JSON object does not contain key", "2203A" },
    { "^the JSON path member accessor ", "2203A" },
    { "^the JSON path wildcard array accessor ", "22039" },
    { "^the JSON path array accessor ", "22039" },
    { "^the JSON path .- must give a single scalar item$", "2203F" },
    { "^key value must be scalar", "22023" },
    { "^cannot use type .- in IS JSON", "42804" },
    { " cannot be matched$", "42804" },
    { "^column .- is of type .- but expression is of type ", "42804" },
    { "^%w.- must be .-, not type ", "42804" },
    { "^collations are not supported by type ", "42804" },
    { "is not a valid base type for a domain$", "42804" },
    { "^the source type of a distinct type is a built%-in one", "42804" },
    { "^type .- is of another database$", "42P17" },
    { "^a cast is ", "42P17" },
    { "^source data type and target data type are ", "42P17" },
    { "^cast function .- must ", "42P17" },
    { "^invalid input syntax for type", "22P02" },
    { "^invalid Unicode escape$", "22025" },
    { "does not match the datetime template", "22007" },
    { "^invalid datetime template", "22007" },
    { "^hour .- is invalid for the 12%-hour clock$", "22007" },
    { "by a datetime template$", "22007" },
    { "^Inf input to ", "22003" },
    { "^input to .- is not numeric$", "22023" },
    { "^the fraction argument to ", "22003" },
    { "^bad JSON path", "2203D" },
    { "^nextval: reached ", "2200H" }, -- sequence generator limit exceeded
    { "^setval: value ", "22003" },
    { " value %(.-%) c", "22023" }, -- a sequence's options
    { "^M%u%uVALUE %(", "22023" },
    { "^INCREMENT must not be zero$", "22023" },
    { "^CACHE %(", "22023" },
    { "^MERGE command cannot affect row a second time$", "21000" },
    { "takes a number of ", "22023" },
    { "^unknown isolation level", "22023" },
    -- 0A: not supported.
    { " is not supported", "0A000" },
    { " are not supported ", "0A000" },
    { "only on automatically updatable views$", "0A000" },
    { "^cannot %a+ column .- of view ", "0A000" },
    { "^cannot alter type of a column used ", "0A000" },
    -- 24, 25, 34, 3B, 3D, 3F: cursors, transactions, databases, schemas.
    { "^cursor .- does not exist$", "34000" },
    { "^cursor .- already exists$", "42P03" },
    { "^cursor .- is not positioned on a row$", "24000" },
    { "^cursor .- is already open$", "24000" },
    { "^cursor .- has the result sets of a procedure", "24000" },
    { "^prepared statement .- does not exist$", "26000" },
    { "^prepared statement .- already exists$", "42P05" },
    { "^invalid SQL statement identifier ", "30000" },
    { "^using clause does not match dynamic parameter", "07001" },
    { "^using clause required for dynamic parameters$", "07004" },
    { "^using clause does not match target specifications", "07002" },
    { "^using clause required for result fields", "07007" },
    { "^EXECUTE ... INTO takes one row", "21000" },
    { "^prepared statement .- is not a cursor specification$", "07005" },
    { "^restricted data type attribute violation", "07006" },
    { "^invalid descriptor count", "07008" },
    { "^invalid descriptor index", "07009" },
    { "^undefined DATA value", "0700C" },
    { "^invalid DATA target", "0700D" },
    { "^invalid LEVEL value", "0700E" },
    { "^invalid DATETIME_INTERVAL_CODE", "0700F" },
    { "^null value, no indicator parameter", "22002" },
    { "^error in assignment", "22005" },
    { "^invalid SQL descriptor name ", "33000" },
    { "^SQL descriptor area .- does not exist$", "33000" },
    { "^SQL descriptor area .- already exists$", "33000" },
    { "^EXECUTE or FETCH ... INTO DESCRIPTOR takes one row", "21000" },
    { "^cursor .- is not a received cursor", "42809" },
    { "^cursor .- is not open$", "24000" },
    { "^cursor .- is open: its prepared statement stays$", "24000" },
    { "^invalid cursor name ", "34000" },
    { "^ambiguous cursor name ", "3C000" },
    { "^wrong number of parameters for prepared statement ", "42601" },
    { "^inconsistent types deduced for parameter ", "42P08" },
    { "^the text of .- must be ", "42804" },
    { "^no result sets of procedure ", "0M000" },
    { "^no additional result sets returned", "02001" },
    { "^SENSITIVE needs a query of one table", "36001" }, -- request rejected
    { "^cursor .- is not FOR UPDATE OF column ", "42000" },
    { "^DECLARE INSENSITIVE CURSOR ", "42P11" },
    { "^cursor ", "55000" },
    { "^DECLARE CURSOR can only be used in transaction blocks$", "25P01" },
    { "^OPEN can only be used in transaction blocks$", "25P01" },
    { "^SET TRANSACTION sets the next transaction", "25001" },
    { "^cannot start a transaction within a transaction$", "25001" },
    { "no transaction is active$", "25P01" },
    { "in a read%-only transaction$", "25006" },
    { "^no such savepoint", "3B001" },
    { "^a procedure cannot RELEASE the savepoint that began the transaction$", "2D000" },
    { "^savepoints cannot be used in a procedure called by a trigger$", "2F003" },
    { "^no such database", "3D000" },
    { "^unknown database", "3D000" },
    { "^database .- already exists$", "42P04" },
    { "^cannot modify .- because it is a view$", "55000" },
    { "^cannot insert into view ", "55000" },
    { " may not be modified$", "55000" },
    { "^cross%-database references ", "0A000" },
    { "^invalid catalog name", "3D000" },
    { "^invalid schema name list specification", "0E000" },
    { "^invalid schema name", "3F000" },
    { "^invalid character set name", "2C000" },
    { "^invalid collation name", "2H000" },
    { "were given different values$", "27000" }, -- triggered data change violation
    { "^FINAL TABLE of .- changed the table again$", "27000" },
    { "^schema .- does not exist$", "3F000" },
    { "^schema .- already exists$", "42P06" },
    -- 2B: what depends on an object.
    { " depends? on it", "2BP01" },
    { " because other objects depend on ", "2BP01" },
    { "^cannot drop type .* has values of it$", "2BP01" },
    { " requires it", "2BP01" },
    { "^error in .- after drop column", "2BP01" },
    { "deferred foreign key violations are pending$", "55006" },
    { "has deferred UNIQUE violations$", "55006" },
    -- 42 (PostgreSQL's), and 55: objects not in the state asked for.
    { "constraint .- is not deferrable$", "42809" },
    { "^cannot alter enforceability of constraint", "42809" },
    { "^column .- is not a generated column$", "55000" },
    { "^materialized view .- has not been populated$", "55000" },
    { " is not yet defined in this session$", "55000" },
    { "does not accept RESPECT", "42809" },
    { "does not accept FROM FIRST", "42809" },
    { "^only input parameters can have default values$", "42P13" },
    { "^stack depth limit exceeded$", "54001" },
    { "^triggers nested too deep$", "54001" },
    { "more than one primary key$", "42P16" },
    { "^ON COMMIT can only be used on temporary tables$", "42P16" },
    { "^cannot insert a non%-DEFAULT value ", "428C9" },
    { "^cannot INSERT into generated column", "428C9" },
    { "^cannot UPDATE generated column", "428C9" },
    { "can only be updated to DEFAULT$", "428C9" },
    { "^no such table", "42P01" },
    { "^no such view", "42P01" },
    { "^relation .- does not exist", "42P01" },
    { "^no such column", "42703" },
    { "has no column named ", "42703" },
    { "^column .- does not exist", "42703" },
    { "^ambiguous column name", "42702" },
    { "^no such function", "42883" },
    { "^function .- does not exist$", "42883" },
    { "^procedure .- does not exist$", "42883" },
    { "^method .- does not exist$", "42883" },
    { "^method .- has no body: CREATE METHOD makes it$", "42883" },
    { "^type .- specifies no .*method ", "42883" },
    { "^no method has the specific name ", "42883" },
    { "^method .- already exists", "42723" },
    { "^method .- overrides no method of a supertype$", "42P13" },
    { "^method .- returns type ", "42P13" },
    { "^method .- names its parameter ", "42P13" },
    { "method .- must ", "42P13" },
    { "^most specific type mismatch", "2200G" },
    { "^type .- already has an ordering$", "42710" },
    { "^type .- has no ordering$", "42704" },
    { "^cannot create an ordering for type .-: .- orders it$", "2BP01" },
    { "^cannot replace function .-: the ordering of type .- made it$", "2BP01" },
    { "^ordering function ", "42P17" },
    { "ordering must be by MAP$", "42P17" },
    { "^type .- must have an ordering, as a supertype of ", "42P17" },
    { "^the ordering of type .- must be .-, as its supertype's$", "42P17" },
    { "^attribute .- is of type .-, which has no ordering$", "42P17" },
    { " cannot be used with type .-: its ordering is EQUALS ONLY$", "42883" },
    { " cannot be used with type .-: its ordering reads tables$", "42P17" },
    { "^an ordering is by a function of its type's database$", "42P17" },
    { "^type .- is no structured type$", "42809" },
    { "^operator does not exist", "42883" },
    { "^wrong number of arguments to ", "42883" },
    { " is not unique: ", "42725" },
    { "^parameter .- is given twice$", "42883" },
    { " has no parameter ", "42883" },
    { "^cannot cast type ", "42846" },
    { "^cannot subscript type ", "42804" },
    { "^cannot determine type of empty ", "42P18" },
    { "^collation mismatch between ", "42P21" },
    { "^could not determine which collation ", "42P22" },
    { "^null value in array target", "2200E" },
    { "^cannot set an array element to DEFAULT", "0A000" },
    { "^cannot set a field of a row to DEFAULT", "0A000" },
    { "^multiple assignments to same field", "42601" },
    { "^column .- not found in data type ", "42703" },
    { "^cannot assign to field ", "42804" },
    { " has no fields: it is no row$", "42809" },
    { "^malformed row literal", "22P02" },
    { "^field .- specified more than once$", "42701" },
    { "^attribute .- specified more than once$", "42701" },
    { "^null value substituted for mutator subject parameter$", "2202D" },
    { "^invalid target type specification", "0D000" },
    { " is final: it has no subtypes$", "42809" },
    { "^type .* is no subtype of ", "42809" },
    { " has no subtypes: it is no structured type$", "42809" },
    { "^a FINAL type cannot be NOT INSTANTIABLE$", "42P17" },
    { "^type .- has no methods$", "42809" },
    { "^the default of a column of a row type ", "42804" },
    { "^the source type of a distinct type is no row type ", "42804" },
    { "^parameter .- cannot be of a row type$", "42P13" },
    { "^array element error", "2202E" },
    { "^array data, right truncation", "2202F" },
    { "^ELEMENT%(%) of a multiset of ", "21000" },
    { " takes a multiset, not type ", "42804" },
    { " cannot be used with a multiset$", "42804" },
    { "^UNNEST of several collections takes arrays only$", "42804" },
    { "^an array cannot be compared with a multiset$", "42804" },
    { "^the elements of type .- cannot be compared: they are collections$", "42804" },
    { "^malformed array literal", "22P02" },
    { "^misuse of aggregate", "42803" },
    { "^misuse of nested window function ", "42P20" }, -- windowing error
    { "^no such ", "42704" },
    { " does not exist", "42704" },
    { "^could not find the JSON path variable", "42704" },
    { "^duplicate column name", "42701" },
    { "specified more than once$", "42701" },
    { "^function .- already exists$", "42723" },
    { "^procedure .- already exists$", "42723" },
    { "already exists", "42710" },
    { "^near ", "42601" },
    { "^multiple assignments to same column", "42601" },
    { " argument cannot follow named argument$", "42601" },
    -- Files and extensions.
    { "^could not connect to server", "08001" },
    { "^could not open file", "58P01" },
    { "^database or disk is full$", "53100" },
    { "^extension ", "58000" },
  },
}

---The SQLSTATE of an error of this code and message.
---@param code string
---@param message string
---@return string
function M.of(code, message)
  for _, rule in ipairs(RULES[code] or {}) do
    if message:find(rule[1]) then
      return rule[2]
    end
  end
  return CODES[code]
end

M.CODES, M.RULES = CODES, RULES -- for the specs

return M
