"""Local Responses endpoint. Block routing replies until the test releases them."""
from contextlib import contextmanager
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import json
from queue import Queue
from threading import Event, Thread


@contextmanager
def model():
    routes, release = Queue(), Event()

    class Handler(BaseHTTPRequestHandler):
        def do_POST(self):
            request = json.loads(self.rfile.read(int(self.headers['Content-Length'])))
            if request.get('text', {}).get('format', {}).get('name') == 'routing_decision':
                msg = json.loads(request['input'][-1]['content'])['message']
                routes.put(msg)
                assert release.wait(8)
                answer = json.dumps({'kind': 'clarify', 'question': 'clarify ' + msg,
                                     'acknowledgment': '', 'instructions': []})
            else:
                answer = 'worker completed'
            body = json.dumps({'status': 'completed', 'output': [{'type': 'message', 'content': [
                {'type': 'output_text', 'text': answer}]}]}).encode()
            self.send_response(200)
            self.send_header('Content-Length', str(len(body)))
            self.end_headers()
            self.wfile.write(body)

        def log_message(self, *_):
            pass

    with ThreadingHTTPServer(('127.0.0.1', 0), Handler) as server:
        thread = Thread(target=server.serve_forever, kwargs={'poll_interval': .02})
        thread.start()
        try:
            yield {'OPENAI_API_KEY': 'offline-test', 'no_proxy': '127.0.0.1',
                   'BIRDCAGE_RESPONSES_URL': f'http://127.0.0.1:{server.server_port}/v1/responses'}, routes, release
        finally:
            release.set()
            server.shutdown()
            thread.join()
