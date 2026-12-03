"""A real inbound Roc handler must run while 60 background sends cannot finish."""
from collections import Counter
from http.client import HTTPConnection
from http.server import BaseHTTPRequestHandler
from pathlib import Path
from queue import Queue
import socket
from subprocess import PIPE, Popen
from threading import Event, Lock, Thread

from stress import BUILD, Loopback


def check():
    reached, release = Event(), Event()
    seen = []
    lock = Lock()

    class Peer(BaseHTTPRequestHandler):
        def do_POST(self):
            body = self.rfile.read(int(self.headers['Content-Length']))
            with lock:
                seen.append(body.decode())
                if len(seen) == 60:
                    reached.set()
            if not release.wait(8):
                self.send_error(503)
                return
            self.send_response(200)
            self.send_header('Content-Length', str(len(body)))
            self.end_headers()
            self.wfile.write(body)

        def log_message(self, *args):
            pass

    # Pick a loopback port without disturbing an existing Birdcage instance.
    with socket.socket() as sock:
        sock.bind(('127.0.0.1', 0))
        port = sock.getsockname()[1]
    keys = [f'job-{i}' for i in range(65)]
    with Loopback(('127.0.0.1', 0), Peer) as peer:
        thread = Thread(target=peer.serve_forever)
        thread.start()
        try:
            with Popen([BUILD/'burst', 'listen', f'127.0.0.1:{port}',
                        f'http://127.0.0.1:{peer.server_port}', *keys], stdout=PIPE, text=True) as proc:
                lines = Queue()
                def read_lines():
                    for line in proc.stdout:
                        lines.put(line.strip())
                reader = Thread(target=read_lines)
                reader.start()
                try:
                    assert reached.wait(6), 'never filled the 60 general slots'
                    # Linux exposes io_uring's kernel I/O workers as tasks too.
                    names = [p.read_text().strip() for p in Path(f'/proc/{proc.pid}/task').glob('*/comm')]
                    assert [n for n in names if not n.startswith('iou-wrk-')] == ['burst'], names
                    conn = HTTPConnection('127.0.0.1', port, timeout=2)
                    try:
                        conn.request('GET', '/probe')
                        response = conn.getresponse()
                        assert (response.status, response.read()) == (200, b'foreground')
                    finally:
                        conn.close()
                    with lock:
                        assert len(seen) == 60, 'background work borrowed the reserve'
                    release.set()
                    assert Counter(lines.get(timeout=4) for _ in keys) == Counter(f'ok {k}' for k in keys)
                    assert Counter(seen) == Counter(keys)
                finally:
                    release.set()
                    proc.kill()
                    proc.wait()
                    reader.join()
        finally:
            release.set()
            peer.shutdown()
            thread.join()
    print('Foreground probe passed with 60 blocked background tasks; all 65 completed.')


if __name__ == '__main__':
    check()
