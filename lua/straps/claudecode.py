from contextlib import contextmanager
import json
import os
from pathlib import Path
import signal
import subprocess
import sys
import tempfile


PREFIX = 'mcp__straps__'


class Failure(Exception):
    pass


def require(condition, message='Invalid Claude Code response'):
    if not condition:
        raise Failure(message)


def send(message, stream=sys.stdout):
    print(json.dumps(message, allow_nan=False), file=stream, flush=True)


def serve():
    tools = json.loads(Path('tools.json').read_text())
    for line in sys.stdin:
        request = json.loads(line)
        if 'id' not in request:
            continue
        reply = dict(jsonrpc='2.0', id=request['id'])
        if request['method'] == 'initialize':
            reply['result'] = dict(protocolVersion=request['params']['protocolVersion'], capabilities={'tools': {}},
                                   serverInfo=dict(name='straps', version='1'))
        elif request['method'] == 'tools/list':
            reply['result'] = dict(tools=tools)
        else:
            reply['error'] = dict(code=-32601, message='Straps owns tool execution')
        send(reply)


def arguments(cli, root, request):
    tools = [dict(name=t['name'], description=t['description'], inputSchema=t['input_schema']) for t in request['tools']]
    (root / 'tools.json').write_text(json.dumps(tools))
    prompt = root / 'system.txt'
    prompt.write_text(request['system'], encoding='utf-8')
    servers = {}
    if tools:
        servers['straps'] = dict(command=sys.executable, args=['-I', str(Path(__file__).resolve()), '--mcp'])
    args = [cli, '-p', '--model', request['model'], '--input-format', 'stream-json', '--output-format', 'stream-json',
            '--verbose', '--include-partial-messages', '--tools', '', '--setting-sources', '', '--strict-mcp-config',
            '--disable-slash-commands', '--max-turns', '1', '--permission-mode', 'dontAsk', '--no-session-persistence',
            '--mcp-config', json.dumps(dict(mcpServers=servers)), '--system-prompt-file', str(prompt)]
    if request.get('effort') not in (None, 'off'):
        args.extend(['--effort', request['effort']])
    return args


def replay(child, messages):
    for index, message in enumerate(messages):
        frame = dict(type=message['role'], message=message, parent_tool_use_id=None)
        if message['role'] == 'user':
            frame.update(text_not_typed=True, shouldQuery=index == len(messages) - 1)
        else:
            for block in message['content']:
                if block['type'] == 'tool_use':
                    block['name'] = PREFIX + block['name']
        send(frame, child.stdin)
        if frame.get('shouldQuery') is False:
            for line in child.stdout:
                event = json.loads(line)
                if event['type'] == 'result':
                    require(event['subtype'] == 'success' and event['num_turns'] == 0 and not event.get('is_error'),
                            'Claude Code rejected conversation history')
                    break
                require(event['type'] in ('system', 'rate_limit_event'), 'Unexpected inference during replay')
            else:
                raise Failure('Claude Code did not acknowledge history')
    child.stdin.close()


