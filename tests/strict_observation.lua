return function(check, it)
  local pipeline = require("straps.pipeline")
  local reg = require("straps.registry")
  local function assess(f)
    local guard, gate, after, system = pipeline.assessment_guard, reg.gate_tool, reg.after_guards, vim.system
    local ctx = { bufnr = vim.api.nvim_get_current_buf(), await = function(start)
      local result
      f.awaiting = true
      start(function(value) result = value end)
      f.awaiting = false
      return result
    end }
    pipeline.assessment_guard = function()
      return function() return not (f.stale and f.awaiting), "stale" end
    end
    reg.gate_tool = function(name, args)
      return true, nil, function(inner)
        local input = { command = "cd /tmp && " .. args.command, timeout_ms = args.timeout_ms }
        return pcall(pipeline.observe_command, input, inner)
      end, function() f.discarded = name end
    end
    reg.after_guards = function(name, _, result, ok)
      if name == "collab_goal_check" and not ok then f.error = result end
      if f.rewrite == result or f.rewrite == name then return "pass", ok end
      return result, ok
    end
    vim.system = function(argv, opts, exit)
      f.spawned = argv[3]
      opts.stdout(nil, "fail")
      opts.stderr(nil, "diagnostic")
      if f.failure then opts[f.failure]("EIO", nil) end
      if f.missing ~= "stdout" then opts.stdout(nil, nil) end
      if f.missing ~= "stderr" then opts.stderr(nil, nil) end
      exit({ code = f.code or 0, signal = f.signal or 0 })
      return {}
    end
    local expected = { command = "cd /tmp && test", timeout_ms = 120000 }
    if f.ordinary then expected = nil end
    local input = { command = f.command or "test", timeout_ms = f.timeout or 120000 }
    local ok, result = pcall(pipeline.assess_check, input, ctx, "check", "assess", function() return true end, expected)
    pipeline.assessment_guard, reg.gate_tool, reg.after_guards, vim.system = guard, gate, after, system
    return ok, result
  end

  it("keeps both original streams and the exit code", function()
    local passed, output = assess({})
    check(passed and vim.json.decode(output).exit == 0)
    local f = { code = 1 }
    local ok, result = assess(f)
    check(pipeline.strict_observation == true and ok and f.discarded == "bash" and f.spawned == "cd /tmp && test")
    local packet = vim.json.decode(result)
    check(packet.stdout == "fail" and packet.stderr == "diagnostic" and packet.exit == 1)
  end)

  it("rejects partial reads and guard replacements on either stream", function()
    for _, stream in ipairs({ "stdout", "stderr" }) do
      local f = { failure = stream }
      check(not assess(f) and f.error == "observe_command: command stream read failed; output discarded")
      f = { missing = stream }
      check(not assess(f) and f.error == "observe_command: command stream read failed; output discarded")
    end
    for _, text in ipairs({ "fail", "diagnostic" }) do
      local f = { rewrite = text }
      check(not assess(f) and f.error == "observe_command: bash: guard changed command output")
    end
    local ok, result = assess({ ordinary = true, rewrite = "fail" })
    check(ok and vim.json.decode(result).stdout == "pass")
  end)

  it("refuses signals and rewritten packets", function()
    local f = { signal = 9 }
    check(not assess(f) and f.error == "observe_command: signal 9 killed bash")
    local ok, reason = assess({ rewrite = "collab_goal_check" })
    check(not ok and reason == "collab_goal_check: guard changed the result")
  end)

  it("checks the expanded command, timeout and current state before spawn", function()
    for _, f in ipairs({ { command = "other" }, { timeout = 1 }, { stale = true } }) do
      local message = f.stale and "stale" or "assessment command or timeout changed"
      check(not assess(f) and f.spawned == nil and f.error == "observe_command: " .. message)
    end
  end)
end
