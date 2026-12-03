"""Opt-in load case for the real webserver (it currently binds port 3000)."""
from concurrent.futures import ThreadPoolExecutor
from http.client import HTTPConnection
import json
from pathlib import Path
import socket
import sqlite3
import subprocess
import time


def exercise(build, env, seed):
    messages = [f'web-{seed}-{i}' for i in range(12)]
    token = 'local-stress-token'

    def call(method, path, message=None):
        c = HTTPConnection('127.0.0.1', 3000, timeout=4)
        try:
            c.request(method, path, json.dumps({'message': message}) if message else None,
                      {'Authorization': 'Bearer ' + token})
            reply = c.getresponse()
            return reply.status, reply.read()
        finally:
            c.close()

    def pair(msg):
        status, body = call('POST', '/message', msg)
        assert status == 202, (status, body)
        assert call('GET', '/') == (200, b'Hello, world!')
        return int(json.loads(body)['chat_event_id']), msg

    log = Path(env['HOME'])/'server.log'
    with log.open('w') as output, subprocess.Popen([build/'birdcage-server'], stderr=output,
            env={**env, 'BIRDCAGE_LISTEN': '127.0.0.1:3000', 'BIRDCAGE_API_TOKEN': token}) as proc:
        try:
            end = time.monotonic() + 5
            while 'Listening on http://127.0.0.1:3000' not in log.read_text():
                if proc.poll() is not None or time.monotonic() >= end:
                    raise RuntimeError('Test listener did not bind; no requests sent: ' + log.read_text())
                time.sleep(0.025)
            # One legitimate but incomplete body remains outstanding throughout.
            with socket.create_connection(('127.0.0.1', 3000), timeout=2) as slow:
                slow.sendall(b'POST /message HTTP/1.1\r\nHost: localhost\r\nContent-Length: 16\r\n\r\n{')
                with ThreadPoolExecutor(max_workers=6) as pool:
                    ack = list(pool.map(pair, messages))
        finally:
            proc.terminate()
            try:
                proc.wait(timeout=3)
            except subprocess.TimeoutExpired:
                proc.kill()
                proc.wait()
    db, = Path(env['XDG_STATE_HOME']).rglob('sessions.sqlite3')
    with sqlite3.connect(db) as conn:
        rows = conn.execute("SELECT id, content FROM chat_events WHERE role='user' AND routed=0 AND content LIKE 'web-%'").fetchall()
        assert sorted(rows) == sorted(ack), (rows, ack)
    return len(ack)
