-- The math functions: rounding, logarithms and powers, trigonometry; NULL for what is not
-- a number.

SELECT ceil(2.1), floor(-2.1), trunc(-2.7), ceil(5), typeof(ceil(5)), ceil('3.5');
-- ceil(2.1) | floor(-2.1) | trunc(-2.7) | ceil(5) | typeof(ceil(5)) | ceil('3.5')
-- 3         | -3          | -2          | 5       | integer         | 4.0

SELECT ln(1), log(1000), log10(0.01), log2(1024), log(2, 8), exp(0);
-- ln(1) | log(1000) | log10(0.01) | log2(1024) | log(2, 8) | exp(0)
-- 0.0   | 3.0       | -2.0        | 10.0       | 3.0       | 1.0

SELECT pow(2, 10), power(9, 0.5), sqrt(2) * sqrt(2) = 2, round(sqrt(2), 6), mod(7.5, 2);
-- pow(2, 10) | power(9, 0.5) | sqrt(2) * sqrt(2) = 2 | round(sqrt(2), 6) | mod(7.5, 2)
-- 1024.0     | 3.0           | 0                     | 1.414214          | 1.5

SELECT pi(), degrees(pi() / 2), radians(180) = pi(), round(sin(radians(30)), 12);
-- pi()               | degrees(pi() / 2) | radians(180) = pi() | round(sin(radians(30)), 12)
-- 3.1415926535897931 | 90.0              | 1                   | 0.5

SELECT round(degrees(atan2(1, 1)), 6), round(degrees(acos(0.5)), 6), tanh(100);
-- round(degrees(atan2(1, 1)), 6) | round(degrees(acos(0.5)), 6) | tanh(100)
-- 45.0                           | 60.0                         | 1.0

-- The other trigonometric and hyperbolic functions; an inverse gives the argument back
-- (rounded: the last digit may differ from one C library to another).
SELECT ceiling(1.5), cos(0), round(tan(pi() / 4), 12), round(asin(1) * 2 - pi(), 12),
  round(atan(1) * 4 - pi(), 12);
-- ceiling(1.5) | cos(0) | round(tan(pi() / 4), 12) | round(asin(1) * 2 - pi(), 12) | round(atan(1) * 4 - pi(), 12)
-- 2            | 1.0    | 1.0                      | 0.0                           | 0.0

SELECT round(sinh(1), 6), round(cosh(1), 6), round(asinh(sinh(1)), 12),
  round(acosh(cosh(2)), 12), round(atanh(tanh(0.5)), 12);
-- round(sinh(1), 6) | round(cosh(1), 6) | round(asinh(sinh(1)), 12) | round(acosh(cosh(2)), 12) | round(atanh(tanh(0.5)), 12)
-- 1.175201          | 1.543081          | 1.0                       | 2.0                       | 0.5

SELECT sqrt(NULL), ceil('abc'), pow(NULL, 2), mod(5, nullif(0, 0));
-- sqrt(NULL) | ceil('abc') | pow(NULL, 2) | mod(5, nullif(0, 0))
-- NULL       | NULL        | NULL         | NULL

-- An argument a function is not defined for, or a zero divisor, is an error.
SELECT sqrt(-1);
-- error: cannot take square root of a negative number
SELECT 1 / 0;
-- error: division by zero

CREATE TABLE points (name TEXT, x REAL, y REAL);
INSERT INTO points VALUES ('a', 3, 4), ('b', -1, 1), ('c', 0, -2);

SELECT name, sqrt(pow(x, 2) + pow(y, 2)) AS distance, round(degrees(atan2(y, x)), 1) AS angle
FROM points ORDER BY distance;
-- name | distance           | angle
-- b    | 1.4142135623730951 | 135.0
-- c    | 2.0                | -90.0
-- a    | 5.0                | 53.1
