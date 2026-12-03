-- LuaRocks package of flatql 0.0.1, the first release (phase 1): pure Lua with no
-- dependencies (lfs is used when installed, never required). Published from the tag
-- v0.0.1; its modules are the scm rockspec's (spec/meta/rockspec_spec.lua).
rockspec_format = "3.0"
package = "flatql"
version = "0.0.1-1"
source = {
  url = "git+https://github.com/lindezhong/flatql.git",
  tag = "v0.0.1",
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
    ["flatql.aggregates.avg"] = "lua/flatql/aggregates/avg.lua",
    ["flatql.aggregates.count"] = "lua/flatql/aggregates/count.lua",
    ["flatql.aggregates.group_concat"] = "lua/flatql/aggregates/group_concat.lua",
    ["flatql.aggregates.max"] = "lua/flatql/aggregates/max.lua",
    ["flatql.aggregates.min"] = "lua/flatql/aggregates/min.lua",
    ["flatql.aggregates.string_agg"] = "lua/flatql/aggregates/string_agg.lua",
    ["flatql.aggregates.sum"] = "lua/flatql/aggregates/sum.lua",
    ["flatql.aggregates.total"] = "lua/flatql/aggregates/total.lua",
    ["flatql.bigint"] = "lua/flatql/bigint.lua",
    ["flatql.catalog"] = "lua/flatql/catalog.lua",
    ["flatql.cli"] = "lua/flatql/cli.lua",
    ["flatql.cli.modes.csv"] = "lua/flatql/cli/modes/csv.lua",
    ["flatql.cli.modes.json"] = "lua/flatql/cli/modes/json.lua",
    ["flatql.cli.modes.line"] = "lua/flatql/cli/modes/line.lua",
    ["flatql.cli.modes.list"] = "lua/flatql/cli/modes/list.lua",
    ["flatql.cli.modes.table"] = "lua/flatql/cli/modes/table.lua",
    ["flatql.cli.modes.yaml"] = "lua/flatql/cli/modes/yaml.lua",
    ["flatql.codec.cst"] = "lua/flatql/codec/cst.lua",
    ["flatql.codec.csv"] = "lua/flatql/codec/csv.lua",
    ["flatql.codec.json"] = "lua/flatql/codec/json.lua",
    ["flatql.codec.text"] = "lua/flatql/codec/text.lua",
    ["flatql.codec.yaml"] = "lua/flatql/codec/yaml.lua",
    ["flatql.collations.binary"] = "lua/flatql/collations/binary.lua",
    ["flatql.collations.nocase"] = "lua/flatql/collations/nocase.lua",
    ["flatql.collations.rtrim"] = "lua/flatql/collations/rtrim.lua",
    ["flatql.commit"] = "lua/flatql/commit.lua",
    ["flatql.complete"] = "lua/flatql/complete.lua",
    ["flatql.databases"] = "lua/flatql/databases.lua",
    ["flatql.error"] = "lua/flatql/error.lua",
    ["flatql.executor"] = "lua/flatql/executor.lua",
    ["flatql.formats.csv"] = "lua/flatql/formats/csv/init.lua",
    ["flatql.formats.json"] = "lua/flatql/formats/json/init.lua",
    ["flatql.formats.jsonc"] = "lua/flatql/formats/jsonc/init.lua",
    ["flatql.formats.yaml"] = "lua/flatql/formats/yaml/init.lua",
    ["flatql.formats.yml"] = "lua/flatql/formats/yml/init.lua",
    ["flatql.fs"] = "lua/flatql/fs/init.lua",
    ["flatql.fs.ffi_posix"] = "lua/flatql/fs/ffi_posix.lua",
    ["flatql.fs.ffi_windows"] = "lua/flatql/fs/ffi_windows.lua",
    ["flatql.fs.lfs"] = "lua/flatql/fs/lfs.lua",
    ["flatql.fs.lockfile"] = "lua/flatql/fs/lockfile.lua",
    ["flatql.fs.stdlib"] = "lua/flatql/fs/stdlib.lua",
    ["flatql.functions.abs"] = "lua/flatql/functions/abs.lua",
    ["flatql.functions.char"] = "lua/flatql/functions/char.lua",
    ["flatql.functions.coalesce"] = "lua/flatql/functions/coalesce.lua",
    ["flatql.functions.hex"] = "lua/flatql/functions/hex.lua",
    ["flatql.functions.ifnull"] = "lua/flatql/functions/ifnull.lua",
    ["flatql.functions.instr"] = "lua/flatql/functions/instr.lua",
    ["flatql.functions.length"] = "lua/flatql/functions/length.lua",
    ["flatql.functions.lower"] = "lua/flatql/functions/lower.lua",
    ["flatql.functions.ltrim"] = "lua/flatql/functions/ltrim.lua",
    ["flatql.functions.max"] = "lua/flatql/functions/max.lua",
    ["flatql.functions.min"] = "lua/flatql/functions/min.lua",
    ["flatql.functions.nullif"] = "lua/flatql/functions/nullif.lua",
    ["flatql.functions.octet_length"] = "lua/flatql/functions/octet_length.lua",
    ["flatql.functions.replace"] = "lua/flatql/functions/replace.lua",
    ["flatql.functions.round"] = "lua/flatql/functions/round.lua",
    ["flatql.functions.rtrim"] = "lua/flatql/functions/rtrim.lua",
    ["flatql.functions.substr"] = "lua/flatql/functions/substr.lua",
    ["flatql.functions.substring"] = "lua/flatql/functions/substring.lua",
    ["flatql.functions.trim"] = "lua/flatql/functions/trim.lua",
    ["flatql.functions.typeof"] = "lua/flatql/functions/typeof.lua",
    ["flatql.functions.unicode"] = "lua/flatql/functions/unicode.lua",
    ["flatql.functions.upper"] = "lua/flatql/functions/upper.lua",
    ["flatql.jsonvalue"] = "lua/flatql/jsonvalue.lua",
    ["flatql.lexer"] = "lua/flatql/lexer.lua",
    ["flatql.meta"] = "lua/flatql/meta.lua",
    ["flatql.parser"] = "lua/flatql/parser.lua",
    ["flatql.pattern"] = "lua/flatql/pattern.lua",
    ["flatql.planner"] = "lua/flatql/planner.lua",
    ["flatql.realm"] = "lua/flatql/realm.lua",
    ["flatql.sort"] = "lua/flatql/sort.lua",
    ["flatql.storage"] = "lua/flatql/storage/init.lua",
    ["flatql.storage.base64"] = "lua/flatql/storage/base64.lua",
    ["flatql.txn"] = "lua/flatql/txn.lua",
    ["flatql.types"] = "lua/flatql/types.lua",
    ["flatql.utf8util"] = "lua/flatql/utf8util.lua",
  },
  install = {
    bin = { "bin/flatql" },
  },
}
