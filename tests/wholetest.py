#!/usr/bin/env python3
"""Streams of inputs that end where a block does, just before and just after:
with every number of threads, from a file and from stdin, encrypted or not,
with a big window: syc t passes, syc d gives the input back, syc i counts the
blocks, and the bytes do not depend on the threads. The same for archives.
(syc up to 1.1.0 wrote a record too many for whole blocks.)

    wholetest.py SYC WORKDIR [OLDSYC: writes the streams; SYC reads them]
"""
import os
import re
import subprocess
import sys
from concurrent.futures import ThreadPoolExecutor

MIB = 1 << 20
syc, work = os.path.abspath(sys.argv[1]), sys.argv[2]
writer = os.path.abspath(sys.argv[3]) if len(sys.argv) > 3 else syc
old = writer != syc
os.makedirs(work, exist_ok=True)
ref = os.path.join(os.path.dirname(os.path.abspath(__file__)), '..', 'tools', 'syc_ref.py')


def run(prog, *args, stdin=b''):
    return subprocess.run([prog] + list(args), input=stdin, capture_output=True)


line = b''.join(b'%d some text %d\n' % (i, i * i) for i in range(80000))
data = (line * (12 * MIB // len(line) + 1))[:12 * MIB]
cases = []
for blocks in (0, 1, 2, 4, 5, 6, 9):
    for by in (-1, 0, 1):
        n = blocks * MIB + by
        if n >= 0:
            for kind in ('plain', 'enc') + (('win',) if n >= MIB else ()):
                cases.append((n, kind))


def one(case):
    n, kind = case
    path = os.path.join(work, '%d-%s' % (n, kind))
    src = data[:n]
    open(path, 'wb').write(src)
    enc = ['-pwhole'] if kind == 'enc' else []
    opts = ['-b', '1', '-1'] + enc + (['--kdf-mem', '8'] if enc else [])
    if kind == 'win':
        opts = ['-b', '1', '-9', '-w', '1']
    bad, seen = [], set()
    for t in (1, 2, 4):
        for stdin in (False, True):
            what = '%d bytes, %s, -t %d%s' % (n, kind, t, ', stdin' if stdin else '')
            out = path + '.sylz'
            if stdin:
                r = run(writer, 'c', '-q', '-t', str(t), *opts, '-O', '-', stdin=src)
                open(out, 'wb').write(r.stdout)
            else:
                r = run(writer, 'c', '-q', '-f', '-t', str(t), *opts, '-o', out, path)
            if r.returncode:
                bad.append('%s: c exit %d %s' % (what, r.returncode, r.stderr))
                continue
            if not enc:
                seen.add(open(out, 'rb').read())
            r = run(syc, 't', '-q', '-t', str(t), *enc, out)
            if r.returncode:
                bad.append('%s: t exit %d %s' % (what, r.returncode, r.stderr))
            r = run(syc, 'd', '-q', '-t', '2', *enc, '-O', out)
            if r.returncode or r.stdout != src:
                bad.append('%s: d exit %d, %d bytes %s' % (what, r.returncode, len(r.stdout), r.stderr))
            r = run(syc, 'i', out)
            m = re.search(rb'(?m)^blocks +(\d+)', r.stdout)
            if r.returncode or not m or int(m.group(1)) != (n + MIB - 1) // MIB:
                bad.append('%s: i exit %d, %s' % (what, r.returncode, m and m.group(0)))
            if os.environ.get('REF') == '1' and t in (1, 2) and not stdin:
                r = run(sys.executable, '-I', ref, *enc, 't', out)
                if r.returncode:
                    bad.append('%s: the reference reader: %s' % (what, r.stdout + r.stderr))
    if len(seen) > 1 and not old:
        bad.append('%d bytes, %s: the threads change the stream' % (n, kind))
    if kind != 'win' and not old:
        for t in (1, 2, 4):
            arc = path + '.syc'
            if os.path.exists(arc):
                os.remove(arc)
            r = run(syc, 'a', '-q', '-t', str(t), *opts, arc, path)
            q = run(syc, 't', '-q', *enc, arc)
            if r.returncode or q.returncode:
                bad.append('%d bytes, %s, archive, -t %d: a exit %d, t exit %d %s'
                           % (n, kind, t, r.returncode, q.returncode, r.stderr + q.stderr))
            os.remove(arc) if os.path.exists(arc) else None
    os.remove(path)
    if os.path.exists(path + '.sylz'):
        os.remove(path + '.sylz')
    return bad


with ThreadPoolExecutor(4) as pool:
    bad = [b for r in pool.map(one, cases) for b in r]
for b in bad[:20]:
    print('FAIL: ' + b)
print('whole blocks: %d inputs, %s' % (len(cases), '%d FAILED' % len(bad) if bad else 'all right'))
sys.exit(1 if bad else 0)
