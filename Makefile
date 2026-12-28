# Development recipes. The library has no dependencies; everything here (three Lua
# interpreters, LuaRocks, busted, luacheck, StyLua, lua-language-server) is built or
# downloaded into deps/ by `make deps`, pinned in scripts/pins.sh: nothing is installed on
# the system. After the bootstrap the recipes are Lua scripts run by deps' LuaJIT.
#
#   LUA=5.1|jit|5.4   one interpreter (default: all three)
#   FILE=spec/x.lua   one spec file (then no lint first)
#   STANDARD_REPORT=1 the SQL standard's report after `make test` in full
#   TAGS=csv          busted tags of the benchmarks to run
#   TOPIC=basics      the example/ topic `make example` runs
#   SLT=deps/slt/test/select1.test   the sqllogictest files `make slt` runs (default all)
LUA ?= all
FILE ?=
TAGS ?=
TOPIC ?=
SLT ?=
RUN := deps/lua/jit/bin/luajit

.PHONY: deps deps-golden deps-slt deps-wine deps-xlsx deps-test test test-wine test-xlsx lint fmt bench bench-baseline golden example slt clean-deps

deps:
	@sh scripts/bootstrap.sh

# Test data the specs read (JSONTestSuite), pinned in scripts/pins.sh.
deps-test:
	@sh scripts/bootstrap.sh test

# A full run lints first; `make test FILE=...` does not.
test: deps deps-test $(if $(FILE),,lint)
	@$(RUN) scripts/test.lua $(LUA) $(FILE)

# The fs specs on Windows: a Windows LuaJIT (cross-compiled with llvm-mingw by deps-wine)
# under Wine, which must be installed.
deps-wine:
	@sh scripts/bootstrap.sh wine

test-wine: deps deps-wine
	@$(RUN) scripts/test_wine.lua $(FILE)

# Whether the workbooks flatql writes are Excel's: Microsoft's Open XML SDK (built by deps-xlsx
# with the .NET SDK), LibreOffice and openpyxl, which must be installed. FILE=x.xlsx: check one.
deps-xlsx:
	@sh scripts/bootstrap.sh xlsx

test-xlsx: deps deps-xlsx
	@$(RUN) scripts/test_xlsx.lua $(FILE)

lint: deps
	@$(RUN) scripts/lint.lua

fmt: deps
	@$(RUN) scripts/lint.lua fmt

# Benchmarks (busted task bench) on LuaJIT and Lua 5.4: a report against bench/baseline/,
# never a failure for being slower. bench-baseline keeps the last results as the baseline.
bench: deps
	@$(RUN) scripts/bench.lua $(LUA) $(TAGS)

bench-baseline:
	@$(RUN) scripts/bench.lua --baseline $(LUA)

# Reference results computed by SQLite (the release pinned in scripts/pins.sh, built into
# deps/sqlite/ by deps-golden) into spec/golden/sqlite/ and spec/sql/, which the specs
# compare with; and by PostgreSQL (pinned too, deps/postgres/, run in single-user mode)
# into the SQL standard's tests, spec/standard/. STANDARD=1: only the latter.
deps-golden:
	@sh scripts/bootstrap.sh golden

golden: deps deps-golden
	@$(RUN) scripts/golden.lua

# sqllogictest (the commit pinned in scripts/pins.sh) on flatql: a report of passed,
# failed and skipped records, not part of `make test` (about 6 minutes for all of it).
deps-slt:
	@sh scripts/bootstrap.sh slt

slt: deps deps-slt
	@$(RUN) scripts/slt.lua $(SLT)

# Run an example topic on a copy of its data in deps/example/ (example/README.md).
example: deps
	@$(RUN) scripts/example.lua $(TOPIC)

clean-deps:
	rm -rf deps
