import importlib.util
import json
import os
from pathlib import Path
import signal
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch


path = Path(__file__).resolve().parents[1] / 'lua/straps/claudecode.py'
spec = importlib.util.spec_from_file_location('claudecode', path)
cli = importlib.util.module_from_spec(spec)
spec.loader.exec_module(cli)


def stream(index):
    events = [dict(type='message_start'), dict(type='content_block_start', index=index, content_block=dict(type='text', text='ok')),
              dict(type='content_block_stop', index=index), dict(type='message_delta', delta=dict(stop_reason='end_turn')),
              dict(type='message_stop')]
    for event in events:
        yield json.dumps(dict(type='stream_event', event=event))
    yield json.dumps(dict(type='result', subtype='success', stop_reason='end_turn', usage={}))


class Transport(unittest.TestCase):
    def test_block_sequence(self):
        self.assertEqual(cli.response(stream(0), [])['content'][0]['text'], 'ok')
        frames = list(stream(0))
        for malformed in (stream(1), frames[:3] + frames[1:], frames[:-1], frames + frames, ['{"type":"error"}'] + frames,
                          frames[:1] + ['{"type":"stream_event","event":{"type":"error"}}'] + frames[1:]):
            with self.subTest(frames=malformed), self.assertRaises(cli.Failure):
                cli.response(malformed, [])

    def test_denial_types(self):
        frames = list(map(json.loads, stream(0)))
        name = cli.PREFIX + 'read'
        frames[1]['event']['content_block'] = dict(type='tool_use', id='a', name=name, input={'x': 1})
        frames[3]['event']['delta']['stop_reason'] = 'tool_use'
        denial = dict(tool_name=name, tool_use_id='a', tool_input={'x': 1})
        frames[-1].update(stop_reason='tool_use', subtype='error_max_turns', permission_denials=[denial])
        tools = [dict(name='read')]
        self.assertEqual(cli.response(map(json.dumps, frames), tools)['content'][0]['name'], 'read')
        denial['tool_input']['x'] = True
        with self.assertRaises(cli.Failure):
            cli.response(map(json.dumps, frames), tools)

    def test_cancel_during_launch(self):
        launch = subprocess.Popen
        children = []

        def interrupt(*args, **kwargs):
            child = launch([sys.executable, '-I', '-c', 'import time; time.sleep(10)'], **kwargs)
            children.append(child)
            os.kill(os.getpid(), signal.SIGTERM)
            return child

        previous = signal.signal(signal.SIGTERM, cli.terminate)
        try:
            with tempfile.TemporaryDirectory() as tmp, patch.object(subprocess, 'Popen', interrupt), self.assertRaises(SystemExit):
                cli.run('claude', Path(tmp), dict(max_tokens=256))
            self.assertEqual(children[0].poll(), -signal.SIGKILL)
        finally:
            signal.signal(signal.SIGTERM, previous)
            for child in children:
                child.kill()
                child.wait()
                child.stdout.close()

    def test_auth_conflict(self):
        with tempfile.TemporaryDirectory() as tmp:
            fake = Path(tmp) / 'claude'
            login = dict(loggedIn=True, authMethod='claude.ai', apiProvider='firstParty', apiKeySource='ANTHROPIC_API_KEY')
            fake.write_text("#!/bin/sh\necho '" + json.dumps(login) + "'\n")
            fake.chmod(0o700)
            with self.assertRaisesRegex(cli.Failure, 'Sign in'):
                cli.run(str(fake), Path(tmp), dict(max_tokens=256))

    def test_mcp_cannot_execute(self):
        with tempfile.TemporaryDirectory() as tmp:
            Path(tmp, 'tools.json').write_text('[]')
            frame = json.dumps(dict(id=1, method='tools/call')) + '\n'
            reply = subprocess.check_output([sys.executable, '-I', path, '--mcp'], cwd=tmp, input=frame, text=True)
            self.assertEqual(json.loads(reply)['error']['code'], -32601)


if __name__ == '__main__':
    unittest.main()
