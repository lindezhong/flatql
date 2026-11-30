-- luacheck (make lint). The library is Lua 5.1 / LuaJIT code that must also run on 5.2-5.4:
-- std lua51, and no global is declared (vim least of all).
std = "lua51"
-- Code width is StyLua's (column_width 100: it wraps what can be wrapped; a long string
-- literal stays whole, to be found by search). Comments, LuaLS annotations too, fit in 100.
max_code_line_length = false
max_string_line_length = false
max_comment_line_length = 100
-- An implicit `self` and arguments named with a leading underscore may go unused.
self = false
ignore = { "212/_.*" }

-- The specs and benchmarks run under busted.
files["spec/**/*.lua"] = { std = "+busted" }
files["bench/**/*.lua"] = { std = "+busted" }
-- The recipes run on deps' LuaJIT and may use what the library may not (io.popen, ...).
files["scripts/**/*.lua"] = { std = "luajit" }

exclude_files = { "deps/**" }
