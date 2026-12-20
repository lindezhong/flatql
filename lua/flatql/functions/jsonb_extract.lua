-- jsonb_extract (json.c): json_extract's, JSON text where SQLite gives a JSONB blob
-- (flatql has no JSONB).
return require("flatql.functions.json_extract")
