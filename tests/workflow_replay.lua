return function(describe, it, before_each, after_each, assert)
  describe("workflow journal", function()
    local journal = require("straps.workflow_journal")
    local j, path, questions, choice, owner

    local function ask(text, choices)
      questions[#questions + 1] = { text = text, choices = choices }
      return choice
    end

    before_each(function()
      questions, choice, path = {}, 1, vim.fn.tempname()
      vim.fn.writefile({ "before" }, path)
      j = journal.open(nil, ask)
    end)

    after_each(function()
      if owner then owner:kill(9); owner:wait(); owner = nil end
      j:close()
      vim.fn.delete(path)
    end)

    local function resume(answer)
      j:close()
      questions, choice = {}, answer or 1
      j = journal.open(j.id, ask)
    end

    local function spawn(name, task, write, id)
      local scope = id and { { name = "fix", id = id } } or {}
      return j:begin({ kind = "spawn", name = name, input = { task = task or name }, scope = scope }, write or false)
    end

    local function check(name, source)
      return j:begin({ kind = "check", name = name, input = { tool = "verify" }, scope = {} }, false, source or "return true")
    end

    local function write(ticket, text)
      vim.fn.writefile({ text }, path)
      ticket:file(path, true)
    end

    local function each(ids, task, writes)
      local group = { name = "fix", scope = {}, input = { ids = ids }, kind = "begin" }
      j:barrier(group)
      local tickets, ran = {}, {}
      for _, id in ipairs(ids) do
        tickets[id] = spawn("edit", id == "a" and task or id, writes, id)
        if not tickets[id].reused then ran[#ran + 1] = id end
      end
      for _, id in ipairs(ids) do
        if writes and not tickets[id].reused then write(tickets[id], id) end
      end
      for i = #ids, 1, -1 do
        local id = ids[i]
        if not tickets[id].reused then tickets[id]:finish(id, false, 1) end
      end
      group.kind = "end"
      j:barrier(group)
      return ran
    end

    it("resumes at the check after a writer changed the fanout input", function()
      local leaf = { name = "triage", kind = "fanout", input = { from = { files = { path } } }, scope = {} }
      local rows = { { id = "a", index = 1, source = path, status = "ok", value = { task = "fix" } } }
      local fanout = j:begin(leaf, false)
      fanout:file(path, false)
      fanout:finish(rows, false, 3)
      each({ "a" }, "fix", true)
      resume()
      local saved = j:begin(leaf, false)
      assert.is_true(saved.reused)
      assert.same(rows, saved.value)
      assert.same({}, each({ "a" }, "fix", true))
      assert.is_false(check("after").reused)
      assert.same({}, questions)
    end)

    it("keeps the first step and reruns from the changed argument", function()
      spawn("first"):finish(1, false, 0)
      spawn("second", "old"):finish(2, false, 0)
      spawn("third"):finish(3, false, 0)
      resume()
      assert.is_true(spawn("first").reused)
      local changed = spawn("second", "new")
      assert.is_false(changed.reused)
      changed:finish(4, false, 0)
      assert.is_false(spawn("third").reused)
    end)

    it("does not reuse a stale result after an interruption between steps", function()
      spawn("one", "old"):finish(1, false, 0)
      spawn("two"):finish(2, false, 0)
      resume()
      spawn("one", "new"):finish(3, false, 0)
      resume()
      assert.equals(3, spawn("one", "new").value)
      assert.is_false(spawn("two").reused)
    end)

    it("ignores item order and reruns the changed item and the next step", function()
      each({ "a", "b" }, "old")
      check("after"):finish(true, false, 0)
      resume()
      assert.same({}, each({ "b", "a" }, "old"))
      assert.is_true(check("after").reused)
      resume()
      assert.same({ "a" }, each({ "a", "b" }, "new"))
      assert.is_false(check("after").reused)
    end)

    it("distinguishes equal tasks and keeps their ids when another task moves", function()
      local function ids(tasks)
        local items, rows = {}, {}
        for i, task in ipairs(tasks) do
          items[i] = { text = task }
          rows[i] = { index = i, source = "task:" .. i, status = "ok", value = 1 }
        end
        return require("straps.fanout_request").workflow_rows({ from = { tasks = tasks } }, items, rows)
      end
      local before = ids({ "a", "a", "b" })
      local after = ids({ "b", "a", "a" })
      assert.are_not.equal(before[1].id, before[2].id)
      assert.equals(before[1].id, after[2].id)
      assert.equals(before[2].id, after[3].id)
      assert.equals(before[3].id, after[1].id)
    end)

    it("keeps the surviving item and reruns the check after a sibling disappears", function()
      each({ "a", "b" }, "old")
      check("after"):finish(true, false, 0)
      resume()
      assert.same({}, each({ "a" }, "old"))
      assert.is_false(check("after").reused)
    end)

    it("compares the last write even when the first writer finishes last", function()
      each({ "a", "b" }, "same", true)
      resume()
      assert.same({}, each({ "a", "b" }, "same", true))
      assert.same({}, questions)
    end)

    it("remembers both readers of a changed file across an interrupted rerun", function()
      local group = { name = "fix", scope = {}, input = { ids = { "a", "b" } }, kind = "begin" }
      j:barrier(group)
      for _, id in ipairs(group.input.ids) do
        local reader = spawn("read", id, false, id)
        reader:file(path, false)
        reader:finish("before", false, 0)
      end
      group.kind = "end"
      j:barrier(group)
      vim.fn.writefile({ "outside" }, path)
      resume(2)
      group.kind = "begin"
      j:barrier(group)
      local first = spawn("read", "a", false, "a")
      assert.is_false(first.reused)
      first:file(path, false)
      first:finish("outside", false, 0)
      resume()
      j:barrier(group)
      assert.equals("outside", spawn("read", "a", false, "a").value)
      assert.is_false(spawn("read", "b", false, "b").reused)
    end)

    for answer, action in ipairs({ "Continue", "Rerun", "Cancel" }) do
      it("lists external changes and honors " .. action, function()
        spawn("prefix"):finish(1, false, 0)
        local reader = spawn("reader")
        reader:file(path, false)
        reader:finish(2, false, 0)
        spawn("last"):finish(3, false, 0)
        vim.fn.writefile({ "outside" }, path)
        local ok, err = pcall(resume, answer)
        assert.equals(1, #questions)
        assert.is_truthy(questions[1].text:find(path, 1, true))
        assert.same({ "Continue", "Rerun from the first step that used a changed file", "Cancel" }, questions[1].choices)
        if answer == 3 then
          assert.is_false(ok)
          assert.matches("cancel", tostring(err))
          return
        end
        assert.is_true(ok)
        assert.is_true(spawn("prefix").reused)
        reader = spawn("reader")
        assert.equals(answer == 1, reader.reused)
        if not reader.reused then reader:finish(4, false, 0) end
        assert.equals(answer == 1, spawn("last").reused)
        assert.equals(1, #questions)
      end)
    end

    it("retries an interrupted reader without asking", function()
      spawn("read")
      resume()
      assert.is_false(spawn("read").reused)
      assert.same({}, questions)
    end)

    for _, reason in ipairs({ "interrupted", "failed", "changed" }) do
      it("asks before repeating a write when the step was " .. reason, function()
        local writer = spawn("write", "old", true)
        write(writer, "after")
        if reason ~= "interrupted" then writer:finish(reason, reason == "failed", 1) end
        resume(2)
        assert.same({}, questions)
        local task = reason == "changed" and "new" or "old"
        local ok, err = pcall(spawn, "write", task, true)
        assert.is_false(ok)
        assert.matches("cancel", tostring(err))
        assert.equals(1, #questions)
        assert.is_truthy(questions[1].text:find(path, 1, true))
        assert.same({ "Rerun", "Cancel" }, questions[1].choices)
        resume()
        assert.is_false(spawn("write", task, true).reused)
        assert.equals(1, #questions)
      end)
    end

    it("reuses both checks and the write between them", function()
      check("before"):finish(false, false, 0)
      local writer = spawn("edit", nil, true)
      write(writer, "fixed")
      writer:finish("edited", false, 2)
      check("after"):finish(true, false, 0)
      resume()
      assert.is_false(check("before").value)
      assert.equals("edited", spawn("edit", nil, true).value)
      assert.is_true(check("after").value)
      assert.same({}, questions)
    end)

    it("includes the check source in the key", function()
      check("verify"):finish(true, false, 0)
      resume()
      assert.is_false(check("verify", "return false").reused)
    end)

    it("discards a partial line before appending", function()
      spawn("first"):finish(1, false, 0)
      local file = j.path
      j:close()
      vim.fn.writefile({ '{"status":' }, file, "ab")
      j = journal.open(j.id, ask)
      assert.equals(1, spawn("first").value)
      spawn("second"):finish(2, false, 0)
      local lines = vim.fn.readfile(file, "b")
      assert.equals("", table.remove(lines))
      local states = {}
      for _, line in ipairs(lines) do states[#states + 1] = vim.json.decode(line).status end
      assert.same({ "started", "done", "started", "done" }, states)
    end)

    it("rejects a duplicate name before recording a second start", function()
      spawn("same"):finish(1, false, 0)
      local before = vim.fn.readfile(j.path)
      local ok, err = pcall(spawn, "same", "different")
      assert.is_false(ok)
      assert.matches("duplicate", tostring(err))
      assert.same(before, vim.fn.readfile(j.path))
    end)

    it("refuses a live owner's lock and replaces it after the owner dies", function()
      j:close()
      local ready = vim.fn.tempname()
      local code = [[
        vim.opt.rtp:prepend(vim.env.ROOT)
        local owner = require("straps.workflow_journal").open(vim.env.ID, error)
        vim.fn.writefile({ owner.id }, vim.env.READY)
        vim.wait(15000)
      ]]
      owner = vim.system({ vim.v.progpath, "--headless", "-u", "NONE", "-i", "NONE", "-c", "lua " .. code, "-c", "qa!" },
        { env = { ROOT = vim.fn.getcwd(), READY = ready, ID = j.id } })
      local started = vim.wait(5000, function() return vim.fn.filereadable(ready) == 1 end)
      vim.fn.delete(ready)
      assert.is_true(started)
      local ok, err = pcall(journal.open, j.id, ask)
      assert.is_false(ok)
      assert.matches("already running", tostring(err))
      owner:kill(9)
      local result = owner:wait()
      owner = nil
      assert.equals(9, result.signal)
      local id = j.id
      j = journal.open(id, ask)
      assert.equals(id, j.id)
    end)
  end)
end
