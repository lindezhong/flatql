-- jsonb_insert (json.c): json_insert's, JSON text where SQLite gives a JSONB blob
-- (flatql has no JSONB).
return require("flatql.functions.json_insert")
