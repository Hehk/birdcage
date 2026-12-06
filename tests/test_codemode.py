"""Offline, real compiler/sandbox. Run via `nix develop -c just test`."""
import json
import os
from pathlib import Path
import signal
import sqlite3
import subprocess
import sys
import tempfile
import time
import unittest
from unittest.mock import patch

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / 'src/core'))
import codemode_runner as runner


class CodemodeTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.dir = Path(self.tmp.name)
        self.ws = self.dir / 'workspace'
        self.ws.mkdir()

    def test_crash_after_sync_before_reply(self):
        body = 'path = Workspace.read!("index.txt")?\nWorkspace.read!(path.trim())'
        (self.ws / 'index.txt').write_text(' second.txt ')
        (self.ws / 'second.txt').write_text('old')
        # Kill the supervisor at the first result boundary, not just the guest.
        pid = os.fork()
        if pid == 0:
            try:
                with patch.object(runner, 'reply', lambda *_: os.kill(os.getpid(), signal.SIGKILL)):
                    runner.invoke(self.ws, '1', body)
            finally:
                os._exit(2)
        self.assertEqual(os.waitstatus_to_exitcode(os.waitpid(pid, 0)[1]), -signal.SIGKILL)
        journal, = self.dir.glob('runs/*/*.jsonl')
        with journal.open('ab') as f:
            f.write(b'{"tool_re')  # partial final append, never delivered
        (self.ws / 'index.txt').write_text('missing')
        value = 'changed after the crash 🐦\n\0hello'
        (self.ws / 'second.txt').write_text(value)
        with patch.object(runner, 'workspace_read', wraps=runner.workspace_read) as live:
            self.assertEqual(runner.invoke(self.ws, '1', body), {'ok': value})
            self.assertEqual([c.args[1] for c in live.call_args_list], ['second.txt'])
            self.assertEqual(runner.invoke(self.ws, '1', body), {'ok': value})
            self.assertEqual(live.call_count, 1)
        self.assertIn('err', runner.invoke(self.ws, '2', body))  # same source, new invocation
        with journal.open('ab') as f:
            f.write(b'bad complete line\n')
        with self.assertRaises(ValueError):
            runner.invoke(self.ws, '1', body)

    def test_same_request_twice_and_recorded_error(self):
        body = '_ = Workspace.read!("x")?\nWorkspace.read!("x")'
        with patch.object(runner, 'workspace_read', side_effect=[{'ok': 'first'}, {'err': 'gone'}]) as live:
            self.assertEqual(runner.invoke(self.ws, 'twice', body), {'err': 'gone'})
            self.assertEqual(live.call_count, 2)
        # A lost terminal append replays both values, including the second Err.
        journal, = self.dir.glob('runs/*/*.jsonl')
        journal.write_bytes(b''.join(journal.read_bytes().splitlines(keepends=True)[:-1]))
        with patch.object(runner, 'workspace_read', side_effect=AssertionError('redispatch')):
            self.assertEqual(runner.invoke(self.ws, 'twice', body), {'err': 'gone'})

    def test_error_and_confinement(self):
        (self.dir / 'secret').write_text('not workspace data')
        (self.ws / 'link').symlink_to(self.dir / 'secret')
        for index, path in enumerate(['link', '../secret', '.', '/etc/passwd']):
            self.assertIn('err', runner.invoke(self.ws, str(index), 'Workspace.read!(' + json.dumps(path) + ')'))
        self.assertIn('compilation failed', runner.invoke(self.ws, 'bad', 'not_a_defined_function(1)')['err'])

    def test_runaway_pure_code_is_stopped(self):
        (self.ws / 'count').write_text('go')
        body = ('n = Workspace.read!("count")?\nvar $i : U64\nvar $i = 0\n'
                'while n == "go" {\n    $i = $i + 1\n}\nOk($i.to_str())')
        with self.assertRaises((RuntimeError, TimeoutError)):
            runner.invoke(self.ws, 'loop', body)
        self.assertEqual(runner.invoke(self.ws, 'other', 'Ok("alive")'), {'ok': 'alive'})

    def test_parent_restart_after_child_finish(self):
        session = 'aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa'
        workspace = self.dir / session / 'workspace'
        workspace.mkdir(parents=True)
        path = workspace / 'index.txt'; path.write_text('before')
        args = [str(ROOT / 'build/worker-test'), 'start', str(self.dir)]
        with subprocess.Popen(args) as proc:
            try:
                deadline = time.monotonic() + 20
                while not (self.dir / 'ready').exists():
                    self.assertIsNone(proc.poll(), 'fixture exited before the crash point')
                    self.assertLess(time.monotonic(), deadline, 'no synced child finish')
                    time.sleep(.02)
            finally:
                proc.kill(); proc.wait()
        path.write_text('after')
        subprocess.run([args[0], 'resume', args[2]], check=True, timeout=20)
        with sqlite3.connect(self.dir / 'sessions.sqlite3') as db:
            for kind, expected in [('tool_call', None), ('tool_result', 'before'), ('turn_finished', 'recovered answer')]:
                self.assertEqual(db.execute('SELECT content FROM worker_session_events WHERE kind=?', [kind]).fetchall(), [(expected,)])
            self.assertEqual(db.execute('SELECT count(*) FROM worker_codemode_v1').fetchone(), (0,))


if __name__ == '__main__':
    unittest.main()
