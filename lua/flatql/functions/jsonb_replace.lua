-- jsonb_replace (json.c): json_replace's, JSON text where SQLite gives a JSONB blob
-- (flatql has no JSONB).
return require("flatql.functions.json_replace")
