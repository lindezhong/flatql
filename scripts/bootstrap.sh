#!/bin/sh
# `make deps`: build and download every development dependency into deps/, at the versions
# of scripts/pins.sh. Nothing is installed on the system; the bootstrap needs a C compiler,
# make, git, curl, tar and unzip (and perl for deps-golden's PostgreSQL). It runs before any Lua exists, hence POSIX sh; everything
# after it (lint, test, bench) is Lua run by deps/lua/jit/bin/luajit.
#
#   sh scripts/bootstrap.sh            everything
#   sh scripts/bootstrap.sh lua        the interpreters only
#
# Each step leaves a stamp (deps/.stamp-<name>, holding its pinned version): a step whose
# stamp matches is skipped, so this works offline once done and redoes only what a pin
# change touches.
set -eu

ROOT=$(cd "$(dirname "$0")/.." && pwd)
. "$ROOT/scripts/pins.sh"
DEPS="$ROOT/deps"
CACHE="$DEPS/cache"
mkdir -p "$CACHE"

# Progress goes to stderr: stdout of fetch and builddir is their result.
say() { printf 'deps: %s\n' "$*" >&2; }
fail() {
  printf 'deps: %s\n' "$*" >&2
  exit 1
}

case "$(uname -s)" in
Linux) OS=LINUX ;;
Darwin) OS=MACOS ;;
*) fail "unsupported system $(uname -s) (Linux and macOS only)" ;;
esac
case "$(uname -m)" in
x86_64 | amd64) ARCH=X64 ;;
arm64 | aarch64) ARCH=ARM64 ;;
*) fail "unsupported machine $(uname -m)" ;;
esac
PLATFORM="${OS}_${ARCH}"
JOBS=$(getconf _NPROCESSORS_ONLN 2>/dev/null || echo 2)

sha256() {
  if command -v sha256sum >/dev/null 2>&1; then
    sha256sum "$1" | cut -d' ' -f1
  else
    shasum -a 256 "$1" | cut -d' ' -f1
  fi
}

# fetch URL SHA256: download into deps/cache/ once, checked against its SHA-256.
fetch() {
  file="$CACHE/$(basename "$1")"
  if [ ! -f "$file" ] || [ "$(sha256 "$file")" != "$2" ]; then
    say "download $1"
    curl -fsSL -o "$file.part" "$1" || fail "cannot download $1"
    got=$(sha256 "$file.part")
    [ "$got" = "$2" ] || fail "$1: SHA-256 is $got, expected $2"
    mv "$file.part" "$file"
  fi
  printf '%s\n' "$file"
}

stamped() { [ -f "$DEPS/.stamp-$1" ] && [ "$(cat "$DEPS/.stamp-$1")" = "$2" ]; }
stamp() { printf '%s\n' "$2" >"$DEPS/.stamp-$1"; }

# A fresh build directory under deps/build/.
builddir() {
  rm -rf "$DEPS/build/$1"
  mkdir -p "$DEPS/build/$1"
  printf '%s\n' "$DEPS/build/$1"
}

# Lua 5.1: POSIX with dlopen (C modules such as luafilesystem must load), without
# readline (not needed, and its headers are often missing). This is the `linux` target of
# lua-5.1.5/src/Makefile minus readline.
lua51() {
  stamped lua51 "$LUA51_VERSION" && return 0
  say "build lua $LUA51_VERSION"
  src=$(builddir lua51)
  tar -xzf "$(fetch "$LUA51_URL" "$LUA51_SHA256")" -C "$src" --strip-components=1
  libs="-ldl"
  [ "$OS" = LINUX ] && libs="-Wl,-E -ldl"
  (cd "$src/src" && make -j"$JOBS" all MYCFLAGS="-DLUA_USE_POSIX -DLUA_USE_DLOPEN" \
    MYLIBS="$libs") >"$src.log" 2>&1 || fail "lua $LUA51_VERSION: build failed, see $src.log"
  rm -rf "$DEPS/lua/5.1"
  (cd "$src" && make install INSTALL_TOP="$DEPS/lua/5.1") >>"$src.log" 2>&1 ||
    fail "lua $LUA51_VERSION: install failed, see $src.log"
  stamp lua51 "$LUA51_VERSION"
}

