-- normalize(X) (the standard's NORMALIZE, T061): a text in Unicode's normal form C (normalize.lua).
-- The forms with a syntax of their own, NORMALIZE(X, NFD) and X IS NFC NORMALIZED, are in
-- stdfunctions.lua.
return {
  nargs = 1,
  deterministic = true,
  returns_null_on_null = true,
  fn = function(cx, x)
    return require("flatql.stdfunctions").normalize.fn(cx, x, "nfc")
  end,
}
