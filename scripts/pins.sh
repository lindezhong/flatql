# Pinned versions of every development dependency, with the SHA-256 of each download.
# Sourced by scripts/bootstrap.sh (POSIX sh) and parsed by scripts/tools.lua (KEY=value
# lines only: no quotes, no spaces, no expansions). Bumping a version means updating its
# checksum in the same commit; `make deps` refuses a download whose checksum differs.

# Interpreters, built from source into deps/lua/<rt>/.
LUA51_VERSION=5.1.5
LUA51_URL=https://www.lua.org/ftp/lua-5.1.5.tar.gz
LUA51_SHA256=2640fc56a795f29d28ef15e13c34a47e223960b0240e8cb0a82d9b0738695333
LUA54_VERSION=5.4.9
LUA54_URL=https://www.lua.org/ftp/lua-5.4.9.tar.gz
LUA54_SHA256=2335b6c582a52654f94612bf10d2f4672805d05329aa6568b1d8cd9e5c6fb8e6
# LuaJIT has no release tarballs: a commit of the upstream v2.1 branch.
LUAJIT_GIT=https://github.com/LuaJIT/LuaJIT.git
LUAJIT_COMMIT=b82d612fe6d4d9901e63cb9fb9d7ddd201b03180

# LuaRocks, one install per interpreter (deps/rocks/<rt>/).
LUAROCKS_VERSION=3.12.2
LUAROCKS_URL=https://luarocks.github.io/luarocks/releases/luarocks-3.12.2.tar.gz
LUAROCKS_SHA256=b0e0c85205841ddd7be485f53d6125766d18a81d226588d2366931e9a1484492

# Rocks, installed with each interpreter's LuaRocks (versions pinned; luarocks.org).
BUSTED_VERSION=2.2.0-1
LUACHECK_VERSION=1.2.0-1

# Prebuilt binaries.
STYLUA_VERSION=2.6.0
STYLUA_URL_LINUX_X64=https://github.com/JohnnyMorganz/StyLua/releases/download/v2.6.0/stylua-linux-x86_64-musl.zip
STYLUA_SHA256_LINUX_X64=48ee7db28346f96f4bd545e190ab080a88a7b5a664e97649cf5d5c60426f402d
STYLUA_URL_LINUX_ARM64=https://github.com/JohnnyMorganz/StyLua/releases/download/v2.6.0/stylua-linux-aarch64-musl.zip
STYLUA_SHA256_LINUX_ARM64=278495597e3827417f3af7b9ad38011ad4a5ec725503553160ab69b7301059bb
STYLUA_URL_MACOS_X64=https://github.com/JohnnyMorganz/StyLua/releases/download/v2.6.0/stylua-macos-x86_64.zip
STYLUA_SHA256_MACOS_X64=90779aa873837b2dff8eb3361bd27950303914c24265a59cae0a0d0629d71585
STYLUA_URL_MACOS_ARM64=https://github.com/JohnnyMorganz/StyLua/releases/download/v2.6.0/stylua-macos-aarch64.zip
STYLUA_SHA256_MACOS_ARM64=dab9b66d340ca5ffc8225211f1dcf89b84783e09b8cbec8c518497eba81f3c42
LUALS_VERSION=3.19.2
LUALS_URL_LINUX_X64=https://github.com/LuaLS/lua-language-server/releases/download/3.19.2/lua-language-server-3.19.2-linux-x64.tar.gz
LUALS_SHA256_LINUX_X64=93ad326b10f6c00911dd8c450fa098332dbd8f9f45d1052f5636a2d54479b947
LUALS_URL_LINUX_ARM64=https://github.com/LuaLS/lua-language-server/releases/download/3.19.2/lua-language-server-3.19.2-linux-arm64.tar.gz
LUALS_SHA256_LINUX_ARM64=17b8e401a874440adeb649e5024c364f2bb9d15156c74a40e56d1ae9a1b2e4f2
LUALS_URL_MACOS_X64=https://github.com/LuaLS/lua-language-server/releases/download/3.19.2/lua-language-server-3.19.2-darwin-x64.tar.gz
LUALS_SHA256_MACOS_X64=6f2174ece5ec63bcd9d5b22b2c902445c1cd9045fafe48c62602448ebf4c09cc
LUALS_URL_MACOS_ARM64=https://github.com/LuaLS/lua-language-server/releases/download/3.19.2/lua-language-server-3.19.2-darwin-arm64.tar.gz
LUALS_SHA256_MACOS_ARM64=79149584320a23bd5fcd5bc31f47a1975acd8a4560a0e89036bb1016fa61687f

