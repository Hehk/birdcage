"""Exercise direct dispatch, restart recovery and per-session turns on loopback."""
from contextlib import contextmanager
from http.client import HTTPConnection
import json
import os
from pathlib import Path
import socket
import sqlite3
import subprocess
from tempfile import TemporaryDirectory
from time import monotonic, sleep
from model_stub import model


@contextmanager
def server(tmp, config, binary):
    with socket.socket() as sock:
        sock.bind(('127.0.0.1', 0))
        port = sock.getsockname()[1]
    def post(msg, session=None):
        c = HTTPConnection('127.0.0.1', port, timeout=3)
        try:
            payload = {'message': msg}
            if session:
                payload['session_id'] = session
            c.request('POST', '/message', json.dumps(payload), {'Authorization': 'Bearer test'})
            r = c.getresponse()
            return r.status, r.read()
        finally:
            c.close()
    address = f'127.0.0.1:{port}'
    with subprocess.Popen([binary], env={**os.environ, **config, 'BIRDCAGE_LISTEN': address,
            'BIRDCAGE_API_TOKEN': 'test', 'HOME': tmp, 'XDG_STATE_HOME': tmp}) as host:
        try:
            end = monotonic()+4
            while True:
                try:
                    with socket.create_connection(('127.0.0.1', port), timeout=.2):
                        break
                except ConnectionRefusedError:
                    assert host.poll() is None and monotonic() < end
                    sleep(.01)
            yield post
        finally:
            host.terminate()


def check(binary='build/birdcage-server'):
    with TemporaryDirectory() as tmp, model() as (config, routes, release):
        with server(tmp, {**config, 'OPENAI_API_KEY': ''}, binary) as post:
            assert post('no key')[0] == 503
        db, = Path(tmp).rglob('sessions.sqlite3')
        session = '00000000-0000-4000-8000-00000000000a'
        with sqlite3.connect(db, isolation_level=None) as conn:
            one = lambda sql: conn.execute(sql).fetchone()[0]
            assert one('SELECT count(*) FROM chat_events') == 0
            conn.execute('INSERT INTO worker_sessions VALUES (?)', (session,))
            with server(tmp, config, binary) as post:
                conn.execute("INSERT INTO chat_events(role,content) VALUES ('user','recover on restart')")
                assert post('live')[0] == 202
                assert routes.get(timeout=3) == 'live'
                release.set()
                assert post('session task', session)[0] == 202
                assert post('not a session', 'invalid')[0] == 404
                end = monotonic()+4
                while not one("SELECT count(*) FROM worker_session_events WHERE kind='turn_finished'"):
                    assert monotonic() < end
                    sleep(.01)
                assert one("SELECT routed FROM chat_events WHERE content='recover on restart'") == 0
                assert routes.empty(), 'normal submission scanned unrelated work'
            with server(tmp, config, binary):
                assert routes.get(timeout=3) == 'recover on restart'
                end = monotonic()+4
                while not one("SELECT routed FROM chat_events WHERE content='recover on restart'"):
                    assert monotonic() < end
                    sleep(.01)
                assert one("SELECT count(*) FROM worker_session_events WHERE kind='turn_finished'") == 1
    print('Direct dispatch and startup-only recovery passed.')


if __name__ == '__main__':
    import sys
    check(*sys.argv[1:])
