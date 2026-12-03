"""A separate process owns the WAL writer while the real server handles GET /."""
from model_stub import model
from concurrent.futures import ThreadPoolExecutor
from http.client import HTTPConnection
import json
import os
from pathlib import Path
import socket
import sqlite3
import subprocess
import sys
from tempfile import TemporaryDirectory
from time import monotonic, sleep


def check(binary):
    with socket.socket() as sock:
        sock.bind(('127.0.0.1', 0))
        port = sock.getsockname()[1]

    def request(method, path, message=None):
        conn = HTTPConnection('127.0.0.1', port, timeout=5)
        try:
            conn.request(method, path, json.dumps({'message': message}) if message else None,
                         {'Authorization': 'Bearer test'})
            reply = conn.getresponse()
            return reply.status, reply.read()
        finally:
            conn.close()

    with TemporaryDirectory() as tmp, model() as (config, _, release_model):
        release_model.set()
        env = {**os.environ, 'HOME': tmp, 'XDG_STATE_HOME': tmp, **config,
               'BIRDCAGE_API_TOKEN': 'test', 'BIRDCAGE_LISTEN': f'127.0.0.1:{port}'}
        with subprocess.Popen([binary], env=env) as host:
            try:
                end = monotonic() + 5
                while True:
                    try:
                        assert request('GET', '/') == (200, b'Hello, world!')
                        break
                    except ConnectionRefusedError:
                        assert host.poll() is None and monotonic() < end
                        sleep(.01)
                db, = Path(tmp).rglob('sessions.sqlite3')
                with sqlite3.connect(db, isolation_level=None) as writer, ThreadPoolExecutor(1) as pool:
                    for release in (True, False):
                        writer.execute('BEGIN IMMEDIATE')
                        future = pool.submit(request, 'POST', '/message', str(release))
                        # Observe *this request's* connection open before probing. No
                        # coordinator or other DB connection exists in this server.
                        end = monotonic() + 1
                        while db not in [p.resolve() for p in Path(f'/proc/{host.pid}/fd').iterdir()]:
                            assert not future.done() and monotonic() < end
                            sleep(.005)
                        start = monotonic()
                        assert request('GET', '/') == (200, b'Hello, world!')
                        assert monotonic() - start < 1, 'GET stalled behind SQLite busy retry'
                        assert not future.done(), 'writer did not wait independently of GET'
                        if release:
                            writer.execute('COMMIT')
                            assert future.result(timeout=2)[0] == 202
                        else:
                            assert future.result(timeout=3)[0] != 202
                            writer.execute('ROLLBACK')
                    rows = writer.execute("SELECT content FROM chat_events WHERE role='user'")
                    assert rows.fetchall() == [('True',)]
            finally:
                host.terminate()
    print('SQLite lock wait yielded: GET responded; release committed once; expiry wrote nothing.')


if __name__ == '__main__':
    check(sys.argv[1] if len(sys.argv) > 1 else 'build/birdcage-server')
