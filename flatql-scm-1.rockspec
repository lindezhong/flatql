-- LuaRocks package of the development version. The library is pure Lua with no
-- dependencies (lfs is used when installed, never required).
rockspec_format = "3.0"
package = "flatql"
version = "scm-1"
source = {
  url = "git+https://github.com/lindezhong/flatql.git",
}
description = {
  summary = "A pure-Lua, SQLite-like embedded SQL engine over JSON, CSV and YAML files.",
  detailed = [[
flatql is an embedded SQL engine written in pure Lua (5.1-5.4, LuaJIT) with no C
dependency. Its tables are human-readable JSON, CSV and YAML files, edited in place
without losing their layout or comments. It is both a library (require("flatql")) and a
sqlite3-like command line (flatql).
]],
  homepage = "https://github.com/lindezhong/flatql",
  license = "MIT",
}
dependencies = {
  "lua >= 5.1",
}
build = {
  type = "builtin",
  modules = {
    ["flatql"] = "lua/flatql/init.lua",
    ["flatql.cli"] = "lua/flatql/cli.lua",
  },
  install = {
    bin = { "bin/flatql" },
  },
}
