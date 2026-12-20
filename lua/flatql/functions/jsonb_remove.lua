-- jsonb_remove (json.c): json_remove's, JSON text where SQLite gives a JSONB blob
-- (flatql has no JSONB).
return require("flatql.functions.json_remove")
