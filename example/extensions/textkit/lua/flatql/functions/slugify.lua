-- slugify(text): a text as a URL slug.
local text = require("textkit.text")

return {
  nargs = 1,
  deterministic = true, -- may be used in a CHECK, a DEFAULT, a view
  returns_null_on_null = true,
  fn = function(ctx, s)
    return text.slug(ctx.types.totext(s))
  end,
}
