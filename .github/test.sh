#!/bin/sh
# CI: builds the test programs next to out/syc and runs them, then writes
# hash.txt: the SHA-256 of what syc compresses from a fixed sample (streams
# and raw blocks, sylz formats v2 to v5, every level), which must be the same on
# every platform.  Usage: sh .github/test.sh   (FPC: the compiler; FPCOPTS:
# the options out/syc was built with; WINDOWS=1: only the tests that run
# there; PYTHON: python3 by default)
set -e
FPC=${FPC:-fpc}
PY=${PYTHON:-python3}
SYC=$PWD/out/syc
W=$PWD/out/ci
rm -rf "$W"
mkdir -p "$W"

tests="cryptotest sycdedup sylzedge sylzvectors oomtest"
[ -n "$WINDOWS" ] || tests="$tests sylzfuzz sylzwinfuzz"   # sylzfuzz: guard pages via mmap
for t in $tests; do
  # shellcheck disable=SC2086
  "$FPC" -O3 -vewn $FPCOPTS -Fusrc -FUout/units -Foout/units -FEout "tests/$t.pas" >/dev/null
done

echo '== cryptotest: the RFC vectors'
out/cryptotest
echo '== cryptotest against hashlib, cryptography, libsodium and Argon2 (C, then Pascal)'
out/cryptotest --dump 100 | "$PY" tools/crypto_xcheck.py
out/cryptotest --dump 50 pascal | "$PY" tools/crypto_xcheck.py
echo '== sycdedup'
out/sycdedup
echo '== oomtest: every allocation of the codecs failing in turn'
out/oomtest
echo '== sylzedge'
# in N parts at once (one a CPU, at most 16)
N=$(getconf _NPROCESSORS_ONLN 2>/dev/null || nproc 2>/dev/null || echo 2)
[ "$N" -le 16 ] || N=16
for noasm in '' 1; do
  pids=
  k=0
  while [ $k -lt "$N" ]; do
    SYLZ_NOASM=$noasm out/sylzedge $k/"$N" > "$W/edge$k.out" 2>&1 &
    pids="$pids $!"
    k=$((k + 1))
  done
  bad=
  for p in $pids; do wait "$p" || bad=1; done
  [ -z "$bad" ] || { cat "$W"/edge*.out; exit 1; }
  # shellcheck disable=SC2016
  awk '{ c += $2; f += $4 } END { print "ok: " c " cases, " f " failures" }' "$W"/edge*.out
done

echo '== syc s: the self-test of the binary itself; syc r: the report'
"$SYC" s -q
"$SYC" r

