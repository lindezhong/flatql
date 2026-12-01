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

# SQLite, only to compute the reference results of `make golden` (deps-golden). The
# release's published hash is SHA3-256 (92281c86...28e30); this is the same file's SHA-256.
SQLITE_VERSION=3.54.1
SQLITE_URL=https://sqlite.org/2026/sqlite-amalgamation-3540100.zip
SQLITE_SHA256=0a9c8e34352dad46006aa82836d5383bff9dc6bc9ce5a60553c05aa30e6ad1f9

# sqllogictest's test files, for `make slt` only (reported, not part of `make test`). Its
# home (sqlite.org/sqllogictest, a Fossil repository) refuses scripted downloads, so this
# is a commit of a Git mirror kept in sync with it; the checksum fixes the content. Its
# test/ was checked identical, file by file, to the official check-in ab599cbdd0 (trunk,
# 2026-10-07 13:13:26 UTC) of the Fossil repository.
SLT_COMMIT=c93ac416f05635ff5cc490009add936d9753d01d
SLT_URL=https://github.com/gregrahn/sqllogictest/archive/c93ac416f05635ff5cc490009add936d9753d01d.tar.gz
SLT_SHA256=0b02c1f4ab85a6c3fc69ace07bb05d24a2b256b99503f78700b2832fb1296b80
