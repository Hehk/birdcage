"""Neither request gets a response until the other has reached the server."""
import os
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from subprocess import run
from threading import Barrier, Event, Thread

both = Barrier(2, timeout=2)
stalled = Event()
release = Event()


class Handler(BaseHTTPRequestHandler):
    def do_GET(self):
        stalled.set()
        release.wait(5)

    def do_POST(self):
        assert self.headers['X-Test'] == 'overlap'
        assert self.rfile.read(2) == bytes([0, 255])
        both.wait()
        self.send_response(302)
        self.send_header('Location', '/must-not-follow')
        self.end_headers()
        self.wfile.write(bytes([255, 0]))


with ThreadingHTTPServer(('127.0.0.1', 0), Handler) as server:
    Thread(target=server.serve_forever, daemon=True).start()
    result = run(['build/concurrency', f'http://127.0.0.1:{server.server_port}/'],
                 check=True, timeout=6, stdout=-1, env={**os.environ, 'no_proxy': '127.0.0.1'})
    assert result.stdout.splitlines() == [b'response', b'response']
    try:
        run(['build/concurrency', 'timeout', f'http://127.0.0.1:{server.server_port}/'],
            check=True, timeout=3)
        assert stalled.is_set()
    finally:
        release.set()
