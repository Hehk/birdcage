"""Replay synced outcomes in order. A crash before sync can repeat the last effect.

Assumes pinned native code, fixed input, serial hosted calls and one journal writer.
Only the body is model-written. Run from the trusted Birdcage checkout with python -I.
"""
import ctypes
import fcntl
import hashlib
import json
import os
import stat
import signal
import sys
import tempfile
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[2] / 'platform'))
from codemode_sandbox import LIMIT, compile_body, receive, reply, run_guest

MAX_RECORDS = 128
MAX_LOG = 8 << 20


def sha(data):
    return hashlib.sha256(data).hexdigest()


def sync_dir(path):
    fd = os.open(path, os.O_DIRECTORY)
    try:
        os.fsync(fd)
    finally:
        os.close(fd)


def workspace_read(root_fd, name):
    # Same openat2 constraints as platform/files.zig: beneath, no symlinks or mounts.
    if not name or '\0' in name or name.startswith('/') or '..' in name.split('/'):
        return {'err': 'InvalidPath'}
    how = (ctypes.c_uint64 * 3)(os.O_RDONLY | os.O_NONBLOCK | os.O_CLOEXEC, 0, 0x08 | 0x04 | 0x01)
    libc = ctypes.CDLL(None, use_errno=True)
    fd = libc.syscall(437, root_fd, name.encode(), ctypes.byref(how), ctypes.sizeof(how))
    if fd < 0:
        return {'err': os.strerror(ctypes.get_errno())}
    try:
        if not stat.S_ISREG(os.fstat(fd).st_mode):
            return {'err': 'NotRegularFile'}
        with os.fdopen(fd, 'rb', closefd=False) as f:
            data = f.read(LIMIT + 1)
    finally:
        os.close(fd)
    if len(data) > LIMIT:
        return {'err': 'TooLarge'}
    try:
        return {'ok': data.decode()}
    except UnicodeError:
        return {'err': 'InvalidUtf8'}


def append(log, record):
    line = (json.dumps(record, ensure_ascii=False, separators=(',', ':')) + '\n').encode()
    if log.tell() + len(line) > MAX_LOG:
        raise ValueError('journal quota exceeded')
    log.write(line); log.flush(); os.fsync(log.fileno())


def load(log):
    log.seek(0)
    data = log.read(MAX_LOG + 1)
    if len(data) > MAX_LOG:
        raise ValueError('oversized journal')
    end = data.rfind(b'\n') + 1
    # Only a partial final append may be removed. A bad complete line is fatal.
    records = [json.loads(line) for line in data[:end].split(b'\n')[:-1]]
    log.truncate(end); log.seek(end); os.fsync(log.fileno())
    return records


def outcome(entry):
    if not isinstance(entry, dict) or set(entry) not in ({'ok'}, {'err'}):
        raise ValueError('invalid recorded outcome')
    value = next(iter(entry.values()))
    if not isinstance(value, str) or len(value.encode()) > LIMIT:
        raise ValueError('invalid recorded value')
    return entry


def execute(log, artifact, workspace, results):
    root_fd = os.open(workspace, os.O_DIRECTORY | os.O_NOFOLLOW)
    try:
        with run_guest(artifact) as child:
            cursor = 0
            while True:
                tag, value = receive(child.stdout)
                if tag != b'R':
                    if cursor != len(results) or child.stdout.read(1) or child.wait() != 0:
                        raise RuntimeError('inconsistent guest finish')
                    final = {'ok' if tag == b'O' else 'err': value}
                    append(log, {'finish': final})
                    return final
                if cursor >= MAX_RECORDS:
                    raise RuntimeError('too many platform calls')
                if cursor == len(results):
                    result = workspace_read(root_fd, value)
                    append(log, {'tool_result': result})
                    results.append(result)
                reply(child.stdin, results[cursor]); cursor += 1
    finally:
        os.close(root_fd)


def invoke(workspace, identity, source):
    if len(source.encode()) > 16384 or not source.strip():
        return {'err': 'Expected a nonempty main! body of at most 16 KiB'}
    digest = sha(source.encode())
    directory = workspace.parent / 'runs' / sha(identity.encode())
    directory.parent.mkdir(mode=0o700, exist_ok=True); sync_dir(workspace.parent)
    directory.mkdir(mode=0o700, exist_ok=True); sync_dir(directory.parent)
    with (directory / 'lock').open('ab') as lock:
        fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        path = directory / (digest + '.jsonl')
        if any(p != path for p in directory.glob('*.jsonl')):
            raise ValueError('invocation already bound to other source')
        with path.open('a+b') as log:
            sync_dir(directory)
            rows = load(log)
            artifact = directory / 'guest'
            if not rows:
                with tempfile.TemporaryDirectory(dir=directory) as scratch:
                    built = Path(scratch) / 'guest'
                    error = compile_body(source, built)
                    if error:
                        # One terminal record: no half-committed compiler rejection.
                        append(log, {'v': 1, 'source': digest, 'compile_error': error})
                        return {'err': error}
                    with built.open('rb') as f:
                        os.fsync(f.fileno()); fingerprint = sha(f.read())
                    built.replace(artifact); sync_dir(directory)
                header = {'v': 1, 'source': digest, 'artifact': fingerprint}
                append(log, header)
                rows = [header]
            header = rows[0]
            if header.get('v') != 1 or header.get('source') != digest:
                raise ValueError('wrong journal header')
            if 'compile_error' in header:
                if len(rows) != 1:
                    raise ValueError('records after compile rejection')
                return outcome({'err': header['compile_error']})
            terminal = len(rows) > 1 and set(rows[-1]) == {'finish'}
            results = []
            for record in rows[1:len(rows) - int(terminal)]:
                if set(record) != {'tool_result'} or len(results) >= MAX_RECORDS:
                    raise ValueError('invalid journal record')
                results.append(outcome(record['tool_result']))
            if terminal:
                return outcome(rows[-1]['finish'])
            if sha(artifact.read_bytes()) != header['artifact']:
                raise ValueError('pinned executable differs')
            return execute(log, artifact, workspace, results)


if __name__ == '__main__':
    try:
        parent = os.getppid()
        if ctypes.CDLL(None).prctl(1, signal.SIGKILL, 0, 0, 0) or parent == 1 or parent != os.getppid():
            raise RuntimeError('lost supervisor parent')
        os.umask(0o077)
        workspace, identity, arguments = sys.argv[1:]
        result = invoke(Path(workspace), identity, json.loads(arguments)['source'])
        # Process.run! has a 64 KiB display limit. Keep the journal lossless.
        value = next(iter(result.values()))
        visible = value.encode()[:48000].decode(errors='ignore')
        print(('Error: ' if 'err' in result else '') + visible +
              ('\n[truncated]' if visible != value else ''), end='')
    except Exception as error:
        sys.exit('Codemode runner: ' + str(error))
