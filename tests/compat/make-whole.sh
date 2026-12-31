#!/bin/bash
# Adds to tests/compat/ streams with the record too many that syc up to
# 1.1.0 wrote when the input was whole blocks (tests/wholetest.py): with one
# thread it is just before the end, with two it has blocks behind it. And
# MANIFEST-whole.json, what the files (*-whole*) must read as. Run once:
#   OLDBINS=/path/to/bins bash tests/compat/make-whole.sh   (syc-v1.1.0)
set -euo pipefail
B=${OLDBINS:?OLDBINS: the directory with syc-v1.1.0}
out=$PWD/tests/compat
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
cd "$work"
python3 -c "
import sys
for i in range(6):
    sys.stdout.buffer.write((b'block %d, ' % i * 131072)[:1 << 20])" > data
S=$B/syc-v1.1.0
for t in 1 2; do
  "$S" c -q -f -b 1 -t $t -o "$out/s-1.1.0-whole-t$t.sylz" data
  "$S" c -q -f -b 1 -t $t -pcompat --kdf-mem 8 -o "$out/s-1.1.0-whole-t$t-enc.sylz" data
done
printf '{"stream": "%s"}\n' "$(sha256sum < data | cut -d' ' -f1)" > "$out/MANIFEST-whole.json"
ls -l "$out"/*whole*
