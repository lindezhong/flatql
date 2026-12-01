# Development recipes. The library has no dependencies; everything here (three Lua
# interpreters, LuaRocks, busted, luacheck, StyLua, lua-language-server) is built or
# downloaded into deps/ by `make deps`, pinned in scripts/pins.sh: nothing is installed on
# the system. After the bootstrap the recipes are Lua scripts run by deps' LuaJIT.
#
#   LUA=5.1|jit|5.4   one interpreter (default: all three)
#   FILE=spec/x.lua   one spec file (then no lint first)
#   TAGS=csv          busted tags of the benchmarks to run
#   TOPIC=basics      the example/ topic `make example` runs
LUA ?= all
FILE ?=
TAGS ?=
TOPIC ?=
RUN := deps/lua/jit/bin/luajit

.PHONY: deps deps-golden test lint fmt bench bench-baseline golden example clean-deps

deps:
	@sh scripts/bootstrap.sh

# A full run lints first; `make test FILE=...` does not.
test: deps $(if $(FILE),,lint)
	@$(RUN) scripts/test.lua $(LUA) $(FILE)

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
# deps/sqlite/ by deps-golden) into spec/golden/sqlite/, which the specs compare with.
deps-golden:
	@sh scripts/bootstrap.sh golden

golden: deps deps-golden
	@$(RUN) scripts/golden.lua

# Run an example topic on a copy of its data in deps/example/ (example/README.md).
example: deps
	@$(RUN) scripts/example.lua $(TOPIC)

clean-deps:
	rm -rf deps