# Lua 5.4: the `linux` / `macosx` system flags of lua-5.4.x/src/Makefile, without readline.
lua54() {
  stamped lua54 "$LUA54_VERSION" && return 0
  say "build lua $LUA54_VERSION"
  src=$(builddir lua54)
  tar -xzf "$(fetch "$LUA54_URL" "$LUA54_SHA256")" -C "$src" --strip-components=1
  if [ "$OS" = LINUX ]; then
    flags="-DLUA_USE_LINUX"
    libs="-Wl,-E -ldl"
  else
    flags="-DLUA_USE_MACOSX"
    libs=""
  fi
  (cd "$src/src" && make -j"$JOBS" all SYSCFLAGS="$flags" SYSLIBS="$libs") >"$src.log" 2>&1 ||
    fail "lua $LUA54_VERSION: build failed, see $src.log"
  rm -rf "$DEPS/lua/5.4"
  (cd "$src" && make install INSTALL_TOP="$DEPS/lua/5.4") >>"$src.log" 2>&1 ||
    fail "lua $LUA54_VERSION: install failed, see $src.log"
  stamp lua54 "$LUA54_VERSION"
}

# LuaJIT: the pinned commit of upstream v2.1 (its version number is derived from the
# commit's time, so the clone keeps that commit's metadata).
luajit() {
  stamped luajit "$LUAJIT_COMMIT" && return 0
  say "build luajit $LUAJIT_COMMIT"
  src=$(builddir luajit)
  (cd "$src" && git init -q && git remote add origin "$LUAJIT_GIT" &&
    git fetch -q --depth 1 origin "$LUAJIT_COMMIT" && git checkout -q FETCH_HEAD) ||
    fail "cannot fetch luajit $LUAJIT_COMMIT"
  [ "$OS" = MACOS ] && export MACOSX_DEPLOYMENT_TARGET="${MACOSX_DEPLOYMENT_TARGET:-11.0}"
  (cd "$src" && make -j"$JOBS" PREFIX="$DEPS/lua/jit") >"$src.log" 2>&1 ||
    fail "luajit: build failed, see $src.log"
  rm -rf "$DEPS/lua/jit"
  (cd "$src" && make install PREFIX="$DEPS/lua/jit") >>"$src.log" 2>&1 ||
    fail "luajit: install failed, see $src.log"
  stamp luajit "$LUAJIT_COMMIT"
}

interpreters() {
  lua51
  lua54
  luajit
}

versions() {
  "$DEPS/lua/5.1/bin/lua" -v
  "$DEPS/lua/5.4/bin/lua" -v
  "$DEPS/lua/jit/bin/luajit" -v
}

# LuaRocks for one interpreter: rt (5.1, 5.4, jit), its Lua version, its interpreter name
# and its include directory; the rocks tree is the install prefix, deps/rocks/<rt>/.
luarocks_for() {
  rt=$1 lv=$2 exe=$3 inc=$4
  stamped "luarocks-$rt" "$LUAROCKS_VERSION" && return 0
  say "build luarocks $LUAROCKS_VERSION for $rt"
  src=$(builddir "luarocks-$rt")
  tar -xzf "$(fetch "$LUAROCKS_URL" "$LUAROCKS_SHA256")" -C "$src" --strip-components=1
  rm -rf "$DEPS/rocks/$rt"
  (cd "$src" && ./configure --prefix="$DEPS/rocks/$rt" --lua-version="$lv" \
    --with-lua="$DEPS/lua/$rt" --with-lua-interpreter="$exe" \
    --with-lua-include="$DEPS/lua/$rt/include$inc" && make && make install) \
    >"$src.log" 2>&1 || fail "luarocks for $rt: build failed, see $src.log"
  stamp "luarocks-$rt" "$LUAROCKS_VERSION"
}

# rock RT NAME VERSION: install a pinned rock into deps/rocks/<rt>/.
rock() {
  stamped "rock-$1-$2" "$3" && return 0
  say "install $2 $3 for $1"
  log="$DEPS/build/rock-$1-$2.log"
  mkdir -p "$DEPS/build"
  "$DEPS/rocks/$1/bin/luarocks" --tree "$DEPS/rocks/$1" install "$2" "$3" >"$log" 2>&1 ||
    fail "$2 $3 for $1: install failed, see $log"
  stamp "rock-$1-$2" "$3"
}

rocks() {
  luarocks_for 5.1 5.1 lua ""
  luarocks_for 5.4 5.4 lua ""
  luarocks_for jit 5.1 luajit "/luajit-2.1"
  for rt in 5.1 5.4 jit; do
    rock "$rt" busted "$BUSTED_VERSION"
  done
  # luacheck runs on one interpreter only (make lint).
  rock jit luacheck "$LUACHECK_VERSION"
}