# The Unicode Character Database, only to write lua/flatql/unicode.lua and normalize.lua
# (scripts/unicode.lua, by hand): the version of PostgreSQL's source tree.
UNICODE_VERSION=17.0.0
UNICODE_DATA_URL=https://www.unicode.org/Public/17.0.0/ucd/UnicodeData.txt
UNICODE_DATA_SHA256=2e1efc1dcb59c575eedf5ccae60f95229f706ee6d031835247d843c11d96470c
UNICODE_BLOCKS_URL=https://www.unicode.org/Public/17.0.0/ucd/Blocks.txt
UNICODE_BLOCKS_SHA256=c0edefaf1a19771e830a82735472716af6bf3c3975f6c2a23ffbe2580fbbcb15
UNICODE_SPECIAL_URL=https://www.unicode.org/Public/17.0.0/ucd/SpecialCasing.txt
UNICODE_SPECIAL_SHA256=efc25faf19de21b92c1194c111c932e03d2a5eaf18194e33f1156e96de4c9588
UNICODE_DERIVED_URL=https://www.unicode.org/Public/17.0.0/ucd/DerivedCoreProperties.txt
UNICODE_DERIVED_SHA256=24c7fed1195c482faaefd5c1e7eb821c5ee1fb6de07ecdbaa64b56a99da22c08
UNICODE_EXCLUSIONS_URL=https://www.unicode.org/Public/17.0.0/ucd/CompositionExclusions.txt
UNICODE_EXCLUSIONS_SHA256=2f239196ef3b5b61db5cc476e9bd80f534d15aa1b74e1be1dea5d042a344c85f

# SQLite, only to compute the reference results of `make golden` (deps-golden): the
# canonical source, as UPDATE / DELETE ... LIMIT needs a parser generated with it (the
# amalgamation's is not). Its files are those of the tag version-3.54.1 of SQLite's
# repository (with compat/ besides); this is the archive's SHA-256.
SQLITE_VERSION=3.54.1
SQLITE_URL=https://sqlite.org/2026/sqlite-src-3540100.zip
SQLITE_SHA256=387e7f6cad4797b17848c07d453dc6606917bb356a6cfe5a3abafd38c240c71b

# PostgreSQL, only to compute the reference results of the SQL standard's tests
# (spec/standard/) in `make golden` (deps-golden), run in single-user mode: no server, no
# socket. Its release archives no longer hold the generated parser, so building it needs
# bison and flex, which need m4: the three are built first, into deps/build/ only. So is
# libxml2, a static library, without which PostgreSQL refuses SQL/XML.
M4_VERSION=1.4.21
M4_URL=https://ftp.gnu.org/gnu/m4/m4-1.4.21.tar.gz
M4_SHA256=38ae59f7a30bf9c108193cc5c25fbb06014f21e230c7ede2eff614f7b7c37ed8
BISON_VERSION=3.8.2
BISON_URL=https://ftp.gnu.org/gnu/bison/bison-3.8.2.tar.gz
BISON_SHA256=06c9e13bdf7eb24d4ceb6b59205a4f67c2c7e7213119644430fe82fbd14a0abb
FLEX_VERSION=2.7.24
FLEX_URL=https://github.com/westes/flex/releases/download/v2.7.24/flex-2.7.24.tar.gz
FLEX_SHA256=d680ebfea5d955693cc0a61076962cac547403d79c041208677c4a98ffee749b
LIBXML2_VERSION=2.15.4
LIBXML2_URL=https://download.gnome.org/sources/libxml2/2.15/libxml2-2.15.4.tar.xz
LIBXML2_SHA256=98087fd181d9070724f3fbc65c7377db03038eb92bd882374daff44940138821
POSTGRES_VERSION=19.0
POSTGRES_URL=https://ftp.postgresql.org/pub/source/v19.0/postgresql-19.0.tar.gz
POSTGRES_SHA256=763a0da85d78278db309b7fdc63dc7f980b256507a97384f074a6c78dd6d926a

# sqllogictest's test files, for `make slt` only (reported, not part of `make test`). Its
# home (sqlite.org/sqllogictest, a Fossil repository) refuses scripted downloads, so this
# is a commit of a Git mirror kept in sync with it; the checksum fixes the content. Its
# test/ was checked identical, file by file, to the official check-in ab599cbdd0 (trunk,
# 2026-10-07 13:13:26 UTC) of the Fossil repository.
SLT_COMMIT=c93ac416f05635ff5cc490009add936d9753d01d
SLT_URL=https://github.com/gregrahn/sqllogictest/archive/c93ac416f05635ff5cc490009add936d9753d01d.tar.gz
SLT_SHA256=0b02c1f4ab85a6c3fc69ace07bb05d24a2b256b99503f78700b2832fb1296b80

