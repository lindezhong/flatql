-- Indexes: kept in memory, built from the rows when a table is first read, used by queries
-- whose WHERE or ORDER BY they fit. They never change a result, only how fast it comes.

CREATE TABLE events (id INTEGER PRIMARY KEY, kind TEXT, at INTEGER, who TEXT);

INSERT INTO events (kind, at, who) VALUES
  ('login', 100, 'ada'), ('view', 105, 'ada'), ('login', 110, 'Grace'),
  ('view', 120, 'grace'), ('logout', 130, 'ada'), ('view', 140, 'linus');

-- An ordered index (the default) on two columns: equality on the first, a range on the
-- second, and ORDER BY in its order without a sort.
CREATE INDEX events_kind_at ON events (kind, at);

SELECT id, at FROM events WHERE kind = 'view' AND at >= 110 ORDER BY kind, at;
-- id | at
-- 4  | 120
-- 6  | 140

-- An expression index, a hash index (equality only) and a partial index.
CREATE INDEX events_who ON events (lower(who));
CREATE INDEX events_kind ON events USING hash (kind);
CREATE INDEX events_late ON events (at) WHERE at > 120;

SELECT id, who FROM events WHERE lower(who) = 'grace';
-- id | who
-- 3  | Grace
-- 4  | grace

SELECT max(at) FROM events WHERE kind IN ('login', 'logout');
-- max(at)
-- 130

-- events_kind_at, events_kind and events_who all fit this WHERE alike (one term equal):
-- each counts its rows for these values, and the fewest is read (events_who: 1 row, not 3).
SELECT id FROM events WHERE kind = 'view' AND lower(who) = 'linus';
-- id
-- 6

-- ANALYZE has no statistics to gather: the counting above is done when a query runs.
ANALYZE events;

-- INDEXED BY names the index a query must use; NOT INDEXED reads every row.
SELECT id FROM events INDEXED BY events_late WHERE at > 120 AND at < 135;
-- id
-- 5

-- events_late holds the rows with at > 120 only: a WHERE that does not say so cannot use it.
SELECT id FROM events INDEXED BY events_late WHERE at > 100;
-- error: no query solution

SELECT count(*) FROM events NOT INDEXED WHERE kind = 'view';
-- count(*)
-- 3

-- A UNIQUE index is a constraint: every write checks it, and UPSERT may name it.
CREATE UNIQUE INDEX events_once ON events (kind, who COLLATE NOCASE) WHERE kind = 'login';

INSERT INTO events (kind, at, who) VALUES ('login', 150, 'ADA');
-- error: UNIQUE constraint failed: events.kind, events.who

INSERT INTO events (kind, at, who) VALUES ('login', 150, 'ADA')
ON CONFLICT (kind, who COLLATE NOCASE) WHERE kind = 'login' DO UPDATE SET at = excluded.at
RETURNING id, at;
-- id | at
-- 1  | 150
