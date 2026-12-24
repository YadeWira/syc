#!/bin/bash
# Adds to tests/compat/ what syc 1.1.0 wrote with --window: sylz formats
# v6 and v7 (codec 3), on data whose repeats are farther back than the
# 64 KiB of the older formats; and MANIFEST-far.json, what the files
# (*-far*) must read as. Like make.sh, run once with the released binary:
#   OLDBINS=/path/to/bins bash tests/compat/make-far.sh   (syc-v1.1.0)
set -euo pipefail
B=${OLDBINS:?OLDBINS: the directory with syc-v1.1.0}
out=$PWD/tests/compat
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
cd "$work"
python3 - <<'EOF'
import os, random
r = random.Random(1110)
words = ('a bigger window finds the repeats that sixty four kibibytes back do not '
         'reach and pays for each far offset with one more byte').split()
text = ' '.join(r.choice(words) for _ in range(3000)).encode()
fill = bytes(r.choice(b'acgt') for _ in range(90000))
os.makedirs('v1/tree', exist_ok=True)
open('v1/tree/far.bin', 'wb').write(text + fill + text)
open('data', 'wb').write(text + fill + text + fill[:20000])
EOF
cp -r v1 v2
printf 'added in version 2\n' > v2/tree/new.txt
touch -d '2026-01-02 03:04:05' v1/tree/* v2/tree/* v1/tree v2/tree
S=$B/syc-v1.1.0
"$S" c -q -f -w 1 -o "$out/s-1.1.0-far.sylz" data                # sylz v6
"$S" c -q -f -w 1 -ec -10 -o "$out/s-1.1.0-far-ec.sylz" data     # sylz v7
for v in v1 v2; do (cd $v && "$S" a -q -w 1 -ec "$out/a-1.1.0-far-ec.syc" tree); done
python3 -B - "$out" <<'EOF'
import hashlib, json, os, sys
sys.path.insert(0, sys.argv[1])
from check import state
json.dump({'stream': hashlib.sha256(open('data', 'rb').read()).hexdigest(),
           'versions': [state('v1'), state('v2')]},
          open(os.path.join(sys.argv[1], 'MANIFEST-far.json'), 'w'), indent=1, sort_keys=True)
EOF
ls -l "$out"/*far*
