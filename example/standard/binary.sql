-- Binary strings (the standard's T021 to T024, T047, T048): joined with ||, trimmed of zero
-- bytes, searched with LIKE byte by byte.

SELECT x'0a0b' || x'0c' AS joined,
  trim(TRAILING FROM x'0a0b0000') AS trimmed,
  position(x'0b' IN x'0a0b0c') AS at;
-- joined    | trimmed | at
-- x'0A0B0C' | x'0A0B' | 2

-- A long one in parts, one to a line, with spaces between the bytes.
SELECT octet_length(
  x'89 50 4e 47 0d 0a 1a 0a'
   '00 00 00 0d 49 48 44 52') AS bytes;
-- bytes
-- 16

-- A PNG file starts with these eight bytes: % is any bytes, _ one.
SELECT x'89504e470d0a1a0a00000d' LIKE x'89504e470d0a1a0a' || x'25' AS png;
-- png
-- 1

-- BINARY(n) fills a shorter value with zero bytes, VARBINARY(n) keeps it as it is.
SELECT CAST(x'0a' AS BINARY(4)) AS fixed, CAST(x'0a' AS VARBINARY(4)) AS varying,
  CAST(x'0a0b0c' AS VARBINARY(2)) AS cut;
-- fixed       | varying | cut
-- x'0A000000' | x'0A'   | x'0A0B'