# tool NAME VERSION URL SHA256 BIN: unpack a prebuilt release into deps/tools/NAME-VERSION/.
tool() {
  stamped "tool-$1" "$2" && return 0
  say "install $1 $2"
  dir="$DEPS/tools/$1-$2"
  rm -rf "$dir"
  mkdir -p "$dir"
  archive=$(fetch "$3" "$4")
  case "$archive" in
  *.zip) unzip -q -o "$archive" -d "$dir" ;;
  *) tar -xzf "$archive" -C "$dir" ;;
  esac
  [ -f "$dir/$5" ] || fail "$3: no $5 in the archive"
  chmod 755 "$dir/$5"
  stamp "tool-$1" "$2"
}

tools() {
  eval "stylua_url=\$STYLUA_URL_$PLATFORM stylua_sha=\$STYLUA_SHA256_$PLATFORM"
  eval "luals_url=\$LUALS_URL_$PLATFORM luals_sha=\$LUALS_SHA256_$PLATFORM"
  # shellcheck disable=SC2154 # set by the evals above
  tool stylua "$STYLUA_VERSION" "$stylua_url" "$stylua_sha" stylua
  # shellcheck disable=SC2154
  tool lua-language-server "$LUALS_VERSION" "$luals_url" "$luals_sha" bin/lua-language-server
}

# SQLite's command line, for `make golden` only: the amalgamation (sqlite3.c, shell.c)
# generated from the canonical source with UPDATE / DELETE ... ORDER BY / LIMIT
# (--update-limit regenerates the parser; the build's scripts run in its bundled jimsh, no
# tclsh needed), then compiled as the plain amalgamation is: none of the options the
# source's own CLI build adds (DQS=0, FTS, ...), which change results. Three exceptions
# only add functions, which flatql has: the math functions (ceil, ln, sin, ...), the
# percentile ones (median, percentile, percentile_cont, percentile_disc) and soundex.
sqlite() {
  stamped sqlite "$SQLITE_VERSION+update-limit+math+percentile+soundex" && return 0
  say "build sqlite $SQLITE_VERSION"
  src=$(builddir sqlite)
  unzip -q -o "$(fetch "$SQLITE_URL" "$SQLITE_SHA256")" -d "$src"
  dir=$(find "$src" -maxdepth 1 -type d -name 'sqlite-src-*' | head -n 1)
  mkdir -p "$DEPS/sqlite"
  (cd "$dir" &&
    ./configure --update-limit --disable-tcl --disable-shared &&
    make sqlite3.c shell.c &&
    cc -O1 -DSQLITE_THREADSAFE=0 -DSQLITE_OMIT_LOAD_EXTENSION \
      -DSQLITE_ENABLE_UPDATE_DELETE_LIMIT -DSQLITE_ENABLE_MATH_FUNCTIONS \
      -DSQLITE_ENABLE_PERCENTILE -DSQLITE_SOUNDEX shell.c sqlite3.c -lm \
      -o "$DEPS/sqlite/sqlite3") \
    >"$src.log" 2>&1 || fail "sqlite: build failed, see $src.log"
  stamp sqlite "$SQLITE_VERSION+update-limit+math+percentile+soundex"
}

# One GNU-style package (m4, bison, flex, libxml2) for PostgreSQL's build: configured and
# installed into the prefix $2 (deps/build/pgtools), which the next ones find on PATH.
# pgtool NAME PREFIX URL SHA256 [CONFIGURE OPTION...]
pgtool() {
  say "build $1 (for postgres)"
  name=$1 prefix=$2
  src=$(builddir "pg-$1")
  tar -xf "$(fetch "$3" "$4")" -C "$src" --strip-components=1
  shift 4
  (cd "$src" && ./configure --prefix="$prefix" "$@" && make -j"$JOBS" && make install) \
    >"$src.log" 2>&1 || fail "$name: build failed, see $src.log"
}

