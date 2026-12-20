-- SQL/MED, the standard's way to foreign data, as PostgreSQL has it: a foreign-data wrapper
-- knows a kind of source, a server is one source, a user mapping says how a user reaches it.
-- They are kept in the database's .flatql/. (Foreign tables, which read through them, are
-- not done yet.)

-- flatql_fdw reads another flatql database; its validator is built in and checks options.
CREATE FOREIGN DATA WRAPPER flatql_fdw VALIDATOR flatql_fdw_validator;
CREATE SERVER archive FOREIGN DATA WRAPPER flatql_fdw OPTIONS (path '../archive');
CREATE USER MAPPING FOR PUBLIC SERVER archive;

SELECT srvname, srvfdw, srvoptions FROM flatql.foreign_servers;
-- srvname | srvfdw     | srvoptions
-- archive | flatql_fdw | {"path": "../archive"}

-- ALTER's options: ADD (the default), SET, DROP, in order.
ALTER SERVER archive OPTIONS (ADD updatable 'false', SET path '../old');
SELECT srvoptions FROM flatql.foreign_servers WHERE srvname = 'archive';
-- srvoptions
-- {"path": "../old", "updatable": "false"}

-- A wrapper without a validator takes any option.
CREATE FOREIGN DATA WRAPPER notes_fdw;
CREATE SERVER inbox TYPE 'mail' VERSION '1' FOREIGN DATA WRAPPER notes_fdw
  OPTIONS (folder 'INBOX');
CREATE USER MAPPING FOR CURRENT_USER SERVER inbox OPTIONS (account 'me');

SELECT fdwname, fdwvalidator FROM flatql.foreign_data_wrappers;
-- fdwname    | fdwvalidator
-- flatql_fdw | flatql_fdw_validator
-- notes_fdw  | NULL

SELECT * FROM flatql.user_mappings;
-- umuser       | srvname | umoptions
-- public       | archive | NULL
-- current_user | inbox   | {"account": "me"}

-- A server with a user mapping is dropped with CASCADE, which drops the mapping too.
DROP SERVER inbox CASCADE;
DROP FOREIGN DATA WRAPPER notes_fdw;
SELECT srvname FROM flatql.foreign_servers;
-- srvname
-- archive
