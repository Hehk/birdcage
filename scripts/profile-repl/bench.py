#!/usr/bin/env python3
import argparse
import hashlib
import json
import math
import os
from pathlib import Path
import random
import shutil
import statistics
import subprocess as sp
import tempfile
import time
from contextlib import contextmanager

HERE = Path(__file__).resolve().parent
NOW = time.monotonic_ns
SOURCES = {
    'pure': '''files = ["README.md", "src/core/Repl.roc", "platform/repl/bridge.zig", "src/core/Storage.roc"]
var $selected = []
for path in files {
    if path.starts_with("src/") {
        $selected = $selected.append(path)
    }
}
Ok(Str.join_with($selected, "\\n"))''',
    'effect': '''manifest = Tools.read!("package.json")?
notes = match Tools.read!("notes.txt") {
    Ok(text) => text
    Err(_) => "no notes"
}
Ok("Manifest: ${manifest.trim()}; notes: ${notes}")''',
    'scan': '''batch = ["README.md", "src/core/Repl.roc", "platform/repl/bridge.zig", "src/core/Storage.roc", "build/log.txt"]
var $count = 0.U64
var $bytes = 0.U64
for files in List.repeat(batch, 64) {
    for path in files {
        if path.starts_with("src/") {
            $count = $count + 1
            $bytes = $bytes + path.to_utf8().len()
        }
    }
}
Ok("${$count.to_str()} source files; ${$bytes.to_str()} path bytes")''',
}


def command(argv, cwd, env=None):
    with os.fdopen(os.memfd_create('profile-output'), 'w+b') as out:
        start = NOW()
        child = sp.Popen(argv, cwd=cwd, env=env, stdout=out, stderr=sp.STDOUT, stdin=sp.DEVNULL)
        _, status, r = os.wait4(child.pid, 0)
        elapsed = NOW() - start
        child.returncode = os.waitstatus_to_exitcode(status)
        if child.returncode:
            raise RuntimeError(f'{argv}: {os.pread(out.fileno(), 8192, 0).decode(errors="replace")}')
    return dict(wall=elapsed, cpu=round(1e9 * (r.ru_utime + r.ru_stime)), peak_kib=r.ru_maxrss)


