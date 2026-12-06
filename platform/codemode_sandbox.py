"""Linux x86-64 plumbing for the isolated Roc compiler and native guest."""
import os
import resource
import shutil
import signal
import struct
import subprocess
import tempfile
from contextlib import contextmanager
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
KIT = ROOT / 'build/codemode'
LIMIT = 65536


def limits(cpu, memory):
    for kind, value in [(resource.RLIMIT_CPU, cpu), (resource.RLIMIT_AS, memory),
                        (resource.RLIMIT_FSIZE, 32 << 20), (resource.RLIMIT_CORE, 0)]:
        resource.setrlimit(kind, (value, value))


def sandbox():
    return [shutil.which('bwrap') or '/nonexistent/bwrap', '--unshare-all', '--unshare-user',
            '--die-with-parent', '--new-session', '--disable-userns', '--cap-drop', 'ALL',
            '--clearenv']


def compile_body(source, guest):
    app = guest.parent / 'app.roc'
    body = '\n'.join('    ' + line for line in source.split('\n'))
    app.write_text('app [main!] { pf: platform "platform/main.roc" }\n'
                   'import pf.Workspace\nmain! = |_input| {\n' + body + '\n}\n')
    args = sandbox() + ['--size', str(128 << 20), '--tmpfs', '/tmp', '--proc', '/proc',
                        '--dev', '/dev', '--setenv', 'HOME', '/tmp', '--chdir', '/tmp']
    zig = shutil.which('zig')
    if not zig:
        raise RuntimeError('zig not found; run Birdcage in its development shell')
    for src, dest in [(ROOT / '.tools/roc/roc', '/roc'), (zig, '/zig'),
                      (KIT / 'compile', '/compile'), (KIT / 'host.o', '/host.o'),
                      (app, '/app.roc'), (ROOT / 'codemode-platform/main.roc', '/platform/main.roc'),
                      (ROOT / 'codemode-platform/Workspace.roc', '/platform/Workspace.roc')]:
        args += ['--ro-bind', str(src), dest]
    with guest.open('wb') as obj, tempfile.TemporaryFile() as diag:
        result = subprocess.run(args + ['--remount-ro', '/', '/compile'], env={}, stdin=subprocess.DEVNULL,
                                stdout=obj, stderr=diag, timeout=35,
                                preexec_fn=lambda: limits(25, 1 << 30))
        diag.seek(0)
        detail = diag.read(4096).decode(errors='replace')
    if result.returncode == 2:
        return 'Roc compilation failed:\n' + detail
    if result.returncode:
        raise RuntimeError('isolated build failed: ' + detail)
    guest.chmod(0o500)
    return None


def guest_filter():
    # Classic BPF: x86_64 only. The static guest needs pipes and exit; execve
    # enters the image after bwrap installs the filter. No forks, opens or sockets.
    ins = [(0x20, 0, 0, 4), (0x15, 1, 0, 0xc000003e), (6, 0, 0, 0x80000000),
           (0x20, 0, 0, 0)]
    for nr in (0, 1, 15, 59, 60, 231):
        ins.extend([(0x15, 0, 1, nr), (6, 0, 0, 0x7fff0000)])
    ins.append((6, 0, 0, 0x80000000))
    return b''.join(struct.pack('=HBBI', *i) for i in ins)


@contextmanager
def run_guest(guest):
    with tempfile.TemporaryFile() as filt:
        filt.write(guest_filter()); filt.seek(0)
        args = sandbox() + ['--as-pid-1', '--ro-bind', str(guest), '/guest', '--seccomp', str(filt.fileno()), '/guest']
        child = subprocess.Popen(args, stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                                 stderr=subprocess.DEVNULL, env={}, pass_fds=(filt.fileno(),),
                                 preexec_fn=lambda: limits(4, 128 << 20))
    def timeout(*_):
        raise TimeoutError('codemode worker timed out')
    old = signal.signal(signal.SIGALRM, timeout)
    signal.alarm(10)
    try:
        yield child
    finally:
        signal.alarm(0); signal.signal(signal.SIGALRM, old)
        child.kill(); child.wait(); child.stdin.close(); child.stdout.close()


def receive(pipe):
    header = pipe.read(5)
    if len(header) != 5:
        raise RuntimeError('incomplete guest frame')
    kind, size = struct.unpack('>cI', header)
    if kind not in (b'O', b'E', b'R') or size > LIMIT:
        raise ValueError('invalid guest frame')
    data = pipe.read(size)
    if len(data) != size:
        raise RuntimeError('incomplete guest payload')
    return kind, data.decode()


def reply(pipe, result):
    k, value = next(iter(result.items()))
    data = value.encode()
    pipe.write(struct.pack('>cI', b'O' if k == 'ok' else b'E', len(data)) + data)
    pipe.flush()