def response(lines, tools):
    blocks, denials, names = [], [], {PREFIX + tool['name'] for tool in tools}
    current = reason = terminal = None
    started = stopped = False
    next_index = 0
    for line in lines:
        frame = json.loads(line)
        require(terminal is None, 'Unexpected output after Claude Code result')
        if frame['type'] == 'result':
            terminal = frame
            continue
        if frame['type'] != 'stream_event':
            require(frame['type'] in ('system', 'assistant', 'user', 'rate_limit_event') and not frame.get('error'))
            continue
        event = frame['event']
        kind = event['type']
        require(not stopped, 'Claude Code issued another model request')
        if kind == 'message_start':
            require(not started)
            started = True
            continue
        require(started)
        if kind == 'content_block_start':
            require(current is None and not reason)
            current = event['content_block']
            index = event['index']
            require(type(index) is int and index == next_index)
            next_index += 1
            require(current['type'] in ('text', 'tool_use', 'thinking', 'redacted_thinking'), 'Unsupported Claude Code block')
            fragments = []
        elif kind == 'content_block_delta':
            require(current and event['index'] == index)
            delta = event['delta']
            if current['type'] == 'text':
                require(delta['type'] == 'text_delta')
                fragments.append(delta['text'])
                if not denials:
                    send(dict(type='text_delta', text=delta['text'], output_index=index))
            elif current['type'] == 'tool_use':
                require(delta['type'] == 'input_json_delta')
                fragments.append(delta['partial_json'])
        elif kind == 'content_block_stop':
            require(current and event['index'] == index)
            if current['type'] == 'text':
                blocks.append(dict(type='text', text=current.get('text', '') + ''.join(fragments), output_index=index))
            elif current['type'] == 'tool_use':
                name, ident = current['name'], current['id']
                require(name in names and ident and not any(d['tool_use_id'] == ident for d in denials), 'Unexpected Claude Code tool')
                data = json.loads(''.join(fragments)) if fragments else current['input']
                require(isinstance(data, dict))
                denials.append(dict(tool_name=name, tool_use_id=ident, tool_input=data))
                blocks.append(dict(type='tool_use', name=name[len(PREFIX):], id=ident, input=data))
            current = None
        elif kind == 'message_delta':
            require(current is None and not reason)
            reason = event['delta']['stop_reason']
        elif kind == 'message_stop':
            require(reason and current is None)
            stopped = True
        else:
            raise Failure('Unexpected Claude Code stream event')
    require(stopped and blocks and terminal and terminal['stop_reason'] == reason, 'Claude Code returned an incomplete response')
    if denials:
        require(reason == 'tool_use' and terminal['subtype'] == 'error_max_turns'
                and json.dumps(terminal.get('permission_denials'), sort_keys=True) == json.dumps(denials, sort_keys=True),
                'Claude Code did not deny the requested tools')
    else:
        require(reason == 'end_turn' and terminal['subtype'] == 'success' and not terminal.get('is_error'), 'Claude Code request failed')
    return dict(type='result', content=blocks, stop_reason=reason, complete=True, usage=terminal['usage'])


@contextmanager
def process(args, root, env, stdin):
    cancelled = False

    def defer(*_):
        nonlocal cancelled
        cancelled = True

    child = None
    previous = signal.signal(signal.SIGTERM, defer)
    try:
        child = subprocess.Popen(args, cwd=root, env=env, start_new_session=True, stdin=stdin,
                                 stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, encoding='utf-8')
        signal.signal(signal.SIGTERM, previous)
        if cancelled:
            terminate()
        yield child
    finally:
        signal.signal(signal.SIGTERM, defer)
        try:
            if child is not None:
                try:
                    os.killpg(child.pid, signal.SIGKILL)
                except ProcessLookupError:
                    pass
                child.wait()
                child.stdout.close()
                if child.stdin:
                    child.stdin.close()
        finally:
            signal.signal(signal.SIGTERM, previous)
        if cancelled:
            terminate()

def run(cli, root, request):
    env = dict(os.environ, CLAUDE_CODE_DISABLE_AUTO_MEMORY='1', CLAUDE_CODE_DISABLE_CLAUDE_MDS='1',
               CLAUDE_CODE_MAX_RETRIES='0', ENABLE_TOOL_SEARCH='false', CLAUDE_CODE_MAX_OUTPUT_TOKENS=str(request['max_tokens']))
    if request.get('budget_tokens'):
        env.update(CLAUDE_CODE_DISABLE_ADAPTIVE_THINKING='1', MAX_THINKING_TOKENS=str(request['budget_tokens']))
    elif request.get('effort') == 'off':
        env['MAX_THINKING_TOKENS'] = '0'
    with process([cli, '--setting-sources', '', 'auth', 'status'], root, env, subprocess.DEVNULL) as status:
        output, _ = status.communicate(timeout=15)
        login = json.loads(output) if not status.returncode else {}
    require(login.get('loggedIn') is True and login.get('authMethod') == 'claude.ai'
            and login.get('apiProvider', 'firstParty') == 'firstParty' and login.get('apiKeySource') in (None, 'none'),
            'Sign in to claude.ai with claude auth login')
    with process(arguments(cli, root, request), root, env, subprocess.PIPE) as child:
        replay(child, request['messages'])
        result = response(child.stdout, request['tools'])
        require(child.wait() == (1 if result['stop_reason'] == 'tool_use' else 0), 'Claude Code exited with an unexpected status')
        return result


def terminate(*_):
    raise SystemExit(1)


if __name__ == '__main__':
    if sys.argv[1] == '--mcp':
        serve()
    else:
        signal.signal(signal.SIGTERM, terminate)
        try:
            with tempfile.TemporaryDirectory() as tmp:
                send(run(sys.argv[1], Path(tmp), json.load(sys.stdin)))
        except Exception as exc:
            message = str(exc) if isinstance(exc, Failure) else 'Claude Code protocol failed. Check the CLI version and login.'
            send(dict(type='error', message=message))
            sys.exit(1)
