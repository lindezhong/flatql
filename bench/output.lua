-- The busted output handler of `make bench` (.busted, task bench): busted's plain terminal
-- output (successes, failures, errors of the benchmark code), then the benchmark report
-- (bench/report.lua) when the suite ends.
return function(options)
  local busted = require("busted")
  local handler = require("busted.outputHandlers.plainTerminal")(options)
  local subscribe = handler.subscribe
  function handler:subscribe(opts)
    subscribe(self, opts)
    busted.subscribe({ "suite", "end" }, function()
      require("bench.report").finish()
      return nil, true
    end)
  end
  return handler
end
