local M = {}

function M.register()
  local define = require("straps.registry").define_default

  define({
    name = "tool.capture",
    kind = "tool",
    capability = "read",
    doc = "Keep a command's output, a live file buffer or a tool result in this session's memory under a handle, without"
      .. " putting the data in the transcript. Give exactly one source: command (shell, run like bash and gated as"
      .. " bash), buffer (a file path, read through its buffer including unsaved edits, gated as read_file), or tool +"
      .. " args (any tool offered to this session except capture/pipe, gated as that tool). Returns {handle, exit,"
      .. " stdout_bytes, stderr_bytes} for a command, content_bytes for a buffer, result_bytes for a tool. Pass the"
      .. " handle to pipe as from (\"<handle>\" or \"<handle>/<stream>\"; streams stdout, stderr, content, result, and"
      .. " output or error in pipe:N diagnostics) as often as needed, so an"
      .. " expensive run happens once. A nonzero exit keeps no capture unless allow_failure=true; its stdout and"
      .. " stderr are kept as the pipe:N diagnostic handle named in the error. Output past 16 MiB, a timeout or"
      .. " cancellation keeps nothing. command and buffer require the default bash and read_file tools. Handles"
      .. " belong to this session only and are dropped when it closes;"
      .. " a session holds at most 32 handles and 64 MiB. release=\"<handle>\" or \"all\" frees them. Parameters:"
      .. " command, buffer, tool, args, name (handle prefix, default capture), timeout_ms (default 120000),"
      .. " allow_failure, release.",
    input_schema = {
      type = "object",
      properties = {
        command = { type = "string", description = "Shell command run with bash -lc." },
        buffer = { type = "string", description = "File path to snapshot through its Neovim buffer." },
        tool = { type = "string", description = "Tool to call; its result is kept as the result stream." },
        args = { type = "object", description = "Arguments for tool." },
        name = { type = "string", description = "Handle prefix (default capture)." },
        timeout_ms = { type = "integer", description = "Command timeout in milliseconds (default 120000)." },
        allow_failure = { type = "boolean", description = "Keep the output of a command that exits nonzero." },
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
      .. " that writes its input into a transcript (transcript_excise, send_message, spawn, fork) puts it there. Source:"
      .. " from (a capture handle, optionally /stream), buffer (a file path, read through its buffer, gated as"
      .. " read_file), or command alone. command with from or buffer transforms the data on stdin; every command is"
      .. " gated as bash. Without field, the data must be a JSON object that is the destination's whole input (omit"
      .. " args). With field=\"<name>\", the data fills that string argument and args supplies the rest. The input is"
      .. " validated against the destination's schema, then the destination (a tool offered to this session) is"
      .. " gated and run as its own call; when"
      .. " its confirmation would clip the input, or a command that needs confirmation reads data on stdin, the full"
      .. " input opens in a split while the confirmation waits. Returns {delivered, to, input_bytes, result}, where"
      .. " result is \"pipe:N/result\" holding the destination's own result, or null when it could not be kept. A"
      .. " failed command, invalid input or cancellation stop before the destination runs; failure diagnostics are"
      .. " kept as a pipe:N handle named in the error. Only one pipe:N handle exists at a time: the next pipe call or"
      .. " failure diagnostic replaces it. Parameters: from, buffer, command, to (required), args, field, timeout_ms"
      .. " (default 120000).",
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
end

return M