# PostgreSQL for `make golden` only: the server and initdb in deps/postgres/, without
# readline, ICU or compression libraries (none changes a query's result), with libxml2 for
# SQL/XML (static, part of the server), and a cluster made once by initdb
# (deps/postgres/template) that golden.lua copies for each run: UTF8, the C collation (code
# point order), and the builtin provider's PG_UNICODE_FAST for character classes and case:
# Unicode's full mappings (upper('straße') is 'STRASSE'), as the standard's UPPER and
# LOWER, whatever the system's locales. It runs in single-user mode (postgres --single): no
# server, no network.
postgres() {
  stamped postgres "$POSTGRES_VERSION+unicode+libxml$LIBXML2_VERSION" && return 0
  command -v perl >/dev/null 2>&1 || fail "postgres: its build needs perl"
  tools="$DEPS/build/pgtools"
  rm -rf "$tools"
  pgtool m4 "$tools" "$M4_URL" "$M4_SHA256"
  PATH="$tools/bin:$PATH" pgtool bison "$tools" "$BISON_URL" "$BISON_SHA256"
  PATH="$tools/bin:$PATH" pgtool flex "$tools" "$FLEX_URL" "$FLEX_SHA256"
  pgtool libxml2 "$tools" "$LIBXML2_URL" "$LIBXML2_SHA256" --disable-shared --enable-static \
    --with-pic --without-python --without-zlib --without-lzma --without-icu
  say "build postgres $POSTGRES_VERSION"
  src=$(builddir postgres)
  tar -xzf "$(fetch "$POSTGRES_URL" "$POSTGRES_SHA256")" -C "$src" --strip-components=1
  rm -rf "$DEPS/postgres"
  # (Its makefiles generate headers only when MAKELEVEL says no other make runs them.)
  (cd "$src" && PATH="$tools/bin:$PATH" && export PATH && unset MAKELEVEL MAKEFLAGS MFLAGS &&
    ./configure --prefix="$DEPS/postgres" --without-readline --without-icu \
      --without-zlib --without-zstd --without-lz4 \
      --with-libxml XML2_CONFIG="$tools/bin/xml2-config" &&
    make -j"$JOBS" && make install) >"$src.log" 2>&1 ||
    fail "postgres: build failed, see $src.log"
  "$DEPS/postgres/bin/initdb" -D "$DEPS/postgres/template" -U postgres -A trust \
    -E UTF8 --locale=C --locale-provider=builtin --builtin-locale=PG_UNICODE_FAST \
    --no-sync >"$src-initdb.log" 2>&1 ||
    fail "postgres: initdb failed, see $src-initdb.log"
  rm -rf "$src" "$tools" "$DEPS"/build/pg-m4 "$DEPS"/build/pg-bison "$DEPS"/build/pg-flex \
    "$DEPS"/build/pg-libxml2
  stamp postgres "$POSTGRES_VERSION+unicode+libxml$LIBXML2_VERSION"
}

# sqllogictest's test files (make slt): only test/ is kept, in deps/slt/test/.
slt() {
  stamped slt "$SLT_COMMIT" && return 0
  say "unpack sqllogictest $SLT_COMMIT"
  src=$(builddir slt)
  tar -xzf "$(fetch "$SLT_URL" "$SLT_SHA256")" -C "$src" --strip-components=1
  rm -rf "$DEPS/slt"
  mkdir -p "$DEPS/slt"
  mv "$src/test" "$DEPS/slt/test"
  rm -rf "$src"
  stamp slt "$SLT_COMMIT"
}

# A Windows LuaJIT for `make test-wine`: llvm-mingw into deps/tools/, then the pinned
# LuaJIT cross-compiled to deps/lua/jit-win/ (luajit.exe and lua51.dll). Running it needs
# Wine, which is not installed by this script.
wine_luajit() {
  stamped jit-win "$LUAJIT_COMMIT-$LLVM_MINGW_VERSION" && return 0
  eval "mingw_url=\$LLVM_MINGW_URL_$PLATFORM mingw_sha=\$LLVM_MINGW_SHA256_$PLATFORM"
  mingw="$DEPS/tools/llvm-mingw-$LLVM_MINGW_VERSION"
  if ! stamped llvm-mingw "$LLVM_MINGW_VERSION"; then
    say "install llvm-mingw $LLVM_MINGW_VERSION"
    rm -rf "$mingw"
    mkdir -p "$mingw"
    # shellcheck disable=SC2154 # set by the eval above
    tar -xJf "$(fetch "$mingw_url" "$mingw_sha")" -C "$mingw" --strip-components=1 ||
      fail "llvm-mingw: cannot unpack"
    stamp llvm-mingw "$LLVM_MINGW_VERSION"
  fi
  say "build luajit $LUAJIT_COMMIT for Windows x64"
  src=$(builddir jit-win)
  (cd "$src" && git init -q && git remote add origin "$LUAJIT_GIT" &&
    git fetch -q --depth 1 origin "$LUAJIT_COMMIT" && git checkout -q FETCH_HEAD) ||
    fail "cannot fetch luajit $LUAJIT_COMMIT"
  (cd "$src/src" && PATH="$mingw/bin:$PATH" make -j"$JOBS" HOST_CC="cc" \
    CROSS=x86_64-w64-mingw32- TARGET_SYS=Windows) >"$src.log" 2>&1 ||
    fail "luajit for Windows: build failed, see $src.log"
  rm -rf "$DEPS/lua/jit-win"
  mkdir -p "$DEPS/lua/jit-win/lua"
  cp "$src/src/luajit.exe" "$src/src/lua51.dll" "$DEPS/lua/jit-win/"
  cp -R "$src/src/jit" "$DEPS/lua/jit-win/lua/jit"
  stamp jit-win "$LUAJIT_COMMIT-$LLVM_MINGW_VERSION"
}