# llvm-mingw, for `make deps-wine` only: it cross-compiles LuaJIT (the commit above) to a
# Windows x64 luajit.exe, which `make test-wine` runs under Wine to test fs/ffi_windows.
# The macOS build is universal.
LLVM_MINGW_VERSION=20261117
LLVM_MINGW_URL_LINUX_X64=https://github.com/mstorsjo/llvm-mingw/releases/download/20261117/llvm-mingw-20261117-ucrt-ubuntu-22.04-x86_64.tar.xz
LLVM_MINGW_SHA256_LINUX_X64=e7a15a49a2ea95e9f3d8a9d0cfabe5052a4b10fb4777cc54de5a8c27b64bb701
LLVM_MINGW_URL_LINUX_ARM64=https://github.com/mstorsjo/llvm-mingw/releases/download/20261117/llvm-mingw-20261117-ucrt-ubuntu-22.04-aarch64.tar.xz
LLVM_MINGW_SHA256_LINUX_ARM64=6d9442ead9ace3b3e4c3389bfef69f93f873305e0705e6cc60978ac895320872
LLVM_MINGW_URL_MACOS_X64=https://github.com/mstorsjo/llvm-mingw/releases/download/20261117/llvm-mingw-20261117-ucrt-macos-universal.tar.xz
LLVM_MINGW_SHA256_MACOS_X64=98d340bbb8d46b09ad6886ffba88bd9d5415e131c316de48e6bd7647377446aa
LLVM_MINGW_URL_MACOS_ARM64=https://github.com/mstorsjo/llvm-mingw/releases/download/20261117/llvm-mingw-20261117-ucrt-macos-universal.tar.xz
LLVM_MINGW_SHA256_MACOS_ARM64=98d340bbb8d46b09ad6886ffba88bd9d5415e131c316de48e6bd7647377446aa

# Test data for the specs (make deps-test, run by make test): JSONTestSuite's parsing cases
# for the JSON codec (deps/test/JSONTestSuite/test_parsing/).
JSONTESTSUITE_COMMIT=1ef36fa01286573e846ac449e8683f8833c5b26a
JSONTESTSUITE_URL=https://github.com/nst/JSONTestSuite/archive/1ef36fa01286573e846ac449e8683f8833c5b26a.tar.gz
JSONTESTSUITE_SHA256=32ab2fb37cc26679dbd9164dbb7053bcef10134643d53cb0cef45de7680dcdcc

# Workbooks real Excel saved (2007 to 365), from Apache POI's test data (deps/test/xlsx/), for the
# specs and `make test-xlsx`.
POI_XLSX_URL=https://raw.githubusercontent.com/apache/poi/REL_5_4_1/test-data/spreadsheet
POI_XLSX_SHA256_DataValidationEvaluations=ea5706d9afc031a8c2afef880559483bad30ab2c18e2857aca5f3cfaa74decf4
POI_XLSX_SHA256_ExcelTables=1e43011440eb39000d1751abaf9ded42d37b26f91b4f586a94bf91ce8ecbe9e5
POI_XLSX_SHA256_SimpleWithComments=d7d337b3436e863487d26439a57ef749950c599862325d7bce7e830acf1df0ba
POI_XLSX_SHA256_StructuredReferences=a746e336176f8157c50a0a3b017c4633b7b1d546bd1b8af0f8165a48d1bacc56
POI_XLSX_SHA256_TablesWithDifferentHeaders=bf6ac00bcc85e46c38eec0e643727fc8d3e55b2cc7c8e37e5972fa9f1c1373be
POI_XLSX_SHA256_WithChart=51f27aabf7417f5aaa0542857b6bb56a92d4afbabdc5c63f084c06f92b67429d
POI_XLSX_SHA256_WithVariousData=1440a832bb810c09687d3498b841782964b0b697e9242428fed1072ab22d078a
POI_XLSX_SHA256_tableStyle=494f76f9c9fa63f1980b7a250bbfcf6f8df7fb0b1cd5528307deef1b0b5b6cb8

# Microsoft's Open XML SDK (NuGet), for `make deps-xlsx` only: scripts/xlsxcheck/, the validator
# `make test-xlsx` runs on the workbooks flatql writes. Building it needs the .NET 10 SDK.
OPENXML_VERSION=3.5.1