class Bench:
    def __init__(self, args, out):
        self.variant, self.repo, self.out, self.wasm = args.variant, args.checkout, out, args.wasm
        self.tools = args.roc_tools
        self.exe = out / 'runner'
        inc, lib = os.environ['WASMTIME_INCLUDE'], os.environ['WASMTIME_LIB']
        (out / 'headers.h').write_text('#include <time.h>\n#include <wasmtime.h>\n')
        with (out / 'wasmtime.zig').open('w') as f:
            sp.run(['zig', 'translate-c', '-lc', '-I', inc, 'headers.h'], cwd=out, stdout=f, check=True)
        shutil.copyfile(HERE / 'runner.zig', out / 'runner.zig')
        shutil.copyfile(self.repo / 'platform/webserver/wasm_runtime.zig', out / 'wasm_runtime.zig')
        command(['zig', 'build-exe', '-lc', '-ODebug', '-L', lib, '-rpath', lib, '-lwasmtime',
                 '--dep', 'runtime', '--dep', 'wasmtime', '-Mroot=runner.zig', '--dep', 'wasmtime',
                 '-Mruntime=wasm_runtime.zig', '-Mwasmtime=wasmtime.zig', '-femit-bin=runner'], out)
        if not self.wasm:
            self.bridge = out / 'wasm-host.o'
            command([self.tools / 'roc', 'glue', self.tools / 'ZigGlue.roc', out / 'glue',
                     self.repo / 'platform/repl/worker/main.roc'], out)
            command(['zig', 'build-obj', '-target', 'wasm32-freestanding', '-OReleaseSmall', '--dep', 'abi',
                     f'-Mroot={self.repo}/platform/repl/bridge.zig', '-Mabi=glue/roc_platform_abi.zig',
                     '-femit-bin=wasm-host.o'], out)

    def stage(self, fixture, case):
        source = SOURCES[fixture]
        if self.wasm:
            (case / 'body').write_text(source)
            return {}
        start = NOW()
        shutil.copytree(self.repo / 'platform/repl/worker', case / 'platform')
        if self.variant == 'direct':
            target = case / 'platform/targets/wasm32'
            target.mkdir(parents=True)
            shutil.copyfile(self.bridge, target / 'host.wasm')
        header = 'app [main!] { pf: platform "platform/main.roc" }\nimport pf.Tools\nmain! = |_input| {\n'
        (case / 'repl.roc').write_text(header + ''.join(f'    {line}\n' for line in source.splitlines()) + '}\n')
        archive = self.variant == 'baseline'
        roc_out = 'script.a' if archive else 'guest.wasm'
        env = dict(HOME=str(case), TMPDIR=str(case), PATH=os.environ['PATH'])

        def limited(argv):
            remaining = 35 - (NOW() - start) / 1e9
            if remaining <= 0:
                raise RuntimeError('Roc build deadline')
            return command(['timeout', '--kill-after=2s', f'{remaining:.3f}s', 'prlimit', '--core=0', '--cpu=25',
                            '--as=1073741824', '--fsize=33554432', '--', *argv], case, env)

        color = [] if archive else ['--no-color']
        phases = {'stage': {'wall': NOW() - start}, 'roc': limited([
            self.tools / 'roc', 'build', *color, '--jobs=1', '--no-cache', '--opt=dev', '--target=wasm32',
            f'--output={roc_out}', 'repl.roc'])}
        if archive:
            phases['link'] = limited(['zig', 'wasm-ld', '--threads=1', '--no-entry', '--export=run', '--export-memory',
                                      '--max-memory=4194304', self.bridge, 'script.a', '-o', 'guest.wasm'])
            phases['archive_bytes'] = (case / 'script.a').stat().st_size
        return phases

    @contextmanager
    def worker(self):
        argv = [self.exe, self.wasm] if self.wasm else [self.exe]
        with sp.Popen(argv, cwd=self.out, stdin=sp.PIPE, stdout=sp.PIPE, text=True) as child:
            try:
                yield child
            finally:
                child.stdin.close()
            if child.returncode is None:
                child.wait()
            if child.returncode:
                raise RuntimeError(f'runner exited {child.returncode}')

    @staticmethod
    def send(worker, message):
        start = NOW()
        worker.stdin.write(message + '\n')
        worker.stdin.flush()
        line = worker.stdout.readline()
        if not line:
            raise RuntimeError(f'runner exited {worker.wait()} during {message}')
        row = json.loads(line)
        row['ipc_wall'] = NOW() - start - row.get('observe', {}).get('wall', 0)
        return row

    def trial(self, worker, fixture, *, probe=False):
        with tempfile.TemporaryDirectory(dir=self.out) as folder:
            case = Path(folder)
            start = NOW()
            phases = self.stage(fixture, case)
            mode = 'probe-' if probe else ''
            if worker is None:
                with self.worker() as child:
                    fresh = self.send(child, f'{fixture} {mode}fresh {case}')
            else:
                fresh = self.send(worker, f'{fixture} {mode}fresh {case}')
            fresh.update(phases)
            fresh['pipeline_wall'] = NOW() - start - fresh['observe']['wall']
            if worker is None:
                start = NOW()
                with self.worker() as child:
                    replay = self.send(child, f'{fixture} {mode}replay {case}')
                replay['pipeline_wall'] = NOW() - start - replay['observe']['wall']
            else:
                replay = self.send(worker, f'{fixture} {mode}replay {case}')
            return dict(fixture=fixture, fresh=fresh, replay=replay)


