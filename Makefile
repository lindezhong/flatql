# Development recipes. The library has no dependencies; everything here (three Lua
# interpreters, LuaRocks, busted, luacheck, StyLua, lua-language-server) is built or
# downloaded into deps/ by `make deps`, pinned in scripts/pins.sh: nothing is installed on
# the system. After the bootstrap the recipes are Lua scripts run by deps' LuaJIT.
#
#   LUA=5.1|jit|5.4   one interpreter (default: all three)
#   FILE=spec/x.lua   one spec file (then no lint first)
#   TAGS=csv          busted tags of the benchmarks to run
LUA ?= all
FILE ?=
TAGS ?=
RUN := deps/lua/jit/bin/luajit

.PHONY: deps test lint fmt bench bench-baseline golden clean-deps

deps:
	@sh scripts/bootstrap.sh

# A full run lints first; `make test FILE=...` does not.
test: deps $(if $(FILE),,lint)
	@$(RUN) scripts/test.lua $(LUA) $(FILE)

lint: deps
	@$(RUN) scripts/lint.lua

fmt: deps
	@$(RUN) scripts/lint.lua fmt

clean-deps:
	rm -rf deps
