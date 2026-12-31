local M = {}

function M.register()
  local define = require("straps.registry").define_default

  define({
    name = "tool.capture",
    kind = "tool",
    capability = "read",
    doc = "Keep a command's output, a live file buffer or a tool result in this session's memory under a handle,"
      .. " without putting the data in the transcript. Give exactly one source: command (shell, run like bash and"
      .. " gated as bash), buffer (a file path, read through its buffer including unsaved edits, gated as read_file),"
      .. " or tool + args (any tool offered to this session except capture, pipe, tee, peek, handles, diff, ask_user,"
      .. " ask_app, context_retrieve, release_image and image producers, gated as that tool). Returns {handle, exit, stdout_bytes, stderr_bytes} for a"
      .. " command, content_bytes for a buffer, result_bytes for a tool. Pass the handle as from to pipe, to peek to"
      .. " read part of the data, or to tee, as often as needed, so an expensive run happens once. To read the output"
      .. " now, call tee or peek instead of capture. from is \"<handle>\" or \"<handle>/<stream>\"; the streams are"
      .. " stdout, stderr, content, result, output or error in pipe:N diagnostics, and 1, 2, ... for tee destination"
      .. " results. A nonzero exit keeps no capture unless allow_failure=true; its stdout and stderr are kept as the"
      .. " pipe:N diagnostic handle named in the error. Output past 16 MiB, a timeout or cancellation keeps nothing."
      .. " For tool sources, allow_failure keeps a raised error as result. Permission and guard refusals still fail."
      .. " command and buffer require the default bash and read_file tools. Handles belong to this session only and"
      .. " are dropped when it closes; a session holds at most 32 handles and 64 MiB. release=\"<handle>\" or \"all\""
      .. " frees them. Parameters: command, buffer, tool, args, name (handle prefix, default capture), timeout_ms"
      .. " (default 120000), allow_failure, release.",
    input_schema = {
      type = "object",
      properties = {
        command = { type = "string", description = "Shell command run with bash -lc." },
        buffer = { type = "string", description = "File path to snapshot through its Neovim buffer." },
        tool = { type = "string", description = "Tool to call; its result is kept as the result stream." },
        args = { type = "object", description = "Arguments for tool." },
        name = { type = "string", description = "Handle prefix (default capture)." },
        timeout_ms = { type = "integer", description = "Command timeout in milliseconds (default 120000)." },
        allow_failure = { type = "boolean", description = "Keep a nonzero command's output or a tool body's error text." },
        release = { type = "string", description = "Handle to free, or all." },
      },
    },
    source = [==[
return function(input, ctx)
  return require("straps.pipeline").capture(input, ctx)
end
]==],
  })

  define({
    name = "tool.pipe",
    kind = "tool",
    capability = "read",
    doc = "Send data into the arguments of the tool named by to; the receipt carries no data, though a destination"
      .. " that writes its input into a transcript (transcript_excise, send_message, spawn, fork) puts it there."
      .. " Source: from (a capture handle, optionally /stream), buffer (a file path, read through its buffer, gated as"
      .. " read_file), or command alone. command with from or buffer transforms the data on stdin; every command is"
      .. " gated as bash. Without field, the data must be a JSON object that is the destination's whole input (omit"
      .. " args). With field=\"<name>\", the data fills that string argument and args supplies the rest. The input is"
      .. " validated against the destination's schema, then the destination (a tool offered to this session, except"
      .. " capture, pipe, tee, peek, handles, diff, ask_user, ask_app, context_retrieve, release_image and image producers) is gated and run as its"
      .. " own call; when its confirmation would clip the input, or a command that needs confirmation reads data on"
      .. " stdin, the full input opens in a split while the confirmation waits. Returns {delivered, to, input_bytes,"
      .. " result}, where result is \"pipe:N/result\" holding the destination's own result, or null when it could not"
      .. " be kept. A failed command, invalid input or cancellation stop before the destination runs; failure"
      .. " diagnostics are kept as a pipe:N handle named in the error. Only one pipe:N handle exists at a time: the"
      .. " next pipe result, tee destination result or failure diagnostic of capture, pipe, tee or peek replaces it."
      .. " Parameters: from, buffer, command, to (required), args, field, timeout_ms (default 120000).",
    input_schema = {
      type = "object",
      properties = {
        from = { type = "string", description = "Capture handle, optionally /stream." },
        buffer = { type = "string", description = "File path to read through its Neovim buffer." },
        command = { type = "string", description = "Shell command; reads from/buffer data on stdin, its stdout is piped." },
        to = { type = "string", description = "Destination tool name." },
        args = { type = "object", description = "Further destination arguments; requires field." },
        field = { type = "string", description = "Destination string argument that receives the data as text." },
        timeout_ms = { type = "integer", description = "Command timeout in milliseconds (default 120000)." },
      },
      required = { "to" },
    },
    source = [==[
return function(input, ctx)
  return require("straps.pipeline").pipe(input, ctx)
end
]==],
  })

  define({
    name = "tool.handles",
    kind = "tool",
    capability = "read",
    doc = "List the handles this session holds from capture, tee, peek, diff, pipe and failure diagnostics, without"
      .. " their data. Use it when you no longer know a handle's id, or when a limit is reached and you must choose"
      .. " what to release. Returns {handles = [{handle, source, temporary, <stream>_bytes}], bytes, bytes_limit,"
      .. " count, count_limit}, oldest first. source is the start of the command, the file path, or the tool that made"
      .. " the data; for failure diagnostics it is only the pipeline tool that failed, such as \"capture"
      .. " diagnostics\". temporary=true marks the pipe:N handle, which the next pipe result, tee destination result"
      .. " or failure diagnostic replaces. Read a handle with peek; free one with release=\"<handle>\" on capture, tee"
      .. " or peek. Takes no parameters.",
    input_schema = {
      type = "object",
      properties = vim.empty_dict(),
    },
    source = [==[
return function(_, ctx)
  return require("straps.handles").list(ctx)
end
]==],
  })

  define({
    name = "tool.diff",
    kind = "tool",
    capability = "read",
    doc = "Compare two pieces of data and return a unified diff from a to b. Use it for data under handles, such as"
      .. " the output of a command before and after an edit; when both sides are files on disk, bash with diff is"
      .. " enough. show_diff is a different tool: it shows the user a proposed change to a file. a and b are each a"
      .. " handle, optionally /stream, or {buffer = path}, which reads the file through its buffer including unsaved"
      .. " edits and is gated as read_file. The first result line is JSON: {identical, added, removed, hunks, handle,"
      .. " result_bytes, unkept (why handle is null)}; the diff follows. A diff past the result size limit loses its"
      .. " middle here; the handle holds all of it for peek or pipe. Equal data returns identical=true and keeps no"
      .. " handle. Each side is limited to 4 MiB and 200000 lines. One diff runs at a time. Parameters: a, b"
      .. " (required), context (unchanged lines around each change, 0 to 100, default 3), name (handle prefix, default"
      .. " diff).",
    input_schema = {
      type = "object",
      properties = {
        a = {
          description = "Old data: a handle, optionally /stream, or {buffer = path}.",
          anyOf = {
            { type = "string" },
            { type = "object", properties = { buffer = { type = "string", description = "File path to read through its Neovim buffer." } }, required = { "buffer" } },
          },
        },
        b = {
          description = "New data: a handle, optionally /stream, or {buffer = path}.",
          anyOf = {
            { type = "string" },
            { type = "object", properties = { buffer = { type = "string", description = "File path to read through its Neovim buffer." } }, required = { "buffer" } },
          },
        },
        context = { type = "integer", description = "Unchanged lines around each change (default 3)." },
        name = { type = "string", description = "Handle prefix (default diff)." },
      },
      required = { "a", "b" },
    },
    source = [==[
return function(input, ctx)
  return require("straps.pipeline").diff(input, ctx)
end
]==],
  })

  define({
    name = "tool.tee",
    kind = "tool",
    capability = "read",
    doc = "Return data and copy it to files and other tools, like Unix tee. Use it when you need to read the output"
      .. " of a command and also keep it. Do not use it to read or search files: read_file and grep do that. Source:"
      .. " from (a handle, optionally /stream), buffer (a file path, gated as read_file), tool + args (gated as that"
      .. " tool; not bash, capture, pipe, tee, peek, handles, diff, ask_user, ask_app, context_retrieve, release_image or image producers), or command"
      .. " alone (gated as bash). command with from or buffer transforms that data on stdin. to lists up to 8"
      .. " destinations: a string is a file path, overwritten through write_file and gated as write_file; an object"
      .. " {tool, field, args} sends the data to a tool as pipe does. Destinations run before you see the data, and"
      .. " receive all of stdout; add 2>&1 to the command to include stderr. A command source still delivers on nonzero exit. A failed"
      .. " destination does not stop the others. The first result line is JSON: {handle, source, exit, signal,"
      .. " timed_out, <stream>_bytes, outputs = [{to, delivered, result, error}]}. delivered=true means the"
      .. " destination raised no error. A bash destination fails on nonzero exit."
      .. " unkept says why handle is null; outputs_unkept says why the results were not"
      .. " kept. The data follows. Data past the result size limit loses its middle here, not in the destinations; the"
      .. " handle holds all of it for peek or pipe. On a timeout the output so far is kept and returned with"
      .. " timed_out=true, and no destination runs. Output past 16 MiB or a cancellation before the source finishes"
      .. " keeps nothing; a later cancellation skips the remaining destinations. To wait for a condition, use a loop"
      .. " with timeout_ms: command=\"until make check; do sleep 5; done\". The command must be safe to repeat, and"
      .. " the output holds every attempt. A pipe:N source moves to a new handle that later pipe results do not"
      .. " replace, reported as source. Parameters: from, buffer, command, tool, args, to, show (false returns only"
      .. " the JSON line), name (handle prefix, default tee), timeout_ms (default 120000), release (a handle to free,"
      .. " or all; used alone).",
    input_schema = {
      type = "object",
      properties = {
        from = { type = "string", description = "Handle, optionally /stream." },
        buffer = { type = "string", description = "File path to read through its Neovim buffer." },
        command = { type = "string", description = "Shell command run with bash -lc; reads from/buffer data on stdin." },
        tool = { type = "string", description = "Tool to call; its result is the data." },
        args = { type = "object", description = "Arguments for tool." },
        to = {
          type = "array",
          maxItems = 8,
          description = "Destinations: file paths, or objects that name a tool.",
          items = { anyOf = {
            { type = "string", description = "File path to overwrite with the data." },
            {
              type = "object",
              properties = {
                tool = { type = "string", description = "Destination tool name." },
                field = { type = "string", description = "String argument that receives the data; without it the data must be the JSON input." },
                args = { type = "object", description = "Further arguments; requires field." },
              },
              required = { "tool" },
            },
          } },
        },
        show = { type = "boolean", description = "Return the data (default true)." },
        name = { type = "string", description = "Handle prefix (default tee)." },
        timeout_ms = { type = "integer", description = "Command timeout in milliseconds (default 120000)." },
        release = { type = "string", description = "Handle to free, or all." },
      },
    },
    source = [==[
return function(input, ctx)
  return require("straps.pipeline").tee(input, ctx)
end
]==],
  })

  define({
    name = "tool.peek",
    kind = "tool",
    capability = "read",
    doc = "Return selected lines of some data and keep all of it under a handle. Use it to read part of a handle"
      .. " from capture, tee, pipe or an error, or part of a long tool result or command output. Do not use it to read"
      .. " or search files: read_file and grep do that. Source: from (a handle, optionally /stream), buffer (a file"
      .. " path up to 16 MiB, gated as read_file), tool + args (gated as that tool; not bash, capture, pipe, tee,"
      .. " peek, handles, diff, ask_user, ask_app, context_retrieve, release_image or image producers), or command alone (gated as bash). command with"
      .. " from or buffer transforms that data on stdin. Selection: head=N and tail=N, alone or together; match keeps"
      .. " lines that contain the literal text, before head and tail count; lines=\"120-180\" selects a range and"
      .. " takes no other selector. With no selector, head=10 and tail=10 apply; match alone returns every matching"
      .. " line. When the selected lines exceed the result size limit, the middle ones are left out and counted."
      .. " Reading a handle needs no shell permission. The first result line is JSON: {handle, source, exit, signal,"
      .. " timed_out (the lines are from the output before the timeout), <stream>_bytes, <stream>_lines,"
      .. " final_newline, unkept (why handle is null)}; numbered lines follow, for a command from stdout and stderr"
      .. " separately. A line past 2000 bytes is cut. Pass the handle as from to read other lines without a second"
      .. " run; buffer without command keeps no handle. Parameters: from, buffer, command, tool, args, head, tail,"
      .. " lines, match, name (handle prefix, default peek), timeout_ms (default 120000), release (a handle to free,"
      .. " or all; used alone).",
    input_schema = {
      type = "object",
      properties = {
        from = { type = "string", description = "Handle, optionally /stream." },
        buffer = { type = "string", description = "File path to read through its Neovim buffer." },
        command = { type = "string", description = "Shell command run with bash -lc; reads from/buffer data on stdin." },
        tool = { type = "string", description = "Tool to call; its result is the data." },
        args = { type = "object", description = "Arguments for tool." },
        head = { type = "integer", description = "Number of lines from the start." },
        tail = { type = "integer", description = "Number of lines from the end." },
        lines = { type = "string", description = "Line range such as 120-180, or one line number." },
        match = { type = "string", description = "Literal text that a line must contain." },
        name = { type = "string", description = "Handle prefix (default peek)." },
        timeout_ms = { type = "integer", description = "Command timeout in milliseconds (default 120000)." },
        release = { type = "string", description = "Handle to free, or all." },
      },
    },
    source = [==[
return function(input, ctx)
  return require("straps.pipeline").peek(input, ctx)
end
]==],
  })
end

return M