def summary(rows):
    def stats(values):
        values.sort()
        return dict(n=len(values), p50=statistics.median(values), p95=values[math.ceil(.95 * len(values)) - 1], max=values[-1])

    def flatten(d, prefix=''):
        for k, v in d.items():
            if isinstance(v, dict):
                yield from flatten(v, f'{prefix}{k}.')
            elif v is not None:
                yield f'{prefix}{k}', v

    result = {}
    for cohort in ('cold', 'first', 'warm', 'rss'):
        for fixture in SOURCES:
            group = [r for r in rows if r['cohort'] == cohort and r['fixture'] == fixture]
            if not group:
                continue
            samples = [dict(flatten({k: r[k] for k in ('fresh', 'replay')})) for r in group]
            result[f'{cohort}/{fixture}'] = {k: stats([s[k] for s in samples]) for k in samples[0]}
    return result


def main():
    p = argparse.ArgumentParser()
    p.add_argument('variant', choices=('baseline', 'direct', 'interpreter'))
    p.add_argument('checkout', type=Path)
    p.add_argument('--roc-tools', type=Path)
    p.add_argument('--wasm', type=Path)
    p.add_argument('--cpu', type=int)
    p.add_argument('--samples', type=int, default=40)
    p.add_argument('--cold', type=int, default=12, help='fresh-process pairs per native fixture')
    p.add_argument('--preps', type=int, default=3, help='interpreter cache misses in distinct processes')
    p.add_argument('--warmup', type=int, default=3)
    a = p.parse_args()
    if a.samples < 1 or a.preps < 1 or min(a.cold, a.warmup) < 0:
        p.error('invalid sample counts')
    a.checkout = a.checkout.resolve(strict=True)
    if a.variant == 'interpreter':
        a.wasm = (a.wasm or a.checkout / 'build/repl/interpreter.wasm').resolve(strict=True)
    elif a.wasm:
        p.error('--wasm is for the interpreter variant')
    else:
        a.roc_tools = (a.roc_tools or a.checkout / '.tools/roc').resolve(strict=True)
    if a.cpu is not None:
        os.sched_setaffinity(0, {a.cpu})
    out = Path(tempfile.mkdtemp(prefix='profile-repl-', dir='/tmp'))
    print(out, flush=True)
    b = Bench(a, out)
    meta = dict(args=vars(a), commit=sp.check_output(['git', '-C', a.checkout, 'rev-parse', 'HEAD'], text=True).strip(),
                affinity=sorted(os.sched_getaffinity(0)), wasmtime=os.environ['WASMTIME_LIB'])
    if a.roc_tools and not a.wasm:
        meta['roc'] = sp.check_output([a.roc_tools / 'roc', '--version'], text=True).strip()
    if a.wasm:
        with a.wasm.open('rb') as f:
            meta.update(module_bytes=a.wasm.stat().st_size, module_sha256=hashlib.file_digest(f, 'sha256').hexdigest())
    (out / 'meta.json').write_text(json.dumps(meta, default=str, indent=2) + '\n')
    rng = random.Random(24)
    rows, prep = [], []
    with (out / 'samples.jsonl').open('w', buffering=1) as raw:
        def sample(worker, fixture, cohort):
            rec = b.trial(worker, fixture, probe=cohort == 'rss')
            if cohort != 'discard':
                rows.append(dict(cohort=cohort, **rec))
                raw.write(json.dumps(rows[-1]) + '\n')

        def cohort(worker, label, n):
            for _ in range(n):
                for fixture in rng.sample(list(SOURCES), len(SOURCES)):
                    sample(worker, fixture, label)

        if not a.wasm:
            cohort(None, 'cold', a.cold)
        rounds = a.preps if a.wasm else 1
        for i in range(rounds):
            with b.worker() as worker:
                if a.wasm:
                    prep.append(b.send(worker, 'boot'))
                    (out / 'prep.json').write_text(json.dumps(prep, indent=2) + '\n')
                    sample(worker, list(SOURCES)[i % len(SOURCES)], 'first')
                if i + 1 == rounds:
                    cohort(worker, 'discard', a.warmup)
                    cohort(worker, 'warm', a.samples)
                    cohort(worker, 'rss', 1)
    (out / 'summary.json').write_text(json.dumps(summary(rows), indent=2) + '\n')


if __name__ == '__main__':
    main()