# The validator of `make test-xlsx`: scripts/xlsxcheck/ built with the .NET SDK, which must be
# installed, into deps/xlsxcheck/; NuGet's packages go to deps/build/, not to the home directory.
xlsxcheck() {
  sum=$(cat "$ROOT"/scripts/xlsxcheck/*.cs* | cksum | cut -d' ' -f1)
  stamped xlsxcheck "$OPENXML_VERSION-$sum" && return 0
  command -v dotnet >/dev/null 2>&1 || fail "xlsxcheck: its build needs the .NET 10 SDK (dotnet)"
  say "build xlsxcheck with the Open XML SDK $OPENXML_VERSION"
  src=$(builddir xlsxcheck)
  cp "$ROOT"/scripts/xlsxcheck/*.cs* "$src/"
  rm -rf "$DEPS/xlsxcheck"
  (cd "$src" && DOTNET_CLI_TELEMETRY_OPTOUT=1 DOTNET_NOLOGO=1 NUGET_PACKAGES="$src/packages" \
    dotnet build -c Release -p:OpenXmlVersion="$OPENXML_VERSION" -o "$DEPS/xlsxcheck") \
    >"$src.log" 2>&1 || fail "xlsxcheck: build failed, see $src.log"
  rm -rf "$src"
  stamp xlsxcheck "$OPENXML_VERSION-$sum"
}

# Test data of the specs: Apache POI's workbooks in deps/test/xlsx/.
workbooks() {
  names=$(sed -n 's/^POI_XLSX_SHA256_\([A-Za-z]*\)=.*/\1/p' "$ROOT/scripts/pins.sh")
  sum=$(sed -n '/^POI_XLSX_/p' "$ROOT/scripts/pins.sh" | cksum | cut -d' ' -f1)
  stamped poixlsx "$sum" && return 0
  say "fetch Apache POI's workbooks"
  mkdir -p "$DEPS/test/xlsx"
  for name in $names; do
    eval "hash=\$POI_XLSX_SHA256_$name"
    file=$(fetch "$POI_XLSX_URL/$name.xlsx" "$hash")
    cp "$file" "$DEPS/test/xlsx/$name.xlsx"
  done
  stamp poixlsx "$sum"
}

# JSONTestSuite's test_parsing/ in deps/test/JSONTestSuite/.
testdata() {
  workbooks
  stamped jsontestsuite "$JSONTESTSUITE_COMMIT" && return 0
  say "unpack JSONTestSuite $JSONTESTSUITE_COMMIT"
  src=$(builddir jsontestsuite)
  tar -xzf "$(fetch "$JSONTESTSUITE_URL" "$JSONTESTSUITE_SHA256")" -C "$src" --strip-components=1
  rm -rf "$DEPS/test/JSONTestSuite"
  mkdir -p "$DEPS/test/JSONTestSuite"
  mv "$src/test_parsing" "$DEPS/test/JSONTestSuite/test_parsing"
  rm -rf "$src"
  stamp jsontestsuite "$JSONTESTSUITE_COMMIT"
}

case "${1:-all}" in
lua)
  interpreters
  versions
  ;;
all)
  interpreters
  rocks
  tools
  ;;
golden)
  sqlite
  postgres
  ;;
slt) slt ;;
wine) wine_luajit ;;
xlsx) xlsxcheck ;;
test) testdata ;;
*) fail "unknown step $1" ;;
esac
