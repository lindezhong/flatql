-- Dates and times: PostgreSQL's DATE, TIME [WITH TIME ZONE], TIMESTAMP, TIMESTAMPTZ and
-- INTERVAL, exact, shown in UTC until SET TIME ZONE says another offset (there is no time zone
-- database).

CREATE TABLE trips (name TEXT, day DATE, departs TIMESTAMPTZ, duration INTERVAL);
INSERT INTO trips VALUES ('north', '2024-01-31', '2024-01-31 08:00+08', '2 hours 30 minutes');
INSERT INTO trips VALUES ('south', '2024-02-28', '2024-02-28T21:15:00Z', '1 day 3 hours');
SELECT name, day, departs, departs + duration AS arrives, typeof(day) FROM trips;
-- name  | day        | departs                | arrives                | typeof(day)
-- north | 2024-01-31 | 2024-01-31 00:00:00+00 | 2024-01-31 02:30:00+00 | date
-- south | 2024-02-28 | 2024-02-28 21:15:00+00 | 2024-03-01 00:15:00+00 | date

-- Text beside a date reads as one; dates subtract to days, add a month on the calendar.
SELECT name, day - DATE '2024-01-01' AS day_of_year, day + INTERVAL '1 month' AS next
  FROM trips WHERE day >= '2024-02-01';
-- name  | day_of_year | next
-- south | 58          | 2024-03-28 00:00:00

-- Intervals: sums and averages stay intervals; a month is 30 days when compared.
SELECT sum(duration), avg(duration), max(duration) > INTERVAL '1 day' FROM trips;
-- sum(duration)  | avg(duration) | max(duration) > INTERVAL '1 day'
-- 1 day 05:30:00 | 14:45:00      | 1

-- What does not fit is refused; CAST and operators say it in PostgreSQL's words.
INSERT INTO trips (name, day) VALUES ('east', '2024-02-30');
-- error: cannot store TEXT value in DATE column trips.day
SELECT DATE '2024-01-01' + DATE '2024-01-02';
-- error: operator does not exist: date + date
SELECT TIMESTAMPTZ '2024-01-31 08:00 Asia/Tokyo';
-- error: time zone "Asia/Tokyo" not recognized

-- SQLite's date functions are still there, giving text, and read these values as text.
SELECT strftime('%Y week %W', day), date(departs, '+1 day') FROM trips;
-- strftime('%Y week %W', day) | date(departs, '+1 day')
-- 2024 week 05                | 2024-02-01
-- 2024 week 09                | 2024-02-29

-- PostgreSQL's functions: fields, truncation, calendar differences, made values, zones.
SELECT name, EXTRACT(dow FROM day) AS dow, date_trunc('month', departs) AS month,
  age(DATE '2024-03-01', day) AS until_march FROM trips;
-- name  | dow | month                  | until_march
-- north | 3   | 2024-01-01 00:00:00+00 | 1 mon 1 day
-- south | 3   | 2024-02-01 00:00:00+00 | 2 days
SELECT make_date(2024, 2, 29), make_interval(0, 0, 1, 2), justify_hours(INTERVAL '50 hours');
-- make_date(2024, 2, 29) | make_interval(0, 0, 1, 2) | justify_hours(INTERVAL '50 hours')
-- 2024-02-29             | 9 days                    | 2 days 02:00:00

-- AT TIME ZONE: an interval's sign is ISO's (east); text is POSIX's ('+08' is UTC-8).
SELECT departs AT TIME ZONE INTERVAL '+08:00' AS beijing, departs AT TIME ZONE '+08' AS posix
  FROM trips WHERE name = 'north';
-- beijing             | posix
-- 2024-01-31 08:00:00 | 2024-01-30 16:00:00

-- The session's time zone: text without an offset is in it, and what is shown.
SET TIME ZONE INTERVAL '+09:00' HOUR TO MINUTE;
SELECT name, departs, CAST(departs AS DATE) AS local_day FROM trips;
-- name  | departs                | local_day
-- north | 2024-01-31 09:00:00+09 | 2024-01-31
-- south | 2024-02-29 06:15:00+09 | 2024-02-29
SELECT TIME WITH TIME ZONE '23:00+05:30' + INTERVAL '2' HOUR AS later,
  TIME WITH TIME ZONE '10:00+05:30' AT LOCAL AS here;
-- later          | here
-- 01:00:00+05:30 | 13:30:00+09
SET TIME ZONE LOCAL;

-- CAST ... FORMAT, the standard's: a text read by a template, a date written by one.
SELECT CAST('31.01.2024' AS DATE FORMAT 'DD.MM.YYYY') AS read,
  CAST(day AS VARCHAR(10) FORMAT 'DD/MM/YY') AS written,
  CAST(departs AS VARCHAR(20) FORMAT 'HH12:MI P.M.') AS clock FROM trips;
-- read       | written  | clock
-- 2024-01-31 | 31/01/24 | 12:00 A.M.
-- 2024-01-31 | 28/02/24 | 09:15 P.M.