"$PY" .github/sample.py "$W/sample"
echo '== clitest'
SYC=$SYC PYTHON=$PY sh tests/clitest.sh "$W/sample" "$W/clitest"
echo '== wholetest: inputs that end where a block does'
"$PY" tests/wholetest.py "$SYC" "$W/whole"
if [ -z "$WINDOWS" ]; then
  echo '== sylzfuzz'
  out/sylzfuzz 300 "$W/sample" src/*.pas
  echo '== sylzwinfuzz: formats v6 and v7, and the reference decoder on some of them'
  mkdir -p "$W/win"
  out/sylzwinfuzz -d "$W/win" 40 150 "$W/sample" src/*.pas
  "$PY" tools/sylz_ref.py --check "$W/win"
  echo '== arctest'
  cp -r src "$W/samples"
  cp "$W/sample" "$W/samples/sample.bin"
  SYC=$SYC sh tests/arctest.sh "$W/samples" "$W/arctest"
  echo '== vectors, read back by the reference reader'
  "$PY" tests/syc_vectors.py "$SYC" "$W/vectors" "$W/sample" >/dev/null
  "$PY" tools/syc_ref.py --check "$W/vectors"
fi
if [ "$(uname -s)" = Linux ]; then
  # a minute of tests/fuzzarc.py (for hours: by hand, see its header)
  echo '== fuzzarc: damaged archives and streams, one minute'
  "$PY" tests/fuzzarc.py "$SYC" "$W/fuzzarc" --jobs 4 --minutes 1 --ref 0.2 > "$W/fuzzarc.out" ||
    { cat "$W/fuzzarc.out" "$W/fuzzarc/fuzz.log"; exit 1; }
  grep '^cases' "$W/fuzzarc.out"
fi

echo '== what released versions wrote (0.2.2 to 0.9.0), still read'
if [ -n "$WINDOWS" ]; then
  "$PY" tests/compat/check.py "$SYC" "$W/compat"
else
  REF=1 "$PY" tests/compat/check.py "$SYC" "$W/compat"
fi

echo '== names: Windows rejects what it cannot take; Unicode names, long paths'
"$PY" tests/names/check.py "$SYC" "$W/names"

echo '== the zpaq-std plugin, loaded as zpaq-std does (its four codecs)'
# shellcheck disable=SC2086
pt=$("$FPC" $FPCOPTS -iTO)-$("$FPC" $FPCOPTS -iTP)
tcc="cc -O2 -pthread"
case $pt in
  linux-x86_64) pt=linux-x86_64; lib=sylz.so; tcc="$tcc -ldl" ;;
  linux-aarch64) pt=linux-arm64-native; lib=sylz.so; tcc="$tcc -ldl" ;;
  linux-i386) pt=linux-i386; lib=sylz.so; tcc="gcc -m32 -msse -O2 -pthread -ldl" ;;
  darwin-aarch64) pt=macos-arm64; lib=sylz.dylib ;;
  win64-x86_64) pt=win64; lib=sylz.dll; tcc="x86_64-w64-mingw32-gcc -O2" ;;
  win32-i386) pt=win32; lib=sylz.dll; tcc="i686-w64-mingw32-gcc -O2" ;;
  *) echo "no plugin target for $pt" >&2; exit 1 ;;
esac
# shellcheck disable=SC2086
plugin/build.sh "$pt" $FPCOPTS >/dev/null
# shellcheck disable=SC2086
$tcc plugin/test_plugin.c -o out/test_plugin
"$PY" -c 'import sys; open(sys.argv[2], "wb").write(open(sys.argv[1], "rb").read()[:1000000])' \
  "$W/sample" "$W/psample"
for codec in 0 1 2 3; do
  out/test_plugin --codec $codec "out/plugin/$pt/$lib" "$W/psample" src/sylz.pas
done

echo '== sylz blocks of every format, read by the reference decoder'
out/sylzvectors "$W/blocks" >/dev/null
for d in sylz sylzec sylz4 sylz5; do
  "$PY" tools/sylz_ref.py --check "$W/blocks/$d"
done
echo '== hand-made v4/v5 blocks: syc decodes the good ones and rejects the bad ones on every path'
"$PY" tools/sylz_cases.py "$W/bad"
for p in auto c pascal; do
  for f in "$W"/bad/*.blk; do
    want=0
    case $f in */bad-*) want=3 ;; esac
    r=0
    SYC_PATHS=$p "$SYC" t -q --raw --size "$(cat "${f%.blk}.size")" "$f" >/dev/null 2>&1 || r=$?
    [ "$r" = "$want" ] || { echo "$p: $(basename "$f"): exit $r, not $want"; exit 1; }
  done
done
echo ok

echo '== the same bytes: streams and raw blocks, sylz formats v2 to v5, every level'
# (the v2/v3 lines keep the labels they had when v2 was the default, so
# that their hash, the frozen formats' check, stays what it was)
for fmt in '-F 2' '-F 4'; do
  label=$fmt
  [ "$fmt" = '-F 2' ] && label=
  for L in 0 1 2 3 4 5 6 7 8 9 10; do
    for ec in '' -ec; do
      for raw in '' --raw; do
        # shellcheck disable=SC2086
        "$SYC" c -q -f $raw $fmt $ec -$L -o "$W/c" "$W/sample"
        [ -n "$raw" ] || { "$SYC" d -q -f -o "$W/d" "$W/c"; cmp "$W/d" "$W/sample"; }
        "$PY" -c 'import hashlib,sys; f,n=sys.argv[1:]; print(hashlib.sha256(open(f,"rb").read()).hexdigest(), n)' \
          "$W/c" "$label-$L$ec$raw" >> "$W/hashes"
      done
    done
  done
done
# (without the CRs Python's print writes on Windows)
"$PY" -c 'import hashlib,sys; print(hashlib.sha256(open(sys.argv[1],"rb").read().replace(b"\r",b"")).hexdigest())' \
  "$W/hashes" > hash.txt
cat "$W/hashes"
# a second line for formats v6 and v7 (--window), by itself: the first one
# stays the frozen formats' check
for w in 1 4; do
  for L in 4 5 6 7 8 9 10; do
    for ec in '' -ec; do
      for raw in '' --raw; do
        # shellcheck disable=SC2086
        "$SYC" c -q -f $raw -w $w $ec -$L -o "$W/c" "$W/sample"
        [ -n "$raw" ] || { "$SYC" d -q -f -o "$W/d" "$W/c"; cmp "$W/d" "$W/sample"; }
        "$PY" -c 'import hashlib,sys; f,n=sys.argv[1:]; print(hashlib.sha256(open(f,"rb").read()).hexdigest(), n)' \
          "$W/c" "-w $w-$L$ec$raw" >> "$W/hashesw"
      done
    done
  done
done
"$PY" -c 'import hashlib,sys; print(hashlib.sha256(open(sys.argv[1],"rb").read().replace(b"\r",b"")).hexdigest())' \
  "$W/hashesw" >> hash.txt
cat "$W/hashesw"
echo "all: $(cat hash.txt)"
