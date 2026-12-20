-- jsonb_array_insert (json.c): json_array_insert's, JSON text where SQLite gives a JSONB blob
-- (flatql has no JSONB).
return require("flatql.functions.json_array_insert")
