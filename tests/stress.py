"""Offline concurrency checks; build with `just stress-prepare` before traveling."""
import argparse
from collections import Counter
from concurrent.futures import ThreadPoolExecutor
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import json
import os
from pathlib import Path
import random
import sqlite3
import subprocess
from tempfile import TemporaryDirectory
from threading import Event, Lock, Thread
import time

from priority_model import explore
from web_load import exercise as web_load

ROOT = Path(__file__).resolve().parents[1]
BUILD = ROOT / 'build'


class Loopback(ThreadingHTTPServer):
    request_queue_size = 128


def burst(rng, size, env, trace):
    keys = [('nested' if rng.randrange(2) else 'direct') + f'-{i}-{rng.getrandbits(64):016x}'
            for i in range(size)]
    rng.shuffle(keys)
    delays = {k: rng.randrange(8) / 1000 for k in keys}
    # Characterization of the *current* network pool, not the intended queue.
    capacity = 64
    admitted = min(size, capacity)
    seen, lines, rejected = [], [], []
    trace.update(size=size, keys=keys, seen=seen, completions=lines)
    lock, release = Lock(), Event()

    def check_gate():
        if len(seen) == admitted and len(rejected) == size - admitted:
            release.set()

    class Peer(BaseHTTPRequestHandler):
        def do_POST(self):
            key = self.path[1:]
            self.connection.settimeout(3)
            if key not in delays or self.rfile.read(int(self.headers['Content-Length'])) != key.encode():
                self.send_error(400)
                return
            with lock:
                seen.append(key)
                check_gate()
            if not release.wait(8):
                self.send_error(503, 'burst did not arrive')
                return
            time.sleep(delays[key])
            self.send_response(200)
            self.send_header('Content-Length', str(len(key)))
            self.end_headers()
            self.wfile.write(key.encode())

        def log_message(self, *args):
            pass

    def collect(stdout):
        for line in stdout:
            result = line.strip().split()
            with lock:
                lines.append(result)
                if len(result) == 2 and result[0] == 'ConcurrencyUnavailable':
                    rejected.append(result[1])
                    check_gate()

    with Loopback(('127.0.0.1', 0), Peer) as server:
        serving = Thread(target=server.serve_forever, args=(0.025,))
        serving.start()
        try:
            with subprocess.Popen([BUILD/'burst', f'http://127.0.0.1:{server.server_port}', *keys],
                                  env=env, stdout=subprocess.PIPE, text=True) as proc:
                reader = Thread(target=collect, args=(proc.stdout,))
                reader.start()
                try:
                    code = proc.wait(timeout=14)
                finally:
                    release.set()
                    if proc.poll() is None:
                        proc.kill()
                    proc.wait()
                    reader.join()
        finally:
            release.set()
            server.shutdown()
            serving.join()
    assert code == 0 and all(len(line) == 2 for line in lines), trace
    assert Counter(k for _, k in lines) == Counter(keys), trace
    assert Counter(k for status, k in lines if status == 'ok') == Counter(seen), trace
    assert len(seen) == admitted and len(rejected) == size - admitted, trace


def submissions(rng, env, trace):
    # Initialize first: exercise concurrent message commits, not database creation.
    def submit(msg):
        result = subprocess.run([BUILD/'birdcage', 'message', msg], env=env,
                                check=True, timeout=12, capture_output=True, text=True)
        prefix, sep, value = result.stdout.strip().partition(': ')
        assert (prefix, sep) == ('chat_event_id', ': '), result.stdout
        return int(value), msg

    messages = [f'{i}: ' + rng.choice(['two words', '🦜', "a\'b", 'line\nbreak']) * rng.randint(1, 64)
                for i in range(rng.randint(8, 24))]
    trace['db_messages'] = messages
    rows = [submit(messages[0])]
    with ThreadPoolExecutor(max_workers=4) as pool:
        rows.extend(pool.map(submit, messages[1:]))
    db, = Path(env['XDG_STATE_HOME']).rglob('sessions.sqlite3')
    with sqlite3.connect(db) as conn:
        assert conn.execute('PRAGMA integrity_check').fetchall() == [('ok',)]
        assert not conn.execute('PRAGMA foreign_key_check').fetchall()
        actual = conn.execute("SELECT id, content FROM chat_events WHERE role='user' AND routed=0").fetchall()
        assert sorted(actual) == sorted(rows), (actual, rows)
    return len(rows)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--seed', type=int, default=1, help='first case seed')
    parser.add_argument('--rounds', type=int, default=8, help='run consecutive seeds; each round has its own temp DB')
    parser.add_argument('--web', action='store_true', help='also test the real server; requires port 3000 free')
    args = parser.parse_args()
    if not __debug__:
        parser.error('assertions must be enabled (no python -O)')
    if not 1 <= args.rounds <= 10000:
        parser.error('--rounds must be 1..10000')
    binaries = ['burst', 'birdcage'] + (['birdcage-server'] if args.web else [])
    for name in binaries:
        if not os.access(BUILD/name, os.X_OK):
            parser.error('missing binary; run `nix develop --command just stress-prepare` first')
    explore()
    total_jobs = total_rows = 0
    for seed in range(args.seed, args.seed + args.rounds):
        rng = random.Random(seed)
        # Exercise both sides of the real host's present admission boundary.
        n = (63, 64, 65, rng.randint(2, 32))[seed % 4]
        trace = {'seed': seed, 'web': args.web}
        print(f'seed={seed} burst={n}', flush=True)
        try:
            with TemporaryDirectory() as tmp:
                env = {**os.environ, 'HOME': tmp, 'XDG_STATE_HOME': tmp, 'OPENAI_API_KEY': '', 'BIRDCAGE_API_TOKEN': ''}
                burst(rng, n, env, trace)
                total_rows += submissions(rng, env, trace)
                if args.web:
                    total_rows += web_load(BUILD, env, seed)
                total_jobs += n
        except Exception:
            artifact = BUILD/f'stress-failure-{seed}.json'
            artifact.write_text(json.dumps(trace, indent=2))
            flags = ' --web' if args.web else ''
            print(f'FAIL: {artifact}; replay with --seed {seed} --rounds 1{flags}', flush=True)
            raise
    print(f'PASS: {args.rounds} seeds, {total_jobs} HTTP tasks, {total_rows} committed messages', flush=True)


if __name__ == '__main__':
    main()
