"""Offline, real compiler/sandbox. Run via `nix develop -c just test`."""
import json
import os
from pathlib import Path
import sqlite3
import subprocess
import tempfile
import time
import unittest

ROOT = Path(__file__).resolve().parents[1]
FIXTURE = str(ROOT / 'build/worker-test')


class CodemodeTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.dir = Path(self.tmp.name)
        self.ws = self.dir / 'workspace'
        self.ws.mkdir()
        (self.ws / 'trace').touch()

    def invoke(self, identity, body, mode='run'):
        p = subprocess.run([FIXTURE, mode, str(self.ws), identity, body],
                           capture_output=True, text=True, check=True, timeout=25)
        return p.stdout.removesuffix('\n')

    def test_crash_after_sync_before_reply(self):
        body = 'path = Workspace.read!("index.txt")?\nWorkspace.read!(path.trim())'
        (self.ws / 'index.txt').write_text(' second.txt ')
        (self.ws / 'second.txt').write_text('old')
        with subprocess.Popen([FIXTURE, 'stop-before-reply', str(self.ws), '1', body]) as p:
            try:
                deadline = time.monotonic() + 20
                while not (self.ws / 'ready').exists():
                    self.assertIsNone(p.poll())
                    self.assertLess(time.monotonic(), deadline)
                    time.sleep(.01)
                with self.assertRaises(subprocess.CalledProcessError):
                    self.invoke('1', body)  # original writer still owns the journal
            finally:
                p.kill(); p.wait()
        journal, = self.dir.glob('runs/*/*.jsonl')
        with journal.open('ab') as f:
            f.write(b'{"tool_re')
        (self.ws / 'index.txt').write_text('missing')
        value = 'changed after the crash 🐦\n\0hello'
        (self.ws / 'second.txt').write_text(value)
        self.assertEqual(self.invoke('1', body), value)
        self.assertEqual(self.invoke('1', body), value)
        self.assertEqual((self.ws / 'trace').read_text(), 'second.txt\n')
        self.assertTrue(self.invoke('2', body).startswith('Error: '))
        with journal.open('ab') as f:
            f.write(b'bad complete line\n')
        with self.assertRaises(subprocess.CalledProcessError):
            self.invoke('1', body)

    def test_same_request_twice_and_recorded_error(self):
        body = '_ = Workspace.read!("x")?\nWorkspace.read!("x")'
        self.assertEqual(self.invoke('twice', body, 'sequence'), 'Error: gone')
        journal, = self.dir.glob('runs/*/*.jsonl')
        journal.write_bytes(b''.join(journal.read_bytes().splitlines(keepends=True)[:-1]))
        self.assertEqual(self.invoke('twice', body), 'Error: gone')
        self.assertEqual((self.ws / 'trace').read_text(), 'x\nx\n')

    def test_error_and_confinement(self):
        (self.dir / 'secret').write_text('not workspace data')
        (self.ws / 'link').symlink_to(self.dir / 'secret')
        for index, path in enumerate(['link', '../secret', '.', '/etc/passwd']):
            body = 'Workspace.read!(' + json.dumps(path) + ')'
            self.assertTrue(self.invoke(str(index), body).startswith('Error: '))
        self.assertIn('compilation failed', self.invoke('bad', 'not_a_defined_function(1)'))

    def test_replay_does_not_repeat_mutations(self):
        body = ('_ = Workspace.write!("x", "old")?\n'
                '_ = Workspace.edit!("x", "old", "new")?\nWorkspace.read!("x")')
        self.assertEqual(self.invoke('mutations', body, 'live'), 'new')
        journal, = self.dir.glob('runs/*/*.jsonl')
        # Lose the terminal record and last read. Only that read should be live.
        journal.write_bytes(b''.join(journal.read_bytes().splitlines(keepends=True)[:-2]))
        (self.ws / 'x').write_text('changed since sync')
        self.assertEqual(self.invoke('mutations', body, 'live'), 'changed since sync')

    def test_mutation_confinement_and_unique_edit(self):
        secret = self.dir / 'secret'
        secret.write_text('original')
        (self.ws / 'link').symlink_to(secret)
        for n, path in enumerate(['link', '../secret', str(secret)]):
            for op, args in [('write', '"replaced"'), ('edit', '"original", "changed"')]:
                body = f'Workspace.{op}!({json.dumps(path)}, {args})'
                self.assertTrue(self.invoke(f'{op}{n}', body, 'live').startswith('Error: '))
        self.assertEqual(secret.read_text(), 'original')
        (self.ws / 'x').write_text('repeat repeat')
        self.assertIn('more than once', self.invoke('edit', 'Workspace.edit!("x", "repeat", "x")', 'live'))
        self.assertEqual((self.ws / 'x').read_text(), 'repeat repeat')

    def test_bash_confinement_and_replay(self):
        (self.dir / 'secret').write_text('outside')
        (self.ws / 'link').symlink_to(self.dir / 'secret')
        command = ('set -eu; test "$PWD" = /workspace; test ! -e link; '
                   'test ! -e ../runs; test ! -v BIRDCAGE_TEST_SECRET; '
                   'printf x >> count; cat count; echo stderr >&2; '
                   'readlink /proc/self/ns/net; exit 7')
        body = 'Workspace.bash!(' + json.dumps(command) + ')'
        p = subprocess.run([FIXTURE, 'live', str(self.ws), 'shell', body],
                           capture_output=True, text=True, check=True, timeout=15,
                           env={**os.environ, 'BIRDCAGE_TEST_SECRET': 'private'})
        output = p.stdout.removesuffix('\n')
        self.assertRegex(output, r'^exit status: 7\nxstderr\nnet:\[\d+\]\n$')
        self.assertNotIn(os.readlink('/proc/self/ns/net'), output)
        journal, = self.dir.glob('runs/*/*.jsonl')
        journal.write_bytes(b''.join(journal.read_bytes().splitlines(keepends=True)[:-1]))
        self.assertEqual(self.invoke('shell', body, 'live'), output)
        self.assertEqual((self.ws / 'count').read_text(), 'x')

    def test_bash_stops_when_worker_dies(self):
        body = 'Workspace.bash!("(sleep 1; touch survived) & touch ready; wait")'
        with subprocess.Popen([FIXTURE, 'live', str(self.ws), 'shell', body]) as worker:
            try:
                deadline = time.monotonic() + 10
                while not (self.ws / 'ready').exists():
                    self.assertIsNone(worker.poll())
                    self.assertLess(time.monotonic(), deadline)
                    time.sleep(.01)
            finally:
                worker.kill(); worker.wait()
        time.sleep(1.2)
        self.assertFalse((self.ws / 'survived').exists())

    def test_runaway_pure_code_is_stopped(self):
        (self.ws / 'count').write_text('go')
        body = ('n = Workspace.read!("count")?\nvar $i : U64\nvar $i = 0\n'
                'while n == "go" {\n    $i = $i + 1\n}\nOk($i.to_str())')
        with self.assertRaises(subprocess.CalledProcessError):
            self.invoke('loop', body)
        self.assertEqual(self.invoke('other', 'Ok("alive")'), 'alive')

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
