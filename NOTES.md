# syc in Free Pascal — development notes

Rewrite of syc in Free Pascal, keeping "tuned for modest hardware": bounded
memory, good on 1–4 cores, no AVX2 requirement (SSE2 baseline), 32-bit
targets supported. Algorithms first, written from scratch.

Competitors: misa77, lz5-ex, lizard, zxc (fast LZ); zstd, lz6 (LZ +
entropy); ultra-fast-lzma2 (high ratio).

### zxc (added 2026-10-18)

github.com/hellobertrand/zxc, BSD-3-Clause, C. Write-once/read-many like
sylz. Two block formats: GHI for the fast levels, one packed 32-bit word
per sequence (8-bit literals, 8-bit match - 5, 16-bit offset) with
extensions only past 255, so almost no escape branch; GLO for the others,
four streams (literals, 4/4-bit tokens, offsets 8- or 16-bit per block,
prefix-varint extras). 32-byte copies, a 4x unrolled decoder, offset
checks dropped past the first 64 KiB. Levels 6-7: price-based optimal
parse and Huffman literals in a SIMD-decodable layout (PivCo).

silesia.tar, same core (lzbench 2.4.1, no -march=native), load ~5:

| codec | compress | decompress | ratio |
|---|---|---|---|
| zxc -1 | 522 MB/s | 3936 MB/s | 61.76 |
| zxc -2 | 364 MB/s | 3894 MB/s | 53.86 |
| zxc -3 | 160 MB/s | 3422 MB/s | 46.65 |
| zxc -4 | 117 MB/s | 3414 MB/s | 43.43 |
| zxc -5 | 71.3 MB/s | 3407 MB/s | 40.83 |
| zxc -6 | 9.42 MB/s | 2755 MB/s | 36.28 |
| zxc -7 | 6.30 MB/s | 1856 MB/s | 33.09 |
| lz4 (same run) | 515 MB/s | 3080 MB/s | 47.59 |
| sylz -1 (same load) | 383 MB/s | 3103 MB/s | 44.18 |
| sylz -2 | 73.4 MB/s | 2892 MB/s | 40.75 |
| sylz -9 | 21.2 MB/s | 3333 MB/s | 36.60 |

zxc leads around 40-46% (sylz -2 vs zxc -5: -18% decode at the same
ratio); sylz leads around 36% (sylz -9 vs zxc -6: +21% decode). sylz
compresses 3.3x faster than zxc -4 at a similar ratio. zxc -7's 33%
has no sylz counterpart.

## Layout

- `src/sylz.pas` — sylz codec; `src/sylzhuf.pas` — its Huffman chunk
  coder (format v3)
- `src/syc.pas` — the CLI's entry; `src/syccli.pas` — options and help;
  `src/sycstream.pas` — `c`/`d`/`t` on `.sylz` streams;
  `src/sycblocks.pas` — CRC-32, errors/exit codes, the block pipeline
- `src/sylzc.c`, `src/sylzc_b2s.h` — the C parts of all of them
- `src/blake2s.pas`, `src/syccdc.pas` — the archive's fragment hash and
  cutter; `tests/sycdedup.pas` tests them, `tools/syc_cdc_ref.py` is the
  reference written from the wiki's spec
- `src/sycarc.pas` — the archiver (`a`, `x`, `l`, `i`, `t` on archives);
  `src/sycfmt.pas` — its format, the index encoded/decoded and checked;
  `src/sycfs.pas` — paths, directory listings, metadata, globs;
  `tests/arctest.sh` — the archiver end to end, with damage
- `bench/sylzbench.pas` — in-memory benchmark, lzbench-style output;
  `SYLZ_DUMP=prefix` writes each compressed block to `prefix.LEVEL`,
  `SYLZ_NOASM=1` uses the Pascal paths only, `SYLZ_C=1` C instead of
  assembler, `SYLZ_NOHUFASM=1` the Pascal Huffman loops alone
- `bench/sylzstats.pas` — literal/match/offset histograms of a block
- `bench/sylztable.pas` — derives SYLZ_TOKENS from sample blocks
- `tests/sylzfuzz.pas` — roundtrip + corrupt/truncated input, guard-page buffers
- `tests/fuzzarc.py` — damaged whole archives and streams through syc t/l/i/x/d
- `bench/modest.sh` — speed and peak memory per level, threads, block size, key
- `build.sh` — builds the CLI and the benchmark into `out/`
- `legacy/rust/` — syc v0.1.x (Rust), with its own NOTES.md

Test data lives outside the repo, in `/mnt/IA_LAB/agentes/syc/`
(`silesia/`, `silesia.tar`, `mixed/` + `mixed.tar` (the table's training
mix), and `lzbench/` built from source).

## A bigger window: formats v6 and v7, frozen at v1.1.0 (first, the estimate of 2026-12-23)

For 1.1.0, an optional format v6/v7 (v4/v5 with a longer reach). Idea: one
of a token table entry's free bits (12) says *far offset*, 3 bytes instead
of 2 (distances to 2^24); the rest as v4/v5.

`tools/window_est.c` (gcc -O2 -march=native -fopenmp, -lm) parses blocks of
4 MiB with a binary tree of depth 64 and an optimal parse under that cost
model, and decodes its sequences with a plain loop (no tokens or Huffman).
It lands near syc's real level 10 with W = 64 KiB: 34.56% against 34.96%
(v4), 32.22% against 32.43% (v5). "Careful" = far matches of 8 bytes and
up, priced 1 byte above their size.

| silesia.tar | v4-like | v5-like | copy loop, v5-like |
|---|---|---|---|
| 64 KiB | 34.56% | 32.22% | 3405 MB/s |
| 256 KiB | 33.10% (-4.2%) | 31.28% (-2.9%) | |
| 1 MiB | 31.65% (-8.4%) | 30.21% (-6.2%) | 2060 |
| 1 MiB, careful | 32.22% (-6.8%) | 30.56% (-5.1%) | 2822 |
| 4 MiB | 30.95% (-10.4%) | 29.65% (-8.0%) | 2122 |
| 4 MiB, careful | | 30.07% (-6.7%) | 2480 |

Mixed corpus, careful: 1 MiB -2.3% (v4), -2.2% (v5); 4 MiB -4.0% (v5).
Every Silesia file gains with 1 MiB: xml -16%, nci -13%, samba and reymont
-9%, dickens -7%; x-ray -0.2%, mr and sao -1%.

The speeds are of the copies alone at a load of 22-35, on a CPU with 80 MB
of L3: good to rank, not to quote; a modest CPU will lose more, so the
real decoder has to be measured there too (or with the cache held).

### Real blocks (prototype, the same day)

`tools/window_est.c` now also writes the blocks: each chunk's own table (17
literal-only codes, the 3 extended matches, the 236 commonest pairs), tokens,
offsets of 2 and 3 bytes one after the other, raw literals. A bounds-checked
decoder (AVX2) gives every block back. One core, load 11-16, best of 9:

| v4-like, 4 MiB blocks | silesia.tar | decode | mixed corpus | decode |
|---|---|---|---|---|
| 64 KiB | 34.59% | 2186 MB/s | 58.56% | 2262 MB/s |
| 256 KiB, careful | 33.44% | 2103 | 57.84% | 2230 |
| 1 MiB | 31.70% | 1774 | 57.13% | 2025 |
| 1 MiB, careful | 32.26% | 2073 | 57.23% | 2196 |
| 4 MiB, careful | 31.63% | 2200 | 56.15% | 2081 |

- The far flag itself costs the decoder 3-5% (2296 without it against 2186
  on silesia.tar; 2334 against 2262): so v4 and v5 keep their own decoder.
- The tables hold the third kind of pair well: 0.04 points over the estimate.
- Timings +-5%; not measured on a CPU with a small L3.

Draft of v6 (v7 = v6 with v5's literal chunks), where it differs from v4/v5:
- entry bit 12: *far offset*; only with bit 11 clear. The token takes 3
  bytes of the offset stream, distance - 1 (1..2^24); an extended match
  counts from 4. Near and far offsets share the stream, in token order.
- offCount becomes the offset stream's size in bytes.
- the previous offset may be a far one.
- header: a u32 mark, `00 00 00 70` (v6) or `00 00 00 F0` (v7), then the
  block as v4/v5 would start (a u32 with tokLen and so on). The mark is
  a v4/v5 header the format already forbids: one chunk (bit 29), no tokens,
  update flag (bit 28). syc 1.0.0, 1.0.1 and today's, x86-64 and i386,
  on their assembler, C and Pascal paths, refuse it (108 tries of
  `syc d --raw`; a valid v4 block as the control passes): exit 3, not
  wrong data.
- the table at the block's start is SYLZ_TOKENS4, as in v4: it has no far
  entries, and the first chunk's update brings them, at most 769 bytes,
  nothing in a block bigger than 64 KiB; smaller ones stay v4/v5 (no
  distance in them is far).

How to build it: a unit of its own (its encoder, its decoder), not a third
kind inside sylz.pas. There the two kinds are in the tables' cells, the
optimal parser, the chunk writer and their C and assembler twins, and v4/v5
would pay the flag's 3-5%.

### The unit: sylzwin.pas, and its hot loops in C (2026-12-24)

Blocks of 4 MiB, one thread, load 14-20, CPU turbo off (2.6 GHz), each row
run beside the others: to compare within the table only.

| silesia.tar | size | compress | decompress |
|---|---|---|---|
| v4, level 10 | 34.96% | 5.7 MB/s | 3361 MB/s |
| v6, 1 MiB | 32.24% (-7.8%) | 4.0 | 2127 |
| v5, -ec 10 | 32.43% | 3.8 | 2566 |
| v7, 1 MiB | 30.43% (-6.2%) | 1.9 | 1906 |
| v7, 4 MiB | 29.92% (-7.7%) | 1.5 | 1841 |

- Four bits over each sequence's size (seqBits, as v4's pSeq) make dickens
  and nci smaller too, not only faster to decode.
- The decoder's first C version, with loops on the match length and a jump
  on the token's kind, was a quarter slower on mozilla and a fifth on nci
  (64 KiB window): the exits are mispredicted. Now the copies are of fixed
  sizes and the kind is a conditional move.
- cdecl and a `const` record: FPC passes it by value. constref.
- The decoder runs about 33 instructions a token at an IPC of 3, with few
  cache misses: tokens, not the window, are its cost. Tried and dropped, all
  within 4% either way over six Silesia files: one comparison for both the
  short distance and the start of the output; 32-byte AVX2 copies (dickens
  +4%, samba -3%).
- To do: two parses share a tree in v7.

Encoder memory: the tree is 8 bytes per position of the window: 8 MiB a
thread for 1 MiB, 32 for 4 MiB (0.5 today). Hash chains: half.

### In syc: --window (2026-12-24)

`syccodec.pas` stands between the containers and the two codecs. Codec
byte 3 (streams and archives) for what `--window` writes; syc up to 1.0.1
says "codec 3 not supported". Blocks of 64 KiB and under, or that do not
fit, stay v4/v5. Levels 9 (depth 16, matches to 128) and 10 (depth 64, to
256). The plugins do not carry it.

Peak memory of `syc c` on silesia.tar (whole process; default 4 MiB
blocks, 16 MiB with -w 16), wall time with other jobs running, no turbo:

| options | size | compress | time | syc t |
|---|---|---|---|---|
| -9 -t 4 | 34.97% | 62 MiB | 8.2 s | 9 MiB |
| -w 1 -9 -t 4 | 32.39% | 109 MiB | 11.6 s | 9 MiB |
| -w 1 -10 -t 4 | 32.24% | 110 MiB | 14.1 s | 9 MiB |
| -w 4 -10 -t 4 | 31.61% | 207 MiB | 16.9 s | 9 MiB |
| -w 16 -10 -t 2 | 30.42% | 368 MiB | 44.6 s | 25 MiB |
| -w 1 -10 -ec -t 4 | 30.43% | 110 MiB | 28.0 s | 9 MiB |
| -w 16 -10 -ec -t 2 | 28.95% | 368 MiB | 89.0 s | 25 MiB |

### Levels 4 to 8 with a window (2026-12-31)

`FastParse` in sylzwin.pas (`sylzcw_fast` in C): the format does not change,
1.1.0 reads the blocks. Hash chains for the last 64 KiB; for the whole window
a table of the last 1 to 8 positions by an 8-byte hash, whose size does not
follow the window's (2^17 buckets at 1 MiB, 2^19 at 16 MiB), so the memory
stays at 18-25 MiB with 4 MiB blocks. Each match is scored by `rate * length
- cost` (a far one costs about 38 bits, a near one 24, the previous distance
8), and waits for a better one 1 or 2 bytes ahead.

silesia.tar, `syc c -t 1`, 4 MiB blocks (16 with `-w 16`), CPU seconds at a
load of 17-20 (turbo off): to compare among themselves only.

| level | no window | s | `-w 1` | s | `-ec` | s | `-ec -w 1` | s |
|---|---|---|---|---|---|---|---|---|
| 4 | 37.53% | 2.9 | 35.83% | 5.2 | | | 34.11% | 5.1 |
| 5 | | | 35.16% | 6.2 | | | 33.53% | 6.5 |
| 6 | 36.05% | 4.9 | 34.31% | 8.6 | 33.44% | 10.3 | 32.42% | 8.5 |
| 7 | | | 33.72% | 11.3 | | | 31.89% | 10.9 |
| 8 | 35.41% | 9.9 | 33.35% | 16.9 | 32.85% | 36.8 | 31.49% | 16.7 |
| 9 | | | | | | | 30.56% | 85.6 |

`-ec -w 4`: 33.68% (level 4), 32.04% (6), 31.09% (8). `-ec -w 16`: 32.98%,
31.39%, 30.33%.

`syc b` (one block of the whole file, `--time 1`, the best of two cores, load
16, turbo off, provisional), MB/s to compress / to decompress:

| level | `-w 1` | `-ec` | `-ec -w 1` |
|---|---|---|---|
| 4 | 35.64%, 45 / 2066 | 34.00%, 42 / 2425 | 33.95%, 41 / 1816 |
| 5 | 35.00%, 36 / 2215 | 33.68%, 33 / 2445 | 33.40%, 36 / 1890 |
| 6 | 34.11%, 27 / 2167 | 33.39%, 21 / 2492 | 32.26%, 27 / 1862 |
| 7 | 33.50%, 20 / 2136 | 32.78%, 6.6 / 2595 | 31.70%, 20 / 1867 |
| 8 | 33.10%, 14 / 2107 | 32.78%, 5.7 / 2271 | 31.29%, 14 / 1849 |

- A far table of 2^20 buckets or more gains 0.1 to 0.2 points and costs 10 to
  30% of time: it leaves the cache.
- Hashing 8 bytes beats 6 and 7 in size and time.
- With `lazy` 3 or more the prototype broke: after a match of 2 or 3 bytes
  the tables hold positions ahead of the one looked for. The final code skips
  them, and sylzwinfuzz tries `lazy` up to 4.

## The pipeline's memory (2026-12-23)

TPipeline kept 2N slots, each with a raw buffer and a payload buffer of a
block: 8 x 32 MiB with -t 4 on an archive. Now N + 2 slots with their
payloads, N + 1 raw buffers that go round (a worker gives one back as soon
as it has compressed it; decompressing, a job takes one when it starts and
Recycle returns it after the write), a queue any idle worker takes from,
and one codec context a worker. With one thread `a` also makes one reading
batch, not three.

Peak MiB, old -> new (best time of 2-3 runs the same within the noise,
load ~25):

| | a -1 | a -6 | x -6 | c -1 | d -1 |
|---|---|---|---|---|---|
| -t 1 | 86 -> 70 | 80 -> 65 | 27 -> 27 | 14 -> 14 | 10 -> 10 |
| -t 2 | 188 -> 148 | 182 -> 139 | 96 -> 96 | 49 -> 37 | 31 -> 27 |
| -t 4 | 327 -> 215 | 312 -> 210 | 179 -> 155 | 90 -> 57 | 55 -> 39 |
| -t 8 | 482 -> 239 | 465 -> 332 | 278 -> 219 | 168 -> 93 | 102 -> 64 |

- N + 4 slots or N + 2 raw buffers: 10-20% more memory, no faster.
- Why a job cannot wait for ever: a started job has its payload buffer, so
  it ends and frees its raw one whatever the main thread does (compress);
  a job and a raw buffer are given to a worker together, in order, so the
  oldest block always has one (decompress).
- Ending: the workers are all told first. TThread.WaitFor looks every
  100 ms, and one after another they took 0.1 s each.

## BLAKE2s in wider lanes (2026-12-23)

The fragments' hash was the next cost of an archive. `Blake2sMany`'s loop
moved to `src/sylzc_b2s.h`, included once per width: the four lanes of
before (SSE2, NEON), four with SSSE3 (rotations by 16 and 8 as byte
shuffles) and eight with AVX2. `Blake2sBest` asks cpuid (and xgetbv: the
system must save the wide registers); `Blake2sSimd` holds the choice, 0
under `--paths c`. The same hashes, the same archives.

MB/s of 64 KiB messages, one core (sycdedup, load ~10):

| | baseline | SSSE3 | AVX2 |
|---|---|---|---|
| linux-x86_64 | 853 | 964 | 1798 |
| win64 (wine) | 756 | 1023 | 2016 |
| linux-i386 | 315 (one message at a time) | 821 | 1415 |
| win32 (wine) | 323 (the same) | 821 | 1386 |

silesia/, -t 1 -1, CPU 26: `t` 570 -> 890 MB/s, `a` 189 -> 218 MB/s.

- A hashing task takes 16 fragments, not 8: with 8, lanes idle as soon as
  the shorter ones end (`a` 210 -> 218 MB/s; 32 is no better).
- Windows x86-64: gcc spills 32-byte vectors to a stack that is only
  16-aligned with aligned moves (gcc bug 54412), a crash now and then.
  build-c.sh has the assembler write them as unaligned
  (`-muse-unaligned-vector-move`, binutils 2.38) and defines
  SYLZC_WIN64_AVX2; with an older assembler that build stops at SSSE3.
- i386: FPC aligns the stack to 4 bytes, so both functions realign it.

## CRC-32 by the CPU (2026-12-23)

Slicing by 8 was 57% of `syc t` on a level-1 stream (perf, one core), 23%
on an archive, 16% of `c -1`, 9% of `a -1`. `sylzc_crc32_hw` (sylzc.c)
takes the CPU's instructions where they are found at startup (`CrcHasHw`,
sycblocks.pas); the tables stay for the rest, for `--paths c` and for the
last bytes; the same CRC.

- x86-64 and i386: PCLMULQDQ (cpuid), four 16-byte lanes folded 64 bytes
  on, from 64 bytes up. The 16 bytes left go through the tables: no
  Barrett step to get wrong, a few ns a call. The file stays baseline
  SSE2/i686 (`target` on the function; on i386 it aligns the stack, which
  FPC keeps to 4 bytes).
- arm64: the CRC32 instructions, 8 bytes each (HWCAP_CRC32 on Linux;
  every Mac). Not PMULL: the Raspberry Pi 4 has CRC32 but no PMULL.

silesia.tar, -t 1, CPU 26, load 4-8, best of 3, 1.0.0 -> now: `t`
1143 -> 2322 MB/s, `c -1` 324 -> 379 MB/s. syc s checks the three paths on
400 inputs (every length 1..150, and a CRC in two pieces).

`sylzedge K/N` runs a part of its cases, and CI runs one a CPU: the same
11602026 cases in 82 s instead of ~19 min of one core.

## An archive without some of its data, with -t 2 and up (2026-12-23)

`ReadAll` gave a batch back to the reader thread and then looked at
`b.last` to know whether to go on. In between, on a busy machine, the
reader could fill that same batch with the end of the files and set
`last`: the loop ended with one or two batches (up to 16 MiB) not stored.
`syc a` said all was well; its index was refused by every later command
("corrupt index (file size or reference count ...)" or "size does not
match its fragments"). From 0.3.4 to 1.0.0; never with -t 1, the default.
Seen once in some hundreds of runs at a load of 27; a `Sleep(50)` after
the event makes it happen every time, and with the fix never.

Now `last` is read before the batch goes back, and `CheckStored` compares
the bytes read with the bytes stored before the version is committed: any
such mistake ends in exit 4 with the archive as it was.

## The audit before 1.0.0, and the CLI's look (2026-11-17)

Four independent reviews (archives, streams and encryption, the CLI and the
file system, the sylz codec) each reproduced what they reported; 37 findings,
all fixed or documented (wiki Usage). The ones that mattered:

- **Temporary outputs followed symlinks.** `NAME.syc-partial` was opened with
  `fmCreate`, which follows a symlink already there: `syc x`, `c` and `d`
  could write through it outside `-o`, and the cleanup deleted a file syc had
  not created. `CreateTemp` (sycblocks) creates exclusively (`O_EXCL`,
  `CREATE_NEW`), numbered when the name is taken, and registers the file for
  the signal cleanup (Ctrl-C, SIGTERM, SIGHUP; the console's Ctrl-C).
- **Read errors were the end of the input.** FPC's `THandleStream.Read`
  returns 0 on a failed read; `ReadFull` now reads with `FileRead` and raises.
  `syc a` skips a file unreadable from the start and stops (archive unchanged)
  when one fails halfway.
- **Two `syc a` on one archive** corrupted it. A lock now: Linux an OFD lock
  (`fcntl F_OFD_SETLK`, through libc: FPC's share modes already take `flock`
  on the file, and a classic `fcntl` lock goes when any descriptor of the
  file is closed), Windows `LockFileEx` far past the data; none on macOS.
  libc's errno is read with `__errno_location` (`fpgeterrno` is the RTL's).
- **An archive stored inside one, cut by an interrupted append,** ended with
  a commit that the backward walk trusted: a commit is now taken only when a
  version header and an index ending at it are where it points.
- sylz: decoding into fewer than 64 bytes (dst nil from a plugin host) went
  to the fast loops, whose limit wrapped; a 32-bit Huffman end check
  overflowed past 256 MiB; the 32-bit plugin took blocks of 1 GiB it could not
  decode.
- `FormatTime` used today's UTC offset for every date; `localtime_r`'s
  `tm_gmtoff` / `SystemTimeToTzSpecificLocalTime` now (FPC 3.2.2 has no
  dated `GetLocalTimeOffset`).
- Text writes run with `{$I-}`: a failed write to stdout set `InOutRes` and
  every later write, stderr's included, was skipped; at exit stdout was
  flushed first and stderr's buffer lost. `CheckOutput` and an explicit
  `Flush(StdErr)`.

The CLI: `✓ ⚠ ✗ → ·` and a `━` bar only where they show (a terminal, a UTF-8
locale, TERM not linux/dumb; on Windows a console with escape sequences inside
Windows Terminal or a terminal that names itself, since conhost's fonts lack
the symbols); ASCII elsewhere, so logs look as before. Help is laid out in
sections and wrapped to the terminal. Names reach a terminal escaped
(`Printable`); pipes get the bytes.

## Memory and speed on modest hardware (2026-11-16)

`bench/modest.sh SYC INPUT DIR WORK [RUNNER]`: c/d at every level (one
thread), c -b 1..64, a/x at -t 1/2/4, the key at --kdf-mem 8/64/256,
from syc's own --stats. Run on x86-64 and i386 (one core of the Xeon,
taskset), Windows 7 with the 32-bit exe (win7 VM, 8 vCPU) and arm64
(emulated VM: memory only). Tables in the wiki's "Memory and speed".

- Streams: ~15 MiB to compress, ~10 to decompress, any level (4 MiB
  blocks: ~3.5 blocks to compress, ~2.5 to decompress); the optimal
  parser adds a few MiB. 32-bit: same memory, 20-35% slower.
- Archives, one thread: a 70-85 MiB, x 25-30 MiB (16 MiB blocks); a
  keeps three 8 MiB hashing buffers, so a -b 1 is still 34 MiB.
- Threads: TPipeline has 2·N slots, each a block plus its packed form:
  a -t 4 260-330 MiB, x -t 4 ~180 MiB, c -t 8 162, d -t 8 102. By design
  (keeps workers fed); documented: fewer threads or a smaller -b on a
  machine short of memory.
- Windows XP cannot run syc: BCryptGenRandom (bcrypt.dll) and
  CreateSymbolicLinkW are static imports, both Vista+ (and
  BCRYPT_USE_SYSTEM_PREFERRED_RNG is 7+). Windows 7 is the floor.

## Fuzzing whole archives and streams (2026-11-16)

`tests/fuzzarc.py SYC WORKDIR`: seeds of every format (archives of three
versions: plain, -ec -9, -F 2, -F 2 -ec, several blocks, encrypted,
--visible-names; seven streams; the 18 files of tests/compat/), damaged
and run through t, l, i and x (streams: t, i, d) with a time and memory
limit. Mutations: bytes (flips, edge values, u32s, cut, insert, splice,
truncate, append), and through the format: a version's index re-emitted
with a valid CRC-32, or sealed again with the key (hostile paths, a
symlink with a file under it, counts in the billions, references and
sizes out of range, order, types, times), and a block damaged with its
CRC-32 or seal made valid (the fragment hashes must catch it). Checks:
no signal, runtime error, hang or exit other than 0/1/3; x exit 0 gives
one of the seed's versions; t ok means x ok; nothing written outside
-o; agreement with tools/syc_ref.py (t's verdict and the last version).
`--chk` runs every other case on a build with -Cr -Co -CR -Ct, `--vg` a
share under valgrind on a build with -Facmem (the C heap, which memcheck
sees). CI runs it a minute on Linux.

Found and fixed:
- **A stream with bytes after its end** was decoded as if they were not
  there, exit 0, when not encrypted: `cat a.sylz b.sylz | syc d` gave a
  alone. The format says nothing follows `end`; now exit 3 (it already
  was for encrypted streams).
- **`syc i`/`l` on a version time no date can show** (the version head
  has no checksum of its own in format 2): "Invalid floating point
  operation", exit 4. `FormatTime` shows `????-??-?? ??:??:??` outside
  years 1-9999.
- Range checks (harmless in the release build, where the value wrapped
  and was refused anyway): a block size above 2^63 compared signed; a
  reference step that could overflow Int64 (now checked before it is
  added); a version number above 2^31 passed to Format.
- **Paths not in UTF-8:** on Unix syc stores the bytes the system gives
  (a Latin-1 name, say), as every version did; the wiki said UTF-8 and
  the reference reader failed on them. Both now say and do the same
  (surrogateescape in syc_ref.py).
- sycdev's run generator wrapped a byte under -Cr (self-test only).

Not changed: an index can put an entry under a file or a symlink (no
writer makes one); t passes it, x cannot make that directory (exit 4) or
symlink (exit 1). Nothing is written outside -o: symlinks are made last,
and a directory on the way that is a symlink is skipped.

The run: 60 minutes, 24 processes, about 958,000 cases (half on the
checked build, 3% under valgrind, 30% and every index case against the
reference reader): no findings after the fixes.

## Names on Windows; long paths; UTF-8 output; "\" on Unix (2026-11-15)

Tested on Windows 10 (the win10 VM, 64- and 32-bit binaries) with
`tests/names/check.py`, now in CI on every platform. Four fixes:

- **Path traversal on Windows (security).** `syc x` turned "/" into "\"
  and nothing else, so a name that Linux allows went through as Windows
  reads it. With 0.10.0 on Windows, from an archive written on Linux,
  `..\..\..\escaped.txt` landed two directories above `-o`, and
  `C:\Users\Public\syc-evil2.txt` was written there (no `-o`).
  `WindowsName` (sycfs) now rejects, per component: `\ : * ? " < > |`
  and control characters (separators, drives, data streams), a trailing
  dot or space (Windows drops them), device names (CON, PRN, AUX, NUL,
  COM0-9, LPT0-9, COM¹²³, CONIN$, CONOUT$, any extension). `syc x` on
  Windows skips such entries with a warning, exit 1.
- **"\" on Unix.** FPC's `AllowDirectorySeparators` holds "\" on Unix
  too, so `ForceDirectories`/`ExtractFileDir` split `..\..\x` and could
  create (empty) directories outside the output directory, or stop with
  exit 4. syc now sets it to ['/'] on Unix; `StoredPath` turns "\" into
  "/" and drops a drive letter only on Windows (on Unix `a\b` is a name).
- **Paths over 260 characters on Windows** failed (`cannot read`).
  `LongPath` gives the `\\?\` form when the full path reaches 248
  characters; every W call in sycfs, the file streams of `a`/`x`,
  `ReplaceFile`, and `ForceDirs` (FPC's ForceDirectories does not take
  that prefix) go through it. No need for `LongPathsEnabled` (0 on win10).
- **stdout and stderr in UTF-8 on Windows.** Into a pipe or a file, the
  RTL converted text to the ANSI code page: `syc l` wrote "ñ" as one byte
  (cp1252) and names outside it as "?". `SetTextCodePage(Output/StdErr,
  CP_UTF8)`. The console showed them right before and after (ConPTY).

Also checked there: Unicode names (Greek, Cyrillic, Arabic, Japanese,
emoji, a combining accent) through a, l, l --null, x, x -O NAME; a
Unicode password with -p, SYC_PASSWORD and --password-file.

## Files over 4 GiB (2026-11-15)

A 4.6 GB file (4.4 GB random, then silesia.tar) through every path, with
the 0.10.0 sources: `c`/`d` (also through stdin and stdout), `a` (a new
archive, then a second version written past 4 GiB, also `a -` to stdout),
`l -l`, `i`, `t`, `x -u 1`, and all of it encrypted (`-p`). All exact on
linux-x86_64, linux-i386 and windows-i386 (wine). The progress line,
`--stats` and `i` count past 4 GiB correctly on 32-bit (sizes, offsets
and counters are Int64/UInt64 throughout; the index stores sizes as
varints). `tests/bigtest.sh SYC WORKDIR` repeats it; it is not in CI
(about 14 GB of disk).

`a` took 115-150 s on /mnt/IA_LAB against 18 s on tmpfs: the disk, not
syc. `a` fsyncs the archive before its commit (and `c` does not), and a
plain `dd conv=fsync` of 1.6 GB took 88 s on that disk at the time
(shared, I/O pressure ~30%).

## Encryption frozen: archive format 4, stream version 6 (2026-11-14)

Before freezing, a separate review pass (design and code, read-only) went
over the spec and the code; what it found and what was done:

- **Format** (fixed by new numbers, format 3 / version 5 still read,
  appended to and rekeyed; fixtures written by 0.9.0 in `tests/enc3/`):
  the `--visible-names` index had a CRC only (forged a setuid file that
  `syc x -p` restored); vhead time, codec and the end marker were not
  covered; versions of two copies could be spliced; the gear table came
  from 64 bits through splitmix64 (invertible); no key commitment. Format 4:
  index record sealed in both modes (readable payload authenticated as
  AAD), vhead in every AAD, previous index tag in the index AAD, key check
  BLAKE2s(K, "syc key check") in a 248-byte key record, gear from 64 keyed
  BLAKE2s, passes <= 64.
- **Code**: Argon2's `SetLength(mem, mBlocks)` wrapped on 32-bit for
  m = 4 GiB (heap overrun before any password check; now checked in 64
  bits, exit 4 "out of memory" on linux-i386 and win32 under wine);
  `--kdf-mem-max` (1024 MiB default); a password given for an unencrypted
  file refused (env only: warning, append refused); end marker and time
  checked; stream flags checked; `syc k` keeps t and p; echo restored on
  SIGINT/TERM/HUP; inline passwords and the C ChaCha state wiped.
- **Checks**: every byte of small encrypted archives (both modes) and a
  stream flipped: all exit 3 except the last commit (exit 1, rollback to
  the version before). `syc_ref.py` reads format 4 and recuts files with the
  keyed table (a wrong table is caught); a forged readable index is a
  bad vector.

## v4/v5 compression on arm64: the C paths of levels 0-3 (2026-11-13)

GitHub's arm64 machines (bench.yml, silesia.tar) had v4 compressing
slower than v2 at levels 0-3 and v5 slower than v3 at -ec 0-1, where the
x86-64 assembler had it faster everywhere: linux-arm64 -2.9 -2.9 -6.7
-5.5% (v4 against v2, levels 0-3), -6.6 -5.0% (v5 against v3, -ec 0-1);
macOS -3.9% and -2.7% at levels 2-3. arm64 runs the C compressors
(sylzc.c: gcc on Linux, clang on macOS) and FPC's aarch64 code for the
rest. The encoder's choices are frozen with the format: every change
below writes the same bytes (blocks dumped and compared with the base's
at every level, v2 to v5, assembler, C and Pascal paths, silesia.tar,
mixed.tar and small files; arm64 and i386 builds on mixed.tar; CI's
hashes unchanged).

How it was measured: a temporary branch (bench/arm64-compress, deleted
since) whose bench.yml built the base commit (b1f563e) and up to six
variants of this branch in one job and compressed silesia.tar with them
interleaved (sylzbench -t 0.5, best of 5 rounds on Linux, 10-15 on
macOS); on linux-arm64 also perf, which works on ubuntu-24.04-arm
(linux-tools for the runner's kernel, paranoid -1): `perf stat` of a
compress-only harness (cycles, instructions, branch misses per input
byte, 4 compressions less 1) and `perf record`/`annotate` on cycles
(instruction sampling there has the same skid and told nothing more).
linux-arm64 repeats within 0.3% between identical binaries in a job and
about 1% between jobs; macOS (a VM) moved identical binaries by up to
10% in some jobs, even as the best of 12 rounds, and within 1% in
others.

What it was, and what changed:

- FPC 3.2.2 has no Move of its own for aarch64: the generic one copies a
  byte at a time unless source and destination share their alignment
  mod 8, so EmitFinish's copies of the offsets and literals into the
  block were chance: the same build's v4 level 0 ran 723 MB/s on one
  runner's silesia.tar and 676 on another's (Move 0.8% against 4.8% of
  the samples); v2 level 0 had it at 7% of its compression. CopyOut
  (Pascal: 8-byte moves on aarch64, Move elsewhere) makes those copies.
  It speeds v2 as much as v4 (v2 level 0 +5.5%).
- levels 2-3, gcc's register allocation of compress_mid4_core (now v4's
  own function; compress_mid_core is v2's): with the emitter's state,
  the values kept across its calls and the inlined counts in the one
  loop, it made the hash multipliers again at every position (mov/movk,
  five instructions), kept mflimit and the candidate's distance on the
  stack and computed fast_dist with a select. The multipliers are
  locals hidden from gcc by an empty asm on arm64 (`__asm__("" :
  "+r"(kl), "+r"(ks))`, which keeps them in registers: +2.5% at level 2,
  +3% at level 3); the candidate test works on the candidate's position
  (r = pos - 1 - ((pos - 1 - entry) & 0xFFFF); r < 0: before src), +4%;
  a position's 8 bytes are loaded once for both hashes, both candidates'
  tests and (64-bit) the previous offset's test against a pointer kept
  per match (+1%). x86 multiplies by immediates: there the asm only
  takes registers (+1-8% instructions on x86-64 and i386), so it is
  arm64's alone; the pointer costs i386 registers and is 64-bit only.
- levels 0-1, the probes: the first 64 after a match test the previous
  offset (v4's encoder). For gcc, the 8 bytes loaded for a probe's hash
  give the next probe's 4 to compare (64-bit; on i386 one register more
  was 9% slower, it reads them again), the candidate is ip less the
  branchless distance, and those probes run on one counter bounded by
  both 64 and mflimit: +4.5% on linux-arm64. clang compiled the first
  form better (with the new one macOS levels 0-1 were 5-6% slower:
  bisected on GitHub) and keeps it.
- every level 0-3, the tokens of the sequences with no code: 16% of the
  sequences at level 0 on silesia.tar, 7% at level 2, each a call of
  put_tokens4 and find_split4's search of the table. An open chunk's
  codes do not change: a memo per chunk keeps them (a u32 per kind,
  literals up to LIT_SPLIT4 and match length up to ML_SPLIT4, the tokens
  in its low bytes, 0xFF in the others; 17 KiB in the record buffer 8
  words past the levels 0-3 records, which sylz.pas checks it holds),
  filled as asked for and written with one 4-byte store. A field for it
  in sylzc_emit made the struct the v2 loops copy bigger and i386's v2
  level 0 4% slower; it is at recEnd + 8 words instead.
- the flush: FPC's CountAll4 took 1% of level 0. FlushChunk4 counts an
  open chunk in C (sylzc_count_chunk4: the count without the sums only a
  closed chunk weighs), and sylzc_put_chunk4 clears the memo and writes
  the records' split tokens through it, so the open chunk after it
  starts with them. The x86-64 assembler's flush is the same code (1%
  fewer instructions there).
- the emitter's write state in a local (open4_state) instead of the
  escaped sylzc_emit: neutral on linux-arm64 (+0.6% level 0, -0.5% level
  2); with its fields used once a sequence in memory, 1-2% slower.

Measured and not kept: the searches between matches in functions of
their own (no change at levels 2-3, level 0 4% slower: the calls' spills
cost what the loops gained); both tables' entries and candidates loaded
before the previous offset's test (6% slower); the level 2 lookahead's
table entry read before the count (2% slower); the match count not
inlined (2% slower); as a diagnostic, v4 level 2 without the previous
offset's test (a different parse) was no faster, which pointed at the
per-match code and the register allocation rather than the test.

GitHub, one job each, base (b1f563e) against this branch, compress MB/s
(best of 5 rounds on Linux, 15 on macOS):

linux-arm64 (ubuntu-24.04-arm):

| format | level | base | branch | | new against old: base | branch |
|---|---|---|---|---|---|---|
| v2 | 0 | 694.2 | 734.9 | +5.9% | | |
| v4 | 0 | 676.3 | 788.8 | +16.6% | -2.6% | **+7.3%** |
| v2 | 1 | 633.6 | 659.6 | +4.1% | | |
| v4 | 1 | 615.1 | 696.6 | +13.3% | -2.9% | **+5.6%** |
| v2 | 2 | 366.7 | 370.9 | +1.1% | | |
| v4 | 2 | 342.5 | 382.9 | +11.8% | -6.6% | **+3.2%** |
| v2 | 3 | 312.8 | 310.4 | -0.8% | | |
| v4 | 3 | 296.6 | 333.6 | +12.5% | -5.2% | **+7.5%** |
| v3 | -ec 0 | 340.0 | 338.4 | -0.5% | | |
| v5 | -ec 0 | 317.9 | 348.1 | +9.5% | -6.5% | **+2.9%** |
| v3 | -ec 1 | 293.4 | 288.1 | -1.8% | | |
| v5 | -ec 1 | 278.1 | 306.4 | +10.2% | -5.2% | **+6.4%** |

perf stat there (compress only, cycles per byte, base -> branch): v2
4.84 -> 4.61, 5.31 -> 5.11, 9.01 -> 8.92, 10.58 -> 10.64; v4 5.03 ->
4.29, 5.45 -> 4.84, 9.51 -> 8.48, 11.06 -> 9.78 (levels 0-3); v3 9.74
-> 9.78, 11.28 -> 11.52; v5 10.26 -> 9.37, 11.79 -> 10.65 (-ec 0-1).
Instructions per byte, v4 against v2 now: 11.85/12.35, 11.66/11.93,
18.03/19.47, 20.04/23.09.

macos-arm64 (macos-latest; in this job identical v2 code moved by up to
4.5%, so read the margins within a column):

| format | level | base | branch | | new against old: base | branch |
|---|---|---|---|---|---|---|
| v2 | 0 | 694.7 | 686.7 | -1.2% | | |
| v4 | 0 | 756.9 | 765.3 | +1.1% | +9.0% | **+11.4%** |
| v2 | 1 | 677.3 | 667.0 | -1.5% | | |
| v4 | 1 | 729.8 | 691.1 | -5.3% | +7.8% | **+3.6%** |
| v2 | 2 | 380.1 | 363.2 | -4.5% | | |
| v4 | 2 | 361.7 | 384.8 | +6.4% | -4.8% | **+6.0%** |
| v2 | 3 | 335.9 | 323.6 | -3.6% | | |
| v4 | 3 | 331.3 | 336.8 | +1.7% | -1.4% | **+4.1%** |
| v3 | -ec 0 | 338.1 | 347.9 | +2.9% | | |
| v5 | -ec 0 | 339.3 | 366.9 | +8.2% | +0.3% | **+5.5%** |
| v3 | -ec 1 | 308.7 | 304.0 | -1.5% | | |
| v5 | -ec 1 | 299.1 | 325.1 | +8.7% | -3.1% | **+6.9%** |

In a quieter macOS job (v2 within 0.4% across six builds) the levels 2-3
and -ec 0-1 changes gave v4 +5.1% / +6.5% and v5 +4.8% / +5.6% over the
base; the memo cost clang's level 1 about 1.5% (bisect job).

x86 (CPU 28 here, perf stat cycles:u per byte, base -> branch): the
x86-64 assembler runs the same code apart from the flush (instructions
-0.1 per byte at levels 0-3, cycles within noise: v4 5.84 -> 5.76, 6.23
-> 6.39, 11.51 -> 10.93, 15.74 -> 15.82). The x86-64 C path (SYLZ_C=1):
v4 7.15 -> 6.55, 7.57 -> 6.95, 13.34 -> 12.11, 18.05 -> 15.98, v2 the
same within noise (its level 3 C code compiles 2% bigger now that
compress_mid_core is v2's alone). i386 (gcc -m32 build, C): v4 9.51 ->
9.45, 10.00 -> 10.17, 18.21 -> 17.56, 24.54 -> 24.33 with 3-10% fewer
instructions; v2 unchanged (single runs here move by 2-4%).

Left: -ec 0 on linux-arm64 at +2.9%, the thinnest; macOS level 1 below
the base by a few percent (the memo's cost under clang) while above v2;
the i386 v4 level 1 within noise of the base.

## Huffman bulk loops in C (2026-11-13)

GitHub's machines (bench.yml) showed v5 decoding 11-14% faster than v3
on x86-64 but 4-12% slower on arm64 (Linux and macOS) at every -ec
level. arm64 has no assembler: the LZ part runs in C, the literals in
the Pascal bulk loops of sylzhuf.pas, and FPC's aarch64 code for them
keeps the streams' state in memory (on x86-64, with C LZ and the Pascal
loops forced, v5 and v3 decoded about the same). Now sylzc.c has the
two kernels, sylzc_huf_bulk4 (v3's four streams) and sylzc_huf_bulk8
(v5's eight), with the assembler kernels' contracts: the THufBulk /
THufBulk8 records, the caller's count of the rounds the input allows,
the Pascal tails after them. They run wherever there is no x86-64
assembler (arm64, i386, win32, macOS), unless -dSYLZ_PUREPASCAL;
HufPreferC takes them on x86-64 too (--paths c, SYLZ_C=1), so the
self-test's C path, sylzfuzz and sylzedge exercise them there. sylzfuzz
also decodes each damaged Huffman chunk with the Pascal loops and wants
the same result.

- bulk4: Giesen's refill and five symbols a stream per round, as
  HufBulkX64 (the count kept in a byte, the whole entry subtracted).
- bulk8: each stream's 8 bytes loaded at its bit position per round;
  on 64-bit targets bit 63 set as a mark, so the round's bits are one
  clz (as HufBulk8X64), on 32-bit ones the entries added up. Positions
  as bit offsets from the lowest stream (32-bit targets keep them in a
  register, not the record's address times 8). Nothing is read after
  the last round (the assembler reloads there).
- gcc -O2 kept the inner loop over the five rows (a counter and branch
  per row) and in its first form SLP-vectorized the eight bit counts
  and positions into NEON registers (fmov/ins on the chain): the rows
  written out and the clz mark fixed both. On i386 the loop is 4-7%
  faster than the rows written out, so 32-bit targets keep it.
- A shift by the whole table entry & 63 is a shift by the length (the
  symbol sits at bit 8), free on arm64 and x86.

x86-64 here (CPU 21, decode only, sylzbench with SYLZ_LOAD, MB/s, best
of 3 interleaved rounds), C LZ (SYLZ_C=1) with the Pascal loops
(SYLZ_NOHUFASM=1) against the C kernels:

| file | level | v3 Pascal | v3 C | | v5 Pascal | v5 C | | v5/v3 Pascal | v5/v3 C |
|---|---|---|---|---|---|---|---|---|---|
| silesia | 1 | 1544 | 1938 | +25.6% | 1468 | 2197 | +49.7% | -4.9% | +13.4% |
| silesia | 6 | 1642 | 2076 | +26.4% | 1628 | 2373 | +45.7% | -0.8% | +14.3% |
| silesia | 9 | 1529 | 2071 | +35.4% | 1506 | 2394 | +59.0% | -1.5% | +15.6% |
| mixed | 1 | 977 | 1445 | +47.9% | 923 | 1700 | +84.1% | -5.5% | +17.6% |
| mixed | 6 | 990 | 1527 | +54.2% | 981 | 1804 | +83.8% | -0.9% | +18.2% |
| mixed | 9 | 994 | 1510 | +51.9% | 957 | 1836 | +91.9% | -3.8% | +21.6% |

(The assembler, same rounds: silesia v3 2391 / 2376 / 2393, v5 2898 /
3147 / 3190; mixed v3 1886 / 1914 / 1934, v5 2195 / 2342 / 2368.)

i386 (gcc -m32 build, same machine and blocks), Pascal loops against C:

| file | level | v3 Pascal | v3 C | | v5 Pascal | v5 C | | v5/v3 Pascal | v5/v3 C |
|---|---|---|---|---|---|---|---|---|---|
| silesia | 1 | 951 | 1155 | +21.4% | 966 | 1360 | +40.9% | +1.5% | +17.8% |
| silesia | 6 | 1018 | 1226 | +20.5% | 1018 | 1435 | +40.9% | +0.0% | +17.0% |
| silesia | 9 | 964 | 1174 | +21.8% | 906 | 1371 | +51.4% | -6.0% | +16.8% |
| mixed | 1 | 579 | 792 | +36.8% | 543 | 896 | +65.0% | -6.1% | +13.2% |
| mixed | 6 | 609 | 813 | +33.7% | 581 | 980 | +68.7% | -4.6% | +20.5% |
| mixed | 9 | 582 | 770 | +32.3% | 553 | 917 | +66.0% | -5.1% | +19.1% |

GitHub's arm64 machines, silesia.tar, decode only, this branch against
its base (4f49f27) in the same job (bench.yml changed on a temporary
branch: blocks dumped once, three interleaved rounds, the best), MB/s.
The last two columns: this branch with the Pascal loops (SYLZ_NOHUFASM).

linux-arm64 (ubuntu-24.04-arm):

| level | v3 base | v3 C | | v5 base | v5 C | | v5/v3 base | v5/v3 C | v3 Pascal | v5 Pascal |
|---|---|---|---|---|---|---|---|---|---|---|
| 0 | 2376 | 2650 | +11.6% | 2134 | 3232 | +51.5% | -10.2% | +22.0% | 2201 | 2138 |
| 1 | 2389 | 2659 | +11.3% | 2177 | 3281 | +50.7% | -8.9% | +23.4% | 2222 | 2179 |
| 2 | 2426 | 2722 | +12.2% | 2198 | 3335 | +51.7% | -9.4% | +22.5% | 2252 | 2197 |
| 3 | 2445 | 2727 | +11.6% | 2245 | 3411 | +51.9% | -8.1% | +25.1% | 2258 | 2249 |
| 4 | 2438 | 2704 | +10.9% | 2283 | 3464 | +51.7% | -6.4% | +28.1% | 2262 | 2286 |
| 5 | 2424 | 2694 | +11.1% | 2299 | 3502 | +52.4% | -5.2% | +30.0% | 2258 | 2299 |
| 6 | 2430 | 2691 | +10.7% | 2318 | 3544 | +52.9% | -4.6% | +31.7% | 2261 | 2322 |
| 7 | 2515 | 2824 | +12.3% | 2321 | 3680 | +58.5% | -7.7% | +30.3% | 2327 | 2323 |
| 8 | 2525 | 2827 | +12.0% | 2325 | 3689 | +58.6% | -7.9% | +30.5% | 2330 | 2329 |
| 9 | 2424 | 2777 | +14.6% | 2146 | 3632 | +69.2% | -11.5% | +30.8% | 2217 | 2142 |
| 10 | 2425 | 2784 | +14.8% | 2144 | 3656 | +70.5% | -11.6% | +31.3% | 2216 | 2152 |

macos-arm64 (macos-latest, a VM: noisier):

| level | v3 base | v3 C | | v5 base | v5 C | | v5/v3 base | v5/v3 C | v3 Pascal | v5 Pascal |
|---|---|---|---|---|---|---|---|---|---|---|
| 0 | 3138 | 3484 | +11.0% | 3064 | 4446 | +45.1% | -2.3% | +27.6% | 3058 | 2947 |
| 1 | 3180 | 3467 | +9.0% | 3194 | 4765 | +49.2% | +0.4% | +37.5% | 3232 | 3017 |
| 2 | 3189 | 3479 | +9.1% | 3191 | 4919 | +54.1% | +0.1% | +41.4% | 3111 | 2989 |
| 3 | 3225 | 3715 | +15.2% | 3152 | 4978 | +57.9% | -2.3% | +34.0% | 3124 | 3089 |
| 4 | 3276 | 3637 | +11.0% | 3368 | 5049 | +49.9% | +2.8% | +38.8% | 3249 | 3146 |
| 5 | 3308 | 3648 | +10.3% | 3306 | 4891 | +47.9% | -0.1% | +34.1% | 3308 | 3182 |
| 6 | 3329 | 3777 | +13.4% | 3260 | 5228 | +60.3% | -2.1% | +38.4% | 3308 | 3226 |
| 7 | 3529 | 3999 | +13.3% | 3442 | 5151 | +49.7% | -2.5% | +28.8% | 3644 | 3236 |
| 8 | 3553 | 4017 | +13.1% | 3429 | 5163 | +50.6% | -3.5% | +28.5% | 3594 | 3264 |
| 9 | 3354 | 3825 | +14.1% | 2975 | 4965 | +66.9% | -11.3% | +29.8% | 3454 | 2990 |
| 10 | 3388 | 3854 | +13.8% | 2998 | 4930 | +64.5% | -11.5% | +27.9% | 3542 | 2984 |

v5 now decodes 22-31% faster than v3 on linux-arm64 and 28-41% on
macOS, and v3 itself 9-15% faster than before. x86-64 runs the
assembler as before (bench.yml's windows-x64, same runner type both
times: within 1%). Across separate runs the cloud machines differ by up
to 50% (linux-x64) or 20% (macOS), so only same-job comparisons count;
silesia.tar is built by tar on each runner (member order, headers), so
compressed sizes differ by a few bytes between runs.

Left as is: on linux-arm64 the Pascal loops in this build run ~7%
slower than the base's for v3 (2201 against 2376 at level 0; macOS the
same within noise). HufDecodeChunk now always has the bulk record and
the kernel calls besides the Pascal loop; probably FPC's aarch64
register allocation of the whole function suffers (not looked into).
Only --paths pascal and
SYLZ_NOHUFASM run that loop there.

## sylz formats v4 and v5, the branches integrated (2026-11-13, provisional)

Asked for: v4 better than v2 and v5 better than v3 in ratio, compression
speed and decompression speed at every level 0-10. Six branches worked
on it in parallel (each reviewed; their history below) and were merged
into one (branch v4-integrated). The format, as integrated (full
description: wiki, sylz format; `--format 4`, codec 2):

- three streams: tokens (a byte each), offsets (2 bytes, only for the
  sequences that take a new one), literals; v5 = v4 with its literals in
  Huffman chunks of eight interleaved streams (mode 3);
- a token's table entry gives literals 0..16 or extended, a match 0..32
  or extended, new or previous offset; what has no code of its own is
  split into plain tokens, only runs over 32 and matches over 64 extend;
- the table is the built-in one at each block's start; a chunk can
  replace entries (3 bytes each), for itself and the chunks after it;
- block header u32 (bit 30: v4/v5, bit 31: v5); with bit 29 a block of
  one small chunk carries that chunk's header and the offsets' count;
  else the count is a 1-5 byte varint after the tokens; chunk headers
  of 2 or 4 bytes;
- an encoder may write a v2/v3 block instead (decoders go by the
  header), or a block with no tokens (header and literals).

The encoder, level by level:

- **0-3**: a chunk's first 8192 sequences (FAST_PREFIX4) are recorded;
  the table's update comes from them (each counted as 16, no more
  replacements than they leave room for under SylzBound), then they are
  written and the chunk stays open: the next sequences go in as tokens
  as they are found, with the updated table, up to 131072 token bytes
  (CloseChunk4 writes the 2- or 4-byte header). Assembler (x86-64), C and
  Pascal write the same bytes; the assembler writes exact codes and the
  literal-and-match pairs and calls PutTokens4 for the rest (any split
  with a code, as the update counted it). Levels 0-1: the search goes on
  at a match's end, the previous offset tried one byte on in the first
  64 probes. Levels 2-3: two hash tables, the previous offset one byte
  on, a short repeat giving way to a longer match one byte before it.
- **4-8**: hash chains with the previous offset one byte on before each
  search, literal runs stepped over (every 1 + run shr 7 bytes); chunks
  of 131072 recorded sequences, each one's update from all of them,
  counted as recorded in the C parse.
- **9-10**: the optimal parser with the path's offset in the node; level
  10's tree 128 deep. v5 takes v3's levels (V5_LEVELS) with v4's
  parsers; -ec 9/10 price literals by their Huffman codes, the first
  parse with a shallow tree.
- every level: a block bigger than its input goes out with no tokens;
  a block of one chunk goes out in v2's layout where that is smaller;
  trailing sequences that cost more than their match saves are dropped.

The decoder: per chunk, the counted fast loop (assembler, C or Pascal;
the previous distance read from the offset stream once the block has
read an offset, distances under 16 without a loop, escapes copied 128
bytes at a time), then an escape, a refill of v5's literals, or the
exact loop. v5's literal chunks are decoded one at a time as the
sequences reach them, into a buffer that stays in cache. The fast table
(TFast4) follows the running table entry by entry.

Results, one block of each corpus, CPU 17, user-space cycles per byte
(perf stat: 3 minus 1 compressions, 2 minus 1 at levels 7-10; 11 minus
1 decodes; the least of 2 interleaved rounds, 1 at levels 9-10, 4 for
the closest cells); v3 and v5 by -ec level:

**silesia.tar, v4 against v2** (perf cycles:u per byte on CPU 17)

| level | ratio v2 | ratio v4 | compress v2 | compress v4 | | decompress v2 | decompress v4 | |
|---|---|---|---|---|---|---|---|---|
| 0 | 46.51% | **44.67%** | 6.37 | 5.83 | -8.5% | 1.030 | 0.768 | -25.5% |
| 1 | 44.55% | **42.82%** | 6.86 | 6.29 | -8.4% | 1.036 | 0.776 | -25.1% |
| 2 | 40.89% | **39.39%** | 12.42 | 11.45 | -7.8% | 1.102 | 0.902 | -18.2% |
| 3 | 39.99% | **38.59%** | 16.81 | 15.56 | -7.4% | 1.095 | 0.920 | -15.9% |
| 4 | 38.80% | **37.48%** | 36.55 | 33.66 | -7.9% | 1.082 | 0.900 | -16.8% |
| 5 | 37.78% | **36.58%** | 50.03 | 46.87 | -6.3% | 1.064 | 0.856 | -19.5% |
| 6 | 37.13% | **36.00%** | 66.43 | 63.28 | -4.7% | 1.091 | 0.886 | -18.8% |
| 7 | 36.73% | **35.65%** | 89.23 | 78.88 | -11.6% | 1.047 | 0.853 | -18.6% |
| 8 | 36.38% | **35.35%** | 145.05 | 119.63 | -17.5% | 1.053 | 0.844 | -19.8% |
| 9 | 36.04% | **34.96%** | 414.18 | 386.78 | -6.6% | 0.991 | 0.798 | -19.5% |
| 10 | 36.03% | **34.94%** | 494.01 | 448.45 | -9.2% | 0.988 | 0.880 | -10.9% |

**silesia.tar, v5 against v3** (perf cycles:u per byte on CPU 17)

| level | ratio v3 | ratio v5 | compress v3 | compress v5 | | decompress v3 | decompress v5 | |
|---|---|---|---|---|---|---|---|---|
| 0 | 38.80% | **37.22%** | 13.13 | 12.30 | -6.4% | 1.455 | 1.162 | -20.1% |
| 1 | 37.99% | **36.52%** | 18.38 | 16.35 | -11.0% | 1.422 | 1.171 | -17.7% |
| 2 | 36.72% | **35.37%** | 37.15 | 35.23 | -5.2% | 1.420 | 1.123 | -21.0% |
| 3 | 35.79% | **34.55%** | 51.28 | 47.48 | -7.4% | 1.401 | 1.097 | -21.7% |
| 4 | 35.18% | **34.00%** | 67.31 | 63.75 | -5.3% | 1.426 | 1.092 | -23.4% |
| 5 | 34.80% | **33.68%** | 91.20 | 81.45 | -10.7% | 1.382 | 1.133 | -18.0% |
| 6 | 34.47% | **33.39%** | 129.43 | 123.44 | -4.6% | 1.371 | 1.075 | -21.6% |
| 7 | 33.99% | **32.82%** | 413.29 | 382.99 | -7.3% | 1.330 | 1.028 | -22.7% |
| 8 | 33.98% | **32.80%** | 487.81 | 450.29 | -7.7% | 1.310 | 1.037 | -20.9% |
| 9 | 33.61% | **32.40%** | 839.28 | 563.90 | -32.8% | 1.384 | 1.057 | -23.6% |
| 10 | 33.60% | **32.38%** | 987.67 | 629.47 | -36.3% | 1.468 | 1.064 | -27.6% |

**mixed.tar, v4 against v2** (perf cycles:u per byte on CPU 17)

| level | ratio v2 | ratio v4 | compress v2 | compress v4 | | decompress v2 | decompress v4 | |
|---|---|---|---|---|---|---|---|---|
| 0 | 66.31% | **64.83%** | 4.70 | 4.24 | -9.8% | 0.990 | 0.856 | -13.5% |
| 1 | 65.59% | **64.23%** | 5.00 | 4.55 | -9.0% | 0.965 | 0.838 | -13.1% |
| 2 | 63.29% | **62.01%** | 12.08 | 9.68 | -19.9% | 1.028 | 0.943 | -8.3% |
| 3 | 62.89% | **61.73%** | 15.87 | 13.77 | -13.2% | 1.042 | 0.961 | -7.8% |
| 4 | 61.55% | **60.49%** | 44.17 | 29.44 | -33.4% | 1.046 | 0.943 | -9.8% |
| 5 | 61.10% | **60.10%** | 65.14 | 40.95 | -37.1% | 1.026 | 0.934 | -8.9% |
| 6 | 60.83% | **59.87%** | 78.63 | 51.50 | -34.5% | 1.040 | 0.929 | -10.7% |
| 7 | 60.68% | **59.75%** | 98.12 | 59.95 | -38.9% | 1.012 | 0.919 | -9.2% |
| 8 | 60.55% | **59.64%** | 122.45 | 88.72 | -27.5% | 1.003 | 0.902 | -10.1% |
| 9 | 60.42% | **59.40%** | 267.21 | 246.36 | -7.8% | 0.972 | 0.926 | -4.8% |
| 10 | 60.39% | **59.37%** | 372.89 | 297.37 | -20.3% | 0.934 | 0.859 | -8.1% |

**mixed.tar, v5 against v3** (perf cycles:u per byte on CPU 17)

| level | ratio v3 | ratio v5 | compress v3 | compress v5 | | decompress v3 | decompress v5 | |
|---|---|---|---|---|---|---|---|---|
| 0 | 59.78% | **58.48%** | 14.26 | 13.25 | -7.1% | 1.932 | 1.506 | -22.1% |
| 1 | 59.46% | **58.27%** | 19.29 | 16.51 | -14.4% | 1.888 | 1.497 | -20.7% |
| 2 | 58.30% | **57.15%** | 48.67 | 32.05 | -34.1% | 1.881 | 1.474 | -21.6% |
| 3 | 57.86% | **56.82%** | 68.88 | 45.63 | -33.8% | 1.852 | 1.447 | -21.9% |
| 4 | 57.62% | **56.61%** | 83.62 | 56.64 | -32.3% | 1.850 | 1.459 | -21.1% |
| 5 | 57.48% | **56.48%** | 94.72 | 66.79 | -29.5% | 1.870 | 1.466 | -21.6% |
| 6 | 57.35% | **56.40%** | 132.13 | 94.03 | -28.8% | 1.871 | 1.457 | -22.1% |
| 7 | 57.19% | **56.16%** | 275.80 | 249.82 | -9.4% | 1.803 | 1.428 | -20.8% |
| 8 | 57.16% | **56.13%** | 372.58 | 301.26 | -19.1% | 1.958 | 1.431 | -26.9% |
| 9 | 56.94% | **55.87%** | 543.00 | 402.72 | -25.8% | 1.835 | 1.443 | -21.4% |
| 10 | 56.91% | **55.85%** | 754.98 | 467.59 | -38.1% | 1.823 | 1.404 | -23.0% |

Per file (the twelve Silesia files, one block each): v4 is smaller than
v2 and v5 smaller than v3 on every file at every level 0-10. Totals,
v4 against v2: -4.02 -3.94 -3.76 -3.55 -3.39 -3.18 -3.05 -2.94 -2.82
-3.08 -3.13% (levels 0-10); v5 against v3: -4.17 -3.91 -3.66 -3.49
-3.37 -3.25 -3.12 -3.48 -3.53 -3.65 -3.69%.

Every cell is a win. The thinnest: silesia.tar compression, v4 level 6
-4.7% (instructions -5.4%), v5 -ec 6 -4.6% (4 more rounds; one of the
first two gave +1.7% with instructions -10.7%: the hash chain levels
scatter by up to 10% on the shared machine), v5 -ec 2 -5.2% (its
instructions +2.2%), v4 level 4 -7.9% with as many instructions as v2;
mixed.tar decoding at level 9 -4.8%. Wall clock (sylzbench, same block,
busy machine) agrees in sign where checked: silesia.tar level 1 v4 560
against v2 514 MB/s compress, 4545 against 3408 decode (after the
levels 0-1 merge).

Which v2 and v3: the columns above are this build's. Its v2 path is
master's (same instructions); its v3 encoder and decoder write and read
the same bytes as syc 0.6.0's but faster (compress -20% silesia.tar, -35%
mixed.tar at -ec 0, -7/-12% at -ec 2, about 0 at -ec 9; decode -7 to
-14%), so v5 is further ahead of 0.6.0's v3 than the tables say.

The tables are the x86-64 assembler's. The C paths (what arm64, i386 and
win32 run; SYLZ_C=1 on x86-64), after the review (the v4 levels 2-3 core
specialized per level with the match count inlined, 16-byte literal
copies as the assembler does): v4 against v2 compress, paired rounds on
CPU 17, median cycles silesia.tar -1.9 -2.4 -8.2 -6.1% at levels 0-3
(instructions +9.6 +10.2 +8.4 +2.2%), mixed.tar -8.4 -9.1 -11.4 -8.1%.
Levels 0-1 on silesia.tar are the thinnest: the previous offset tried at
each of the first 64 probes costs instructions the C loop does not win
back as the assembler's does. (Before: +0.2 -1.9 +6.7 +3.3%.) The C v2
levels 2-3 got the level's parameters in registers too (-2%
instructions). Decoding in C is faster for v4 at every level (-6 to
-25%).

Small blocks: totals of 4 KiB, 64 KiB and 1 MiB pieces of the Silesia
files are 1.4-2.4% smaller in v4/v5 at every level, but single pieces
can be bigger (up to +3% for a 64 KiB piece of mozilla at levels 0-1, +1%
for 1 MiB of samba at level 9; 1 MiB of x-ray at level 1 went out stored
where v2 saved 0.2%): an open chunk at levels 0-3 has no v2-layout
fallback, and a table update has to pay for itself.

How the branches were reconciled:

- **Decoder + table updates**: the decoder branch built a fast table per
  chunk from its whole table; with updates the fast table starts as
  SYLZ_TOKENS4's in each block and each replaced entry is rebuilt with
  it (FastEntry4). offs0 and short are set where the block state is.
- **Decoder + v5 literals decoded as they go**: one driver for every
  path (DecodeChunk4): the sequences before the block's first offset
  exactly (the counted loops want one), then the fast loop, an escape, a
  literal refill or the exact loop. The C core no longer finishes a
  chunk itself (it cannot refill literals): its exact loop is gone, the
  Pascal one has the same wide copies.
- **Levels 0-1 direct emission + updates**: the branch gave a chunk a
  whole table from its first 8192 sequences; now an update from them.
- **Levels 2-3**: the branch wrote every block as one chunk with the
  built-in table and rejected some 4-byte matches (two 5-byte rules),
  which made v4 up to 1.3% bigger than v2 on sao, osdb, x-ray, mr,
  webster and dickens. Now: the levels 0-1 scheme (open chunks with
  updates), no 5-byte rules, and the assembler records the prefix
  itself and calls PutTokens4 instead of returning to Pascal (4% fewer
  instructions than handing each sequence back). Every Silesia file is
  smaller than v2's, level 2 still 8% fewer cycles than v2.
- **Levels 4-8**: the branch counted pairs as recorded with master's
  PairOf4; that count is back with the updates' PairOf4 (count_split4 in
  C mirrors it), since without it FlushChunk4's pass over the records
  cost 2.2% of level 4. HC_ACCEL4 is one constant, 7 (with 6, x-ray was
  130-190 bytes bigger than v2 at levels 6-8).
- **v5 levels**: one level below v3 (the entropy branch, tuned on
  master's parsers) left whole files up to 6% bigger than v3 at -ec
  0..7 (dickens, mr, reymont, webster, sao, osdb, x-ray); now v3's
  levels, still faster with v4's parsers. -ec 10: the first parse with
  V5_OPT_STATS, the second with OPT4_LEVEL10 (mr was +0.02% with
  OPT_LEVEL9 twice).
- **New, not from a branch**: the block with no tokens for a block that
  would expand (x-ray at level 0 was 260 bytes bigger than v2's, which
  expands it too); DropTail4 counts a new offset's 2 bytes; sylzfuzz
  runs every damaged block through the three decoders, which must
  agree; a test vector of two token chunks with an update in the second.
- **Measured and not taken**: the built-in table retrained on the merged
  parsers (mixed corpus, levels 0-10): silesia.tar and mixed.tar within
  0.003%, 64 KiB pieces +0.01..+0.02% bigger at levels 0-6; kept. Open
  chunks: a prefix of 2048 / 4096 or chunks of 262144 token bytes cost
  0.05-0.15% for 2-5% fewer instructions. OPEN4_SCALE 4..32: the same
  bytes (the replacement test needs 2 counts more either way); 1: +0.01%.

The branches, in short (each measured on its own; the numbers above
replace theirs):

- **v4-ratio-tables**: table updates instead of whole 512-byte tables,
  the one-chunk header, the varint offset count, 2/4-byte chunk
  headers, v2's layout where smaller, DropTail4, FindSplit4 (any split
  with a code), OPT4_MISS at levels 9-10, the short repeat at levels
  2-3; v4 smaller than v2 on every Silesia file.
- **v4-decoder**: the counted loops (assembler, C, Pascal) reading the
  previous distance from the offset stream, TShort4 for distances under
  16, 128-byte escapes; v4 decoded 19-34% faster than v2 on silesia.tar
  (assembler), 7-17% on mixed. Review fix: the exact loop in wide steps
  (a block opening with 8 MB of one byte decoded 4.9x slower with C).
- **v4-v5-entropy**: v5's eight-stream Huffman chunks (BMI2+LZCNT and
  plain kernels, Pascal bulk loop), a faster v3 Huffman coder (same
  bytes), literals decoded chunk by chunk as the sequences reach them.
  Review fix: the BMI2 kernel also needs LZCNT.
- **v4-hc-opt-levels**: levels 4-8 with the previous offset one byte on
  and stepped literal runs (mixed corpus 33-45% fewer cycles), 9-10
  with the path's offset in the DP node, fewer tree insertions, level
  10's tree 128 deep.
- **v4-fast-compress**: levels 0-1 without the second pass (tokens as
  found after a prefix), the search on at a match's end, the assembler
  probe with the shift a constant; 8-15% faster than v2. Review fix: on
  32-bit targets a u32 length of 2^31 or more read as negative (kept:
  v3/v5 literal counts; the offset count is now checked unsigned).
- **v4-mid-levels**: levels 2-3 with tokens written at once and a
  shorter assembler probe (low 16 bits of pointers in the tables, one
  register for the 8 bytes at ip). Review fix: room checks count an
  extension byte per 255, not 256 (16 MiB of zeros wrote 244 bytes past
  cap at every level of v4/v5; sylzedge has the regression).

lz4 1.11 and zxc 1.0 (2026-11) were read for ideas: neither changes its
format (lz4: multithreading in the library; zxc: format v9 frozen, its
API and CLI).

## Commands for developing and reporting (2026-11-12)

syc b (benchmark in memory), s (self-test), r (report), i on .sylz
streams; --stats, --debug, --paths auto|c|pascal (SYC_PATHS), --color;
each command also by its word. New units: sycui (terminal, colours,
times, peak memory, what --debug and --stats collect), sycdev (b, s, r),
sycvectors (the RFC vectors, shared by tests/cryptotest and the
self-test), sycbuild (commit and date from build.sh's environment, the
unit compiled again on every build).

- The self-test runs each generated input at every level of v2 and v3
  through each path (x86-64: assembler, assembler without BMI2, C,
  Pascal; elsewhere C and Pascal) and wants the same block from all, 240
  damaged blocks per path (cut: refused; bits flipped or noise: refused
  or decoded inside the output, canaries after it), the vectors on the C
  and Pascal paths, and the commands on a 2.6 MiB file and a small tree
  in the temporary directory, plain and encrypted. 61 checks, 8 s here
  (x86-64), 5 s under wine, 27 s on arm64 under qemu; most of it is
  -ec 9/10 on the Pascal path.
- TThread.ProcessorCount is 1 on Linux with FPC 3.2.2: sysconf instead.
  FPC's units have no getrusage: libc's, ru_maxrss at the fifth long
  (kilobytes on Linux, bytes on macOS).
- What scripts read did not change: colours, rounded sizes and the
  progress bar only on a terminal (or --color always); summaries keep
  their bytes and add the time and the speed after them.
- crc32 got a run-time switch (CrcUseC) like the other C paths.

## The same blocks on 32-bit targets (2026-10-29)

zpaq-std's user asked for x86 and x64 to write the same bytes: on 32-bit
targets HashFast (levels 0-1) hashed 4 bytes and MidHashLong (levels 2-3,
and -ec 0-1) mixed two 4-byte words, where 64-bit ones hash 6 bytes; the
blocks were valid but different (their directory: 766 797 B on x86
against 641 172 B on x64 at level 1). Now every target hashes 6 bytes, in
Pascal and in C. x64: 110 compressions (both codecs, 11 levels, five
silesia files) identical to v0.4.2; win32: 80 blocks (levels 0-10, v2
and v3, five files) identical to x64's.

Cost on win32, first 100 MB of silesia.tar: under wine (CPU 21) level 0
322 -> 299 MB/s (-7%), 1 317 -> 299 (-6%), 2 208 -> 185 (-11%), 3 145 ->
131 (-10%); on Windows 10 (VM) the two builds overlap within the noise.
Level 1's output on that sample shrinks 41.62% -> 40.63%.

## Encryption, stage 6: reference, vectors, Windows (2026-10-25)

- tools/syc_ref.py decrypts with libsodium (PyNaCl: Argon2id,
  XChaCha20-Poly1305) and hashlib (keyed BLAKE2s), OpenSSL for Argon2id
  with lanes: an implementation of the encryption independent of syc's.
  It reads every file syc encrypted and refuses the wrong password, a
  moved block and a stream cut at a block boundary.
- tests/syc_vectors.py: enc-basic (64 MiB Argon2id), enc-visible,
  enc-versions (four versions), enc-blocks (-ec, several blocks),
  enc-three-blocks.sylz; refused: bad-enc-password, bad-enc-swap (two
  sealed blocks of a version swapped), bad-enc-cut.sylz. 23 vectors in
  all; tests/arctest.sh also round-trips both modes, a second version,
  the password's sources, and checks no name leaks.
- Wipe was a byte loop: 0.3 s for Argon2's 64 MiB; FillChar (a real
  call FPC keeps) brought the key derivation from 0.50 to 0.24 s.
- Windows 10 (x86-64, 32-bit): the 23 vectors; a password "clave ñ 日本"
  through -p, SYC_PASSWORD (read with GetEnvironmentVariableW: the ANSI
  one gave "?") and a password file written by Notepad (UTF-8 with a BOM,
  now dropped); the console prompt, typed into with SendKeys in the VM's
  desktop session and seen in a screenshot: no echo, asked twice; the
  Windows archives read on Linux by syc and by the reference reader.
- Cost (silesia, level 1, -t 4): a 0.73 -> 0.93 s, x 0.37 -> 0.63, t
  0.32 -> 0.48; mostly Argon2id's 0.24 s, once per command.

## Encryption, stage 5: encrypted archives (format 3) (2026-10-24)

- `syc a -p`: format 3, the key record after the header (data from byte
  224); blocks sealed on their threads (AAD "SYCB" vnum k rawLen packed),
  the index sealed (AAD "SYCI" vnum rawLen packed) unless
  `--visible-names`, the version's time moved into the index (the vhead
  says 0); fragment ids are BLAKE2s keyed with K_fragment, and the
  cutter's gear table comes from K_cdc. Appending needs the password and
  keeps the mode; -p on a plain archive, --visible-names on an existing
  one or without -p are usage errors.
- One reader for t and x: TArchive.LoadBlock (format 3: nonce and tag
  around the payload, CRC field 0); the pre hook opens each block on its
  thread.
- Checked: the tree back after x (and -u 1 after a second version); no
  name in the default mode's bytes; `l` without the password works with
  --visible-names only; each of 300 random byte flips (both modes)
  refused; two equal-size sealed blocks swapped inside a version, or one
  copied from version 2 into version 1: "does not authenticate"; none of
  the plain BLAKE2s ids of the data (fragments as format 2 would cut
  them, whole files) appears in a --visible-names archive.

## Encryption, stages 3-4: the password, encrypted streams (2026-10-24)

- `src/sycenc.pas`: the key record (made with a random data key wrapped
  by Argon2id's key; opened slot by slot, the structure checked before
  any Argon2id runs), the subkeys, SealData / OpenData, the password.
- Password, in order: -pPASSWORD / --password=, --password-file (first
  line), SYC_PASSWORD, the terminal without echo (/dev/tty with termios;
  CONIN$ with ReadConsoleW on Windows), twice when creating. Checked
  through a pseudo-terminal: no echo, the two entries compared, a
  password with spaces and "ñ" the same typed and inline.
- Streams version 5 (`c -p`): each block sealed on its thread after
  compression (TJob.post), opened before decompression on its thread
  (TJob.pre, new); no CRC-32 (TJob.noCrc); the end sealed with the number
  of blocks. Refused (exit 3): a wrong password, each of 60 random byte
  flips, a stream cut at a block boundary with the end record copied
  after it, two blocks swapped, a byte after the end. `--raw` with a
  password is a usage error.

## Encryption, stage 2: the primitives (2026-10-24)

Plan and format: wiki "syc encryption" (draft, approved by the user).
`src/syccrypto.pas` (Pascal reference): BLAKE2b, Argon2id v1.3,
ChaCha20, HChaCha20, Poly1305 (5 x 26-bit limbs), XChaCha20-Poly1305,
RandomBytes (getrandom / BCryptGenRandom), SameBytes (constant time),
Wipe; `src/blake2s.pas` gained the keyed mode (also in the C lanes: a
lane runs the padded key block first).

- Test vectors fetched from the RFCs' text (RFC 7693 A, RFC 8439 2.3.2,
  2.4.2, 2.5.2, 2.8.2, xchacha draft 2.2.1 and A.3.1, RFC 9106 5.3) and
  checked against hashlib, cryptography, PyNaCl and OpenSSL before use;
  tests/cryptotest passes all of them with the Pascal and the C paths,
  on the first try.
- tools/crypto_xcheck.py recomputes `cryptotest --dump N` (random
  inputs: BLAKE2b at every length, keyed BLAKE2s one at a time and in
  lanes, ChaCha20 at random counters, Poly1305, XChaCha20-Poly1305 both
  ways, Argon2id with p 1-4 through OpenSSL and p = 1 also through
  libsodium): no mismatch on x86-64, arm64 (qemu), win32 and win64
  (wine), C and Pascal paths.
- Speed (x86-64, CPU 20): XChaCha20-Poly1305 Pascal 84 MB/s, C 473 (four
  ChaCha20 blocks in vector lanes, Poly1305 with 64-bit products);
  Argon2id m=64 MiB t=3 Pascal 406 ms, C 204. win32 (wine): 148 MB/s and
  435 ms in C.

## One plugin file, two codecs (2026-10-24)

zpaq-std asked (for its 1.8.0) for sylz and sylzec in one file, like
pja.dll: `zpaqstd_codec_v1` returns sylz as before (zpaq-std 1.7 and
earlier load the file unchanged), `zpaqstd_codecs_v1(int i)` returns 0
sylz, 1 sylzec, then NULL. Names, library strings and bytes unchanged:
66 compressions (both codecs, 11 levels, 3 files) identical to v0.4.1's
two files. plugin/test_plugin.c gained `--codec N` (and checks that entry
0 is zpaqstd_codec_v1's and that the list ends). Under wine the x64
harness reports MXCSR's precision flag (0x20, a status bit) set by
loading, with v0.4.1's DLL too; on Windows 10 both DLLs pass.

## syc c / d / t --raw (2026-10-24)

One bare sylz block, what SylzCompressEx (the plugins' compress()) writes:
no header, size or CRC; input up to 512 MiB; `d`/`t` need `--size N`
(SylzDecompress decodes into exactly N bytes). The blocks are the same
bytes as the plugin vectors' (tests/sylzvectors) at all 11 levels, v2 and
v3, 10 cases each; tools/sylz_ref.py decodes them.

## Formats frozen: archive format 2, stream version 4 (2026-10-24)

- Before freezing, a codec byte: the archive's version head grows from 16
  to 20 bytes (codec:u8, 1 = sylz, and three reserved zero bytes), the
  stream's header from 6 to 7 (version 4, codec after it). Other codecs
  on the roadmap can then live in the same formats. Archive format 1 and
  stream versions 1-3 (syc 0.2.2-0.3.4) are still read; a format 1
  archive is appended to in format 1, so syc 0.3.4 keeps reading it.
  syc 0.3.4 refuses the new ones with "format 2 / version 4 not
  supported" instead of misreading them.
- The wiki pages say every range and check a reader needs (the header's
  fragment parameters, block and fragment sizes, path and target
  lengths, reference ranges, where blocks, index and commit must meet).
- `tools/syc_ref.py`: a reference reader in Python written from those
  pages (sylz blocks through tools/sylz_ref.py): lists, extracts, checks
  every CRC and fragment hash, finds the complete versions by structure
  first, as the page says.
- `tests/syc_vectors.py` writes test vectors with syc from trees it
  builds (mtimes, permissions, setuid, links, a dangling one, non-ASCII
  names, sizes around the limits, duplicates, four versions with a type
  change and a path coming back, -ec and stored blocks, several blocks, a
  tail after the last version, three damaged archives; six streams); the
  expected states come from the trees, not from syc. tests/arctest.sh
  writes them and checks them with the reference reader and `syc t`.

## Verifications left from the CLI stages (2026-10-24)

- **Owner, as root** (sudo, in a scratch directory): files, a directory
  and a symlink owned by other uids, a setuid file owned by root; `x` as
  root gives back every owner (the link's with lchown) and the setuid bit
  (chmod after chown); `--no-owner` as root leaves root; a user extracts
  them as their own, without an error.
- **Symlinks on Windows without the right** (Windows 10, developer mode
  off): run as a temporary standard user (medium integrity) through a
  scheduled task, its batch logon right granted with secedit and the
  original policy put back after; each link "cannot create the symlink",
  files and directories extracted, exit 1. (A process started with other
  credentials from the SSH session fails with 0xC0000142; the VM's own
  user has UAC off, so its tasks run elevated.) User, profile (after a
  restart), task and policy removed or restored.
- **Progress in a Windows console**: on by default there (stderr is a
  console), rewritten in place; seen in a screenshot of the VM (`vm shot`).
- `syc l -l` shows setuid, setgid and sticky as ls does (s/S, t/T).

## Archiver speed: a reader thread, BLAKE2s in four lanes (2026-10-24)

silesia (212 MB), level 1, CPUs 20-23, before -> after:

| | 1 thread | 2 | 4 |
|---|---|---|---|
| `a` | 1.63 -> 1.38 s | 1.16 -> 0.75 | 1.02 -> 0.70 |
| `t` | 0.81 -> 0.51 | | 0.31 -> 0.22 |
| `x` (tmpfs) | 0.90 -> 0.64 | | 0.46 -> 0.37 |

The archives are the same bytes as before.

- perf (`a -1 -t 4`, a copy built with -Xs-: Debian's fpc.cfg strips by
  default) showed the main thread at 38% of all samples, doing the
  cutting (13%), its share of the hashing, Move, the kernel's page
  clearing (a new 2 MB read buffer per file) and the reads.
- **Reader thread** (-t 2 and up): reads and cuts into three 8 MiB
  batches in turn while the main thread hashes (with the pool) and stores
  the one before. With -t 1 the same code runs in turn on one thread. One
  read buffer for every file.
- **Cutter in C**: 806 -> 1240 MB/s (the loop is the hash's dependency
  chain, a shift, an add and a load a byte). Same cuts as the Pascal one
  on all of silesia.tar (tests/sycdedup compares them at every cut).
- **BLAKE2s, four messages at a time** (sylzc_blake2s_many): lane k of
  each vector is a message of its own; a lane whose message ends takes
  the next one, the last one or two finish on the scalar code. GCC's
  vector extensions, so SSE2 on x86-64 and NEON on arm64 from one source.
  64 KiB messages: 372 -> 765 MB/s; the message loaded with vector loads
  and a 4x4 transpose 792. Compiled for SSSE3 (pshufb for the 8- and
  16-bit rotations) it was no faster. On 32-bit x86 the 16 state vectors
  do not fit its 8 registers: 196 MB/s against 310 one at a time (wine),
  so i386 hashes one at a time. `a` hashes groups of 8 fragments a task;
  `t`/`x` hash a block's fragments together on the thread that decoded it.
- What is left, by CPU share at -t 4: sylz level 1 itself (~30%),
  BLAKE2s, CRC-32 (8%), the cutter; and the kernel clearing the pages of
  the pipeline's 2N block buffers on first use.

## CLI stage 8: progress, help, Usage page (2026-10-24)

- TProgress (sycblocks): one line on stderr rewritten with CR at most 5
  times a second: percent, bytes, speed, time left (bytes and speed only
  when the total is unknown, as for stdin). On by default when stderr is
  a terminal and not -q; --progress / --no-progress. `a` counts the bytes
  read of the files to store, `x` the bytes written, `t` the bytes
  checked, `c` the bytes read, `d` the compressed bytes read.
- The help: one summary (syc h) and a page per command (syc h CMD);
  the wiki's Usage page has the rest.

## Archiver stage 7: symlinks on Windows (2026-10-24)

- Stored: a reparse point tagged as a symlink (its print name, read with
  FSCTL_GET_REPARSE_POINT; a relative target with "/" as on Unix), and
  whether it points to a directory (the directory attribute kept in its
  Windows attributes: Windows makes the two kinds differently).
  Junctions are skipped (not followed either); other reparse points
  (cloud placeholders, deduplicated files) are ordinary files and
  directories, for IsLink too.
- Made with CreateSymbolicLinkW, asking for an unprivileged link
  (developer mode, Windows 10 1703+) and without that flag where it is an
  invalid parameter; without the privilege it fails with a warning (exit
  1). A link from a Unix archive is a directory link if its target is a
  directory once everything else is extracted. Times are set on the link
  itself (FILE_FLAG_OPEN_REPARSE_POINT), attributes are not.
- Windows 10, x86-64 and 32-bit: file and directory symlinks stored and
  made again, Linux links (to a file, a directory, dangling) made on
  Windows and read through; the Windows archive's links made on Linux.
- With that the metadata of the plan is all there: times, Unix mode and
  owner (restored as root only), Windows
  attributes, symlinks, empty directories. Not stored: hard links (as
  separate files, deduplicated), extended attributes, ACLs, alternate
  streams, devices, sockets and FIFOs.

## Archiver stage 6: versions (2026-10-24)

- `syc a` on an existing archive appends a version with what changed
  since the last one: an entry whose metadata (type, size, mtime,
  attributes, owner, link target) matches is left out without reading
  the file; new fragments are deduplicated against every version (the
  table is filled from the indexes). Deletions: what was under one of the
  PATHs and is gone, unless excluded (-X), unreadable this time, or
  --no-delete. No change: no version written (exit 0).
- Like zpaq, a file changed without a new size or mtime is not seen.
- The append writes in place after the last good commit (cutting what an
  interrupted syc a left), flushes the data and index before the commit
  and the commit after it; a failure truncates back. tests/arctest.sh
  cuts the last version at 7 points (and a manual run at 27 more): `t`
  says 1, the next `a` cuts and appends, the archive checks clean.
- An archive cut down to its 8-byte header takes a first version.
- `l --all`: every entry of every version, by path then version.
- 338 MB tree (silesia + mixed), 4 threads: first `a` 2.69 s; again with
  nothing changed 0.02 s; one 51 MB file with a byte appended 0.39 s, 22.8
  kB written (the rest found in repeated fragments).
- Windows 10 (x86-64, 32-bit): versions, -u, deletions, the no-change run,
  the cut version recovered.

## Archiver stage 5: syc x (2026-10-24)

- **Order**: what happens to each entry (write, replace, skip) is decided
  first; then the blocks the written files need, in path order, are
  decoded ahead by the pipeline (each fragment's hash checked on the
  decoding thread) and the main thread writes. A block needed again later
  (dedup across files) is decoded again: memory stays at 2N blocks.
- **Safety**: stored paths have no `..` (checked when the index is read);
  no file is written through a symlink: a directory on the way that is a
  symlink skips the entry (exit 1), and the archive's own symlinks are
  made after every file. Files go to NAME.syc-partial and are renamed;
  a corrupt block stops with exit 3 and no partial file left.
- **Metadata**: Unix mode, mtime to the ns (libc utimensat, also on
  symlinks), owner when root (lchown); directories last, deepest first.
  Windows: times (directories too) and attributes (read-only, hidden,
  system, archive), the read-only one after the times. Symlinks are not
  made on Windows yet (warning, exit 1).
- Windows: ReplaceFile used MoveFileEx's ANSI version, so a Unicode name
  could not be renamed into place (in `x`, and in `c`/`d` too); now
  MoveFileExW.
- silesia (212 MB, tmpfs, CPUs 20-23): `x` 0.90 s with 1 thread, 0.46 s
  with 4; `d` of the tar's stream 0.35 / 0.31 s. The difference is the
  BLAKE2s check of every fragment, which `d` (CRC-32 only) does not do.
- tests/arctest.sh compares the extracted tree with the original
  (contents, types, permissions, mtime in ns, link targets) after `x`,
  `x -t 4` of an `-ec` archive, `x -` from stdin, and `x -f`; Windows 10
  checked by hand (x86-64 and 32-bit: contents, times, attributes,
  Unicode names, `-f` over read-only files).

## Archiver stage 4: syc a (one version), l, i, t (2026-10-24)

- **Reading** goes back from the last commit; an end that is not a commit
  falls back to a forward scan to the last whole version (warning, exit
  1). Every count in an index is bounded by the bytes left, a varint over
  the range is an error (a 2^63 count turned negative passed the first
  bound check), file sizes are checked against their fragments and the
  blocks must lead exactly to the index. tests/arctest.sh: 200 random
  byte flips all found by `t` (exit 3), `l`/`i` exit 0 or 3, 100
  truncations exit 3, junk after the commit exit 1.
- **stdin** (`l -`, `i -`, `t -`) goes through a temporary file: a
  forward pass cannot know where fragments are before the index.
- **Same archive whatever -t** (version time masked): fragments are hashed
  in parallel in 8 MiB batches, then deduplicated and packed in order.
- silesia (directory, 212 MB), CPUs 20-23: `a -1` 1.63 s with 1 thread,
  1.03 with 2, 0.97 with 4 (`c -1` on silesia.tar: 0.71 / 0.37); `t` 0.81
  / 0.43 / 0.31 s once each block's fragments are hashed by the thread that
  decoded it (0.73 with 4 threads when the main thread hashed). Size: the
  archive 94.55 MB against the tar's stream 94.50 MB at -1. What stays
  serial in `a`: reading and cutting (~0.25 s) and the batch's hashing
  wait; overlapping the next batch's cutting with this one's hashing, and
  SIMD BLAKE2s, are what is left.
- **Windows**: FPC 3.2's strings are in the ANSI code page, so a name
  like ñandú-日本.txt could not be opened. syc now sets the conversion,
  file-system and console code pages to UTF-8 and reads its command line
  with CommandLineToArgvW; checked on Windows 10 (x86-64 and 32-bit).
  Reparse points (symlinks, junctions) are skipped until stage 7.
- `sycblocks`: TJob.post (work done on the job's thread after its block,
  here the hash check) and TTaskPool (a parallel for).

## The archive's dedup pieces: BLAKE2s and the cutter (2026-10-24)

Format: wiki "syc archive format". Fragments cut by a gear hash, FastCDC
normalization (16 KiB / 64 KiB / 512 KiB), identity BLAKE2s-256.

- The cuts and hashes match `tools/syc_cdc_ref.py` (written from the
  spec, hashlib's blake2s) on empty, 1000 bytes, exactly the minimum,
  minimum + 1, 3 MB of zeros, x-ray, samba; x86_64, arm64 (qemu) and
  win32 (wine) dump the same fragments.
- silesia.tar: 2807 fragments, mean 73.7 KiB (normalization keeps it
  near the target; uniform random data 72.3). 100 bytes inserted at 1/3:
  99.97% of the bytes in fragments found again.
- First test data was an LCG's low byte, which repeats every 64 KiB: every
  fragment came out exactly 64 KiB and "100%" found again. The tests use
  xorshift32 now.
- Speed, silesia.tar, CPU 20: BLAKE2s in Pascal ~160 MB/s; in C with a
  loop over the sigma table 332; with the ten rounds unrolled (sigma's
  indices constant, so m stays in registers) 393. The cutter alone ~900
  MB/s; cutter + hash 279 MB/s. Hashing is the archiver's own cost per
  byte (level 1 compresses at ~450 MB/s): SIMD BLAKE2s (SSE2/SSSE3, 4
  lanes) or hashing on the worker threads are the next steps if `syc a`
  measures it as the bottleneck.

## Format v3 frozen, the sylzec plugin (2026-10-23)

Writing test vectors for zpaq-std showed v3 was hardly ever used on small
blocks: EncodeLiteralChunks got the v2 literal stream's size as its
limit and wanted room for each chunk's raw form inside it, so a block of
one chunk (under ~65536 literals) never became v3, and -ec -9/-10's
parse, priced for v3, was then emitted as v2 (worse than plain v2: dickens'
first 200 KB 92201 bytes against 88001). Now the chunks get the output's
room and v3 is kept when smaller: dickens 200 KB -ec 8 80862, -ec 10
78622 bytes; 2 MB slices and silesia.tar unchanged (their earlier chunks
left the room).

The sylzec plugin (plugin/sylzec_zpaqstd.pas; zs_codec.inc shared with
sylz's): name "sylzec", library "sylz format v3 (syc 0.2.14)", levels
0..10 (-ec's), default 1, decodes v2 and v3. tools/sylz_ref.py decodes
both formats from the wiki's description alone; it agrees with sylz on
all 220 vectors of tests/sylzvectors.pas (10 cases x 11 levels x 2
formats: empty, one byte, all equal, random, text, binary, multi-chunk
with a short last chunk, 11-bit codes, generated text, under 256
literals).

## Format v3: chunk mode 2 (2026-10-23)

A Huffman chunk's stream 4 ended where its last code did, so the next
chunk's place was only known after decoding this one: no decoding chunks
in parallel. Mode 2 stores all four stream sizes (+2 bytes per 64 KiB
chunk: +778 bytes on silesia.tar's 82 MB at -ec 0), and the chunk is
exactly its header plus them. Mode 1 is still read (v0.2.4-0.2.13
files); older decoders reject mode 2, and syc writes container version 3
for -ec files so v0.2.13 says "format version 3 not supported" instead
of "corrupt". The fuzzer also decodes each Huffman chunk converted back
to mode 1.

## syc -th: threads (2026-10-23)

`-th N` (now `-t N` / `--threads N`; default 1): blocks are compressed and decompressed N at a time;
the output is the same whatever N. A pipeline of 2N slots, slot k worked
on by thread k mod N, the main thread reading the next blocks into free
slots and writing finished ones in order.

First version: batches (read N blocks, run, write N). Decompression got
slower with threads (silesia.tar 0.43 s with 1, 0.71 s with 2): same
instructions and cycles, but 1.56 GHz against 2.75 (perf): each block
decodes in ~1.5 ms, so the workers ran in bursts and their cores never
left a low clock. The pipeline keeps them busy.

The CRC-32 ran byte by byte at a few hundred MB/s and was the CLI's real
limit: slicing by 8 (now in C, sylzc_crc32; FPC's slicing ran at ~1.2
GB/s, gcc's the same within noise here, the kernel's writes dominate
after it).

silesia.tar on CPUs 20-23, seconds (1 / 2 / 4 threads): compress level 1
0.68 / 0.46 / 0.39 (was 1.16 single-threaded with the old CRC), level 4
2.56 / 1.47 / 0.87, -ec -9 55.6 / - / 17.5; decompress 0.33 / 0.31 /
0.34 (was 0.79): bound by the main thread's writes (half the time in the
kernel) after the CRC fix.

## Format v3 levels (2026-10-23)

-ec levels 0..8 parse as v2's 2..10: v2's 0 and 1 leave 27-30% of the
output as literals, which Huffman-coded decode slower than level 2's
parse and compress worse (silesia.tar -ec on v2's 0 / 1 / 2: 40.11% 1655
MB/s, 39.21% 1795, 38.80% 2209).

-ec 9 and 10 are new: the optimal parser with each literal priced by its
Huffman code instead of a byte. A first parse (v2 prices) counts the
literals per 256 KiB region; their code lengths (as HufEncodeChunk would
build them; 8 bits where the chunk would stay raw) plus a 1-bit penalty
price the parse that is emitted. Prices are now in bits (OPT_SCALE 8;
v2 output unchanged, checked on every path). silesia.tar / mixed / zpaq-
std's sample, against -ec 8:

| | silesia | mixed | sample | compress (silesia) | decode only (silesia) |
|---|---|---|---|---|---|
| -ec 8 | 33.98% | 57.15% | 16.82% | 6.5 MB/s | 2311 MB/s |
| -ec 9 (level 9's tree) | 33.61% | 56.94% | 16.81% | 3.8 MB/s | 2196 MB/s |
| -ec 10 (level 10's tree) | 33.60% | 56.91% | 16.69% | 3.3 MB/s | 2204 MB/s |

Tried: no penalty 33.70% (and slower decode: more literals); 2 bits
33.71%, decode back at level 8's; 64 KiB regions 33.72%; a third parse
priced from the second's literals 33.58% (+50% time); accumulating both
parses' counts 33.70%. The 1-bit penalty helps the ratio too: the first
parse's lengths miss each chunk's table and the shift in statistics the
cheaper literals cause.

## C (2026-10-23)

New rule from the user: the project is Free Pascal, C and embedded
assembler, C never the main language; C goes where FPC's code falls
short. First use: the optimal parser's DP (sylzc_opt_dp in src/sylzc.c),
FPC's version spilled its many live values to the stack. The window now
runs in three passes (candidates from the tree; the DP over them, in C
or Pascal; the path), same output byte for byte on silesia, the mixed
corpus and zpaq-std's sample. The DP went from ~39% of level 9's cycles
to 25% (~1.6x), but the separate candidate pass costs ~5%: total cycles
-5% (level 9) and -3% (level 10). What is left is the tree (64%,
assembler, memory bound).

The decoder in C (sylzc_decode: DecodePas's fast loop and margins, and
DecodeSafe), the fast path where there is no assembler (32-bit Windows,
arm64). x86_64, silesia.tar decode, level 1 / 8 / 10: assembler 3372 /
3433 / 3693 MB/s, C 2900-3060 / 2770-2950 / 3020-3270, Pascal 2456 /
2419 / 2650. First C version 2852 / 2683 / 2857: the token table came as
a 7th argument, on the stack, read for every sequence, and the literal
limit spilled; limits computed once as integers (no pointer before a
buffer's start, undefined in C) and the table in a local fixed both.
Windows 7 32-bit (VM), decode, Pascal -> C: dickens level 1 501 -> 853
MB/s, level 10 794 -> 1338; mozilla level 1 925 -> 1507, level 10 1120 ->
1892 (+63-70%).

Levels 0-1's compressor in C (sylzc_compress_fast, with emit_sequence
for the next ones): CompressFastCore with positions as offsets (fwd can
run past the input; a pointer there is undefined in C). Same bytes as
the assembler and Pascal. x86_64, compress MB/s, silesia level 0 / 1:
assembler 486 / 452, C 420 / 403, Pascal 304 / 302; mixed: 688 / 648, 605
/ 564, 440 / 408.

Levels 2-3 (sylzc_compress_mid), the hash-chain search of 4-8
(sylzc_hc_search) and the binary tree of 9-10 (sylzc_bt_insert) in C:
same bytes as assembler and Pascal on silesia and zpaq-std's sample.
x86_64 compress MB/s (asm / C / Pascal), silesia: level 2 274 / 253 /
179, 3 204 / 184 / 141, 4 85 / 73 / 61, 6 48 / 44 / 37, 8 24 / 22 / 20, 9
8.2 / 6.5 / 6.0, 10 6.7 / 5.6 / 5.0.

Windows 7 32-bit (VM), mozilla, compress Pascal -> C: level 0 186 -> 258
MB/s, 1 171 -> 291, 2 147 -> 157, 3 107 -> 131, 4 43 -> 58, 6 26 -> 36, 8
11.0 -> 18.5, 9 5.9 -> 6.7; decode 830-1130 -> 1130-1680 MB/s. Same
output. Every level of 32-bit Windows and arm64 now runs C where x86_64
runs assembler.

32-bit x86 and SSE2 (Pentium 4 / Athlon 64 and later): -msse2 for all
of sylzc.c made decode +10-15% but compression ~10% slower at levels 3
and 8 (gcc moved the 64-bit compares of count_match into xmm registers).
SSE2 for the decoder only (__attribute__((target("sse2")))): Windows 7
32-bit, mozilla, decode 1383-1692 -> 1726-2107 MB/s (+22-27%),
compression unchanged.

x86_64, where the parse around the assembler searches stayed Pascal:
levels 4-8's lz4hc parse in C (sylzc_compress_hc), calling the chain
search through a pointer (HcSearchX64 follows the C calling convention,
SysV and Win64; sylzc_hc_search elsewhere); and levels 9-10's candidate
pass (sylzc_opt_cands, BtFindAll included) the same way over
BtInsertX64. Same bytes. Cycles, silesia.tar: level 4 -13% (1.15x), 6
-7%, 8 -5%, 9 -2.4%, 10 -1.4%.

zpaq-std asked for one 32-bit DLL that runs on any x86: the decoder is
now compiled twice in the same object (decode_core inlined into a
target("sse2") function and a plain one) and sylzc_decode picks one with
cpuid (leaf 1, edx bit 26; <cpuid.h> is header-only, fine freestanding)
on its first call. Windows 7 32-bit, mozilla decode, -DSYLZC_NO_SSE2
build vs the automatic one: 1302-1834 vs 1661-2299 MB/s (it picks SSE2
there). Same bytes.

Build: build-c.sh compiles sylzc.c with the target's compiler (gcc,
x86_64/i686-w64-mingw32-gcc, aarch64-linux-gnu-gcc; -fPIC with -Cg),
freestanding (no libc, no builtins, no loop-to-memset, no stack
protector, no unwind tables), into the object path fpc gets with -Fo;
sylz.pas links it with {$L sylzc.o}. On win32 FPC adds C's leading
underscore itself. -dSYLZ_PUREPASCAL builds without C.

## Levels 9-10: a binary-tree match finder (2026-10-23)

After v0.2.8, level 8 (lz4hc's parse, 64 attempts) made 36.38%, as much
as level 9 (optimal parser, 64 hash-chain attempts: 36.37%) at 4.6x its
speed. Sweeping the optimal parser (silesia.tar):

- penalties: none 36.36% (decode -4%), half-byte (as is) 36.37%, 1-byte
  36.43%, 2-byte 37.62%: they cost almost nothing up to 1 byte, then a lot;
- chain attempts: 256 36.12% at 2.2 MB/s, 1024 36.05% at 1.0 MB/s. The
  ratio was limited by the candidates, and a deeper chain is slow;
- perf: 73% of the time in the chain search (every position, 64 attempts).

A binary tree (LZMA's bt4 without its 2- and 3-byte hashes; positions in
a 64 KiB cyclic son array, roots per 4-byte hash; 768 KiB) finds nearly
every useful candidate at a fixed cost per position:

| finder | silesia | compress |
|---|---|---|
| chain, 64 attempts (old level 9) | 36.37% | 4.7 MB/s |
| chain, 1024 attempts | 36.05% | 1.0 MB/s |
| tree, depth 16 (**level 9**) | 36.17% | 5.4-5.7 MB/s |
| tree, depth 32 | 36.09% | 5.1 MB/s |
| tree, depth 128, matches to 1024, sufficient 512 (**level 10**) | 36.04% | 4.4-4.8 MB/s |
| tree, depth 512, to 2048, subLen 128, lighter penalties | 36.02% | 3.6 MB/s |

Mixed corpus: level 9 60.63 -> 60.61%, level 10 60.49 -> 60.41%; compress
7.3 -> 8.3 and 3.7 -> 5.7 MB/s; decode unchanged or slightly faster.
Speed barely follows the depth (16: 5.7, 8: 7.8 MB/s for 36.85%): the
tree insert (63%, Pascal) and the DP (33%) at every position dominate.
Skipping inside long matches (skipLen 32-64) cost 0.03-0.2 points for
little speed.

Then, same output (checked byte for byte on both corpora): the tree in
x86-64 assembler (BtInsertX64), the DP's prices as integers in quarter
bytes (the penalties are multiples of a quarter, so the sums are exact as
they were in Single; each window starts at cost 0 and literals are priced
by their step, so no overflow on 512 MiB blocks), and match prices from a
table per pending run (the inner loop was MatchCost with an ExactCode
lookup for each of up to 36 lengths per candidate). Cycles, silesia.tar
(compress + one decode): level 9 118.5 G -> 90.9 G (1.30x), level 10
146.5 G -> 106.7 G (1.37x). Integer prices alone: DP -4.5%.

zpaq-std's mixed sample (16 MB: binaries, a 2 MB run, random data, small
files; /mnt/IA_LAB/compartido/syc-n9-mezcla) showed v0.2.9's level 9
worse than v0.2.8's (18.56 vs 18.12%) and than level 8 (17.71%), and
slower. Two causes:

- the tree compares at most btMaxLen bytes (256 at level 9), so a long
  run came out as 256-byte matches, a sequence each. A match that reaches
  btMaxLen is now extended as far as the bytes go (CountMatch, outside
  the tree). That alone also helps silesia (level 9 36.17 -> 36.11%) and
  the mixed corpus (60.61 -> 60.52%);
- depth 16 is too shallow on very redundant data (many similar suffixes):
  the sample's 1.bin (text) and 20.bin. Depth (silesia / mixed / sample,
  silesia speed): 16 36.11/60.52/17.93% 7.5 MB/s; 32 36.04/60.42/17.73%
  7.4; 48 36.03/60.41/17.72% 7.1; 64 36.03/60.40/17.70% 6.9. Level 10 at
  depth 256: 36.03/60.39/17.59%, 5.9 MB/s.

Level 9 now uses depth 32, level 10 depth 256. Not the cause: the window
edges (32 KiB windows: same size), the penalties (none: -0.03%), the
`sufficient` cut (without it: +7%).

## Levels 4-8: lz4hc's parse (2026-10-22)

At the same attempts, lz4hc -3 (4 attempts) made 38.38% where sylz's
lazy level 4 (4 attempts) made 39.35%: the difference was the parse.
lz4hc's (LZ4HC_compress_hashChain) searches at the end of each match for
a "wider" one that may start inside it and extend backwards, and trims
overlapping matches so each pays for itself. Ported as is (silesia.tar,
Pascal, same attempts; the machine was loaded, speeds +-10%):

| attempts | lazy (old) | lz4hc's parse |
|---|---|---|
| 4 | 39.35% 61 MB/s | 37.74% 55 MB/s |
| 8 | 38.35% 53 | 37.11% 46 |
| 16 | 37.65% 45 | 36.72% 39 |
| 64 | 36.89% 31 | 36.38% 26 |
| 256 | 36.60% 21 | 36.28% 19 |

With 1, 2, 3 attempts: 40.14% at 66 MB/s, 38.69% at 60, 38.09% at 55.
Speed hardly follows the attempts below 8: inserting every position
dominates (perf: the head-table load in HcInsertUpTo the hottest
instruction). Heads now keep 16-bit positions (FastDist), 2^16 of them,
128 KiB instead of 512: same speed and ratio (the opt levels moved by a
few bytes), a quarter of the memory.

New ladder (attempts 2, 4, 8, 16, 64): silesia 38.80 / 37.78 / 37.13 /
36.73 / 36.38%, mixed 61.55 / 61.10 / 60.83 / 60.68 / 60.55%. Level 8
now matches level 9's ratio (36.37%, mixed 60.63%) at ~4x its speed;
level 9 keeps a ~9% faster decode.

x86-64 assembler (HcSearchX64): the insertion loop and the chain walk
with forward and backward extension, one routine for both searches of
the parse (a plain one at pos, lowLimit = pos, and the "wider" one); the
parse itself stays in Pascal (~12% of the time). Same bytes as the
Pascal. Cycles, silesia.tar (compress + one decode): level 4 12.8 G ->
9.6 G (1.33x), level 6 19.8 -> 16.6 G (1.18x), level 8 36.3 -> 31.2 G
(1.16x). What remains is memory latency: the hottest instructions wait on
the candidate's bytes and on its chain link. Loading the link first, so
the two loads overlap: no gain (+0.6 to +6% cycles), dropped.

tests/sylzedge.pas (the exhaustive size x level x format x capacity
test of the 2026-10-19 review) is now in the repository.

## Bug review, 2026-10-19

A review of the changes since v0.2.4 (and a longer fuzz: 20000 cases with
32 files copied from the format-sample corpus, arm64 under qemu, and an
exhaustive edge test: sizes 0..300 x every level x v2/v3 x every output
capacity, 5.7 M cases, canaries past cap) found:

- **sylzhuf, since v0.2.4 (format v3 decoder): a one-byte heap write past
  the output.** A Huffman chunk declaring 5 symbols splits into runs of
  q = 2: 2, 2, 2 and -1, and stream 2 wrote dst[4..5], one past the end. The
  encoder only Huffman-codes chunks of >= 256 symbols, so only a crafted
  block reached it (litCount 5, or 65536k + 5). Fix: mode 1 needs
  n >= HUF_MIN_SYMBOLS (256); the fuzzer now also decodes single Huffman
  chunks with wrong declared sizes (it faults on the old code).
- **zpaq-std plugin: read format v3 too.** SylzDecompress reads v2 and v3,
  and the plugin passed blocks straight to it, so a crafted zpaq archive
  could reach the v3 decoder (and the bug above) through `-ma:sylz`.
  The plugin now refuses blocks with bit 31 set; the harness builds a
  valid v3 block and checks it is refused.
- **syc CLI: a failed decompression left a partial OUTPUT**, and had
  already truncated an existing file of that name. Now OUTPUT is written
  as OUTPUT.syc-partial and moved over OUTPUT in one step (rename on
  Unix, MoveFileEx with REPLACE_EXISTING on Windows) when complete;
  errors delete the partial file; OUTPUT = INPUT is refused.

The assembler compressors (levels 0-1 and 2-3) and the Huffman bulk loops
were checked against their Pascal versions branch by branch: no defect.

## Levels 2-3: two hash tables (2026-10-18)

The old level 2 (single hash, 2^16 entries) made 44.19% against level
1's 44.55%, at about the same speed; level 3 (hash chains, 2 attempts,
lazy) 40.75% at 70 MB/s, 7x slower. lz4hc -1/-2 ("LZ4MID": two hash
tables, greedy) made 42.05% at 211 MB/s, lizard -12 40.68% at 109.

Hash chains insert and search every position; perf put most of their
time on the head-table loads (two hot spots of 11% each, right after
them). Smaller tables, 16-bit heads, a 5-byte hash, a capped lazy step or
a single attempt moved them only to 60-77 MB/s (1 attempt: 41.37% at 77).

The two-table parser (Pascal; silesia.tar / mixed, one session):

| variant | silesia | compress | decompress | mixed | compress |
|---|---|---|---|---|---|
| greedy, no look at the next byte | 42.23% | 203 MB/s | 2990 MB/s | 64.02% | 191 MB/s |
| greedy + next byte's long candidate when len < 8 (**level 2**) | 40.89% | 187 MB/s | 3351 MB/s | 63.29% | 200 MB/s |
| greedy + that look for every len < 32 | 40.65% | 182 MB/s | 3121 MB/s | 63.19% | 200 MB/s |
| lazy, 2^15 tables | 40.29% | 167 MB/s | 3118 MB/s | 63.00% | 188 MB/s |
| lazy, 2^16 tables (**level 3**) | 39.99% | 139 MB/s | 3373 MB/s | 62.89% | 158 MB/s |
| old level 3 (hash chains) | 40.75% | 71 MB/s | 3027 MB/s | 62.60% | 53 MB/s |

x86-64 assembler (CompressMidX64, one routine for both levels, same
bytes as the Pascal; same session as lz4hc/lizard runs of the day):

| | silesia | compress | decompress | mixed | compress |
|---|---|---|---|---|---|
| sylz 1 | 44.55% | 473 MB/s | 3271 MB/s | 65.59% | 634 MB/s |
| **sylz 2** | 40.89% | **255 MB/s** | 3078 MB/s | 63.29% | 257 MB/s |
| **sylz 3** | 39.99% | **193 MB/s** | 3045 MB/s | 62.89% | 203 MB/s |
| sylz 4 (hash chains) | 39.35% | 63 MB/s | 3077 MB/s | 61.94% | 51 MB/s |
| lz4hc 1.10.0 -2 | 42.05% | 215 MB/s | 2833 MB/s | | |
| lizard 2.1 -12 | 40.68% | 109 MB/s | 2742 MB/s | | |

Pascal -> assembler: +35-45%. Level 2 at IPC 1.31 (memory bound: the
table loads and the candidate reads).

Found on the way (experiment harness, Int32 tables): 16-bit position
tables +35-40% compression speed, same output otherwise; 6-byte long hash
better than 8 (41.37 vs 41.69%); a 5-byte short hash decodes faster
(fewer short matches) but loses 0.4 points; inserting every position of
a match, or every 2nd-4th into the long table, cost 10-30% speed for
0.1-0.3 points; probe step shift 9 against 8, 10, 12: within noise.

## sylz format v3 (experimental, 2026-10-18)

v2 plus optionally Huffman-coded literals. Bit 31 of the block's first
u32 flags it (a v2 decoder rejects it as an impossible control length;
a v2 block is a valid v3 block). Literals go in chunks of 65536, each
raw or canonical Huffman (codes up to 11 bits, 128-byte nibble-packed
length table, four interleaved LSB-first streams), only when it saves at
least 4% of the chunk. Decoding is two-pass: chunks into a literal
buffer (kept in a TSylzDCtx), then the unchanged LZ decoder.

Why: order-0 entropy per 64 KiB chunk on silesia.tar promised literals
-13 to -21%, and -16% overall at level 12 with tokens and offsets too;
one histogram for the whole 212 MB promised only -4 to -9% (the tar mixes
data types). Measured Huffman sizes landed within 0.5% of the estimate.

Huffman decoder: per-symbol 8-byte big-endian loads with bounds checks
ran at 280-330 MB/s; FPC's SwapEndian is a call, so LSB-first streams
(no byte swap); branch-free refills (Giesen) in Pascal 380 MB/s, held
back by register pressure; x86-64 assembler with the bit buffers and
counts in registers and the read pointers on the stack: 800-830 MB/s
(~10 instructions per symbol). Reusing the literal buffer instead of a
GetMem per block: silesia -11 decode 1793 -> 2020 MB/s, mixed 1116 ->
1457.

Minimum gain per chunk: 0% / 4% / 8% gave mixed -11 decode 1035 / 1166 /
1297 MB/s at 57.26 / 57.37 / 57.80%; 4% kept.

Same session as zstd (load ~6):

| | silesia | decompress | mixed | decompress |
|---|---|---|---|---|
| zstd -1 | 34.53% | 1035 MB/s | 56.14% | 1080 MB/s |
| zstd -2 | 32.70% | 757 MB/s | 54.88% | 995 MB/s |
| zxc -7 | 33.09% | 1866 MB/s | 57.34% | 1725 MB/s |
| sylz -e -10 | 34.82% | 2062 MB/s | 57.60% | 1397 MB/s |
| sylz -e -11 | 34.29% | 2032 MB/s | 57.37% | 1441 MB/s |
| sylz -e -12 | 34.06% | 2080 MB/s | 57.26% | 1442 MB/s |

### Where v3's decode time goes (2026-10-18, v0.2.5 levels, CPU 20)

Decode only (sylzbench with SYLZ_LOAD), silesia.tar: v2 -10 3318 MB/s,
v3 -10 2446. The parse is the same (ctrl 42.3 MB, 34.3 M literals);
Huffman saves 12.7% of the literals, 2 points of ratio. perf on v3 -10:
LZ decoder 61% (as fast as in v2), Huffman bulk loop 25%, table builds
2%. The Huffman loop runs at IPC 2.35, 2.29 uops per cycle: **latency
bound**, not uop bound. Each stream's chain (shift, mask, table load,
length, add) is ~9-10 cycles per symbol; four streams give ~2.4 cycles
per literal, ~1.4-1.6 GB/s of literals here, about what huff0's
single-symbol decoder does on this generation.

Literals as a share of the output: 30% at -0, 27% at -1, 15-16% at -8 to
-10. At -1 Huffman saves 20% of them, at -10 13%.

Minimum gain per chunk (decode only, silesia / mixed):

| gain | -1 | decode | -8 | decode | mixed -1 | decode | mixed -8 | decode |
|---|---|---|---|---|---|---|---|---|
| 4% | 39.21% | 1686 | 34.82% | 2216 | 60.03% | 1264 | 57.60% | 1481 |
| 8% | 39.30% | 1749 | 35.01% | 2378 | 60.39% | 1414 | 58.07% | 1751 |
| 12% | 39.34% | 1765 | 35.25% | 2532 | 61.18% | 1585 | 58.73% | 1994 |
| 16% | 40.48% | 2055 | 35.46% | 2631 | 62.71% | 1917 | 59.62% | 2263 |
| 20% | 41.08% | 2205 | 35.74% | 2757 | 63.82% | 2148 | 60.01% | 2385 |
| 25% | 41.35% | 2263 | 35.83% | 2774 | 64.71% | 2349 | 60.52% | 2536 |
| v2 | 44.55% | 3295 | 36.60% | ~3300 | 65.59% | 3523 | 60.73% | 3416 |

No knee: decode speed and ratio trade almost linearly.

New bulk loop (kept): each stream keeps the 8 bytes at p in a register
and a count of the bits taken; a symbol is a lookup at buf >> count, a
reload moves p by count >> 3 bytes, five symbols per reload (7 + 5 * 11
= 62 bits). With BMI2's shrx (bytes in a `db`, FPC 3.2 lacks BMI2;
cpuid picks it at startup) +3-5% over the old loop; with shr cl the
same as the old one. Fewer uops, but the chain is unchanged, so little
gain. Eight streams would shorten the chain per literal but need 16
registers (8 buffers, 8 counts) or the buffers in memory; estimated at
best ~2.2 cycles per literal against 2.4.

Two symbols per lookup: the literals average ~7 bits (13% saved at
-10), so two rarely fit in an 11-bit index.

## sylz format v2

Same block layout as v1; the token becomes an index into SYLZ_TOKENS:
210 exact (literals, match) pairs, literals <= 15 and match <= 32, then
46 escapes (literals exact + match extended, literals extended + match
exact, both extended). Full description at the top of `src/sylz.pas`.

Why: perf showed 65% of the decoder's branch misses on the "field
extended" branches, and 15.5% of level-1 sequences on silesia.tar needed
an extension with the 3/5 split. A branch-free extension made things
worse (see the profile below), so the fix had to be fewer extensions.
`bench/sylzstats` showed the joint (literals, match) distribution is
concentrated: the top 210 pairs inside the fixed-copy region cover
87.9-91.8% of sequences against 79.0-87.7% for the 3/5 split, measured on
silesia.tar and on mixed.tar (141 MB: 60 random samples each of text,
document, executable, font, other, poly, image and audio from the shared
corpus, 20 KB-3 MB), levels 1 and 9, each input weighted equally
(`bench/sylztable`, which prints the table). Larger fixed-copy regions
(literals up to 31, match up to 64) stay within a point and need wider
copies, so 15/32 it is.

| | v1 | v2 |
|---|---|---|
| silesia -1 ratio | 44.62% | 44.18% |
| silesia -9 ratio | 36.88% | 36.60% |
| mixed -1 ratio | 65.30% | 64.96% |
| mixed -9 ratio | 61.01% | 60.73% |
| silesia -1 decode | 3000 MB/s | 3150 MB/s |
| silesia -9 decode | 3209 MB/s | 3254 MB/s |
| mixed -1 decode | 3143 MB/s | 3411 MB/s |
| mixed -9 decode | 3196 MB/s | 3380 MB/s |

perf, per decode of silesia.tar -1: 256.7 M -> 238.5 M cycles, 599 M ->
504 M instructions, 3.28 M -> 2.49 M branch misses. At -9 cycles barely
move (236.9 -> 235.8 M): fewer misses, paid back by the table load.

The syc container's format version went to 1 with this change.

## sylz format v1 (superseded by v2)

`ctrlLen:u32le, control[ctrlLen], literals[...]`. Control entries are a
token (3 bits literal length, 5 bits match length - 4; all-ones = extended)
and a 16-bit `distance - 1`, then 255-run extensions if any. Literals are a
separate stream; what is left after the last sequence is the block's tail.
Full description at the top of `src/sylz.pas`.

Why: the next token is always 3 bytes on, whatever the literal length, so
the decoder's next loads don't wait on the current sequence (the idea
misa77's light format is built on). The bit split comes from measured
distributions on silesia.tar with the v0 parser: 0..6 literals cover
92.8-94.5% of sequences, matches of 4..34 bytes 94.9-97.3% (4..18, LZ4's
nibble, only 86.5-92.6%). Offsets under 16 are 1.6-2.3% of matches, so they
stay allowed behind a rarely taken branch. Repeat offsets are 2.6-4.6%:
with a fixed-size control entry they would save nothing, left for a later
format.

v0 (LZ4 block layout, kept in git history before 2026-10-17 22:00) was the
calibration step: `LZ4_decompress_safe` decoded its streams, and on them
the Pascal decoder ran at 72-76% of the C one.

## FPC codegen findings

All on FPC 3.2.2 x86_64, checked with `fpc -O3 -al` (count `(%rsp)`
references in the routine).

- `UInt32 * UInt32` is evaluated in 64 bits on x86_64: truncate with
  `UInt32(...)` before shifting a multiplicative hash.
- Register allocation decides the speed, and FPC gives a variable one
  location for the whole routine (no live-range splitting), so the
  routine's total variable count is what matters, inlined callees'
  locals included.
- A routine that makes any call keeps its variables only in the 5
  callee-saved registers (rbx, r12-r15). One `Move` in a hot loop is
  enough to push the rest to the stack.
- Passing a local by `var`, even to an `inline` function, pins it to the
  stack.
- Records larger than a register always live in memory. That is a tool:
  put values used only in comparisons (loop limits) in a record and the
  registers go to the pointers on the critical path.
- try/finally and managed locals (dynamic arrays) add an fpc_setjmp
  exception frame; the compressor loop kept nearly every local on the
  stack with one. Allocate in a wrapper, run the loop on raw pointers.
- The goto version of the fast compressor kept more locals on the stack
  (127 vs 104 references) and ran at 226 vs 273 MB/s.
- -O4, -OoUSERBP and -OoREGVAR made no difference to these loops.

## x86_64 assembler

`src/sylz.pas` has two assembler routines, used on x86_64 unless built
with `-dSYLZ_PUREPASCAL`; `SylzUseAsm := False` (or `SYLZ_NOASM=1` for the
bench) switches to the Pascal paths at run time.

- `DecodeFastX64`: the decoder's fast loop. Same results as the Pascal
  one; adds a counted mode: past the first 64 KiB of output no offset can
  be out of range, and k = min(ctrl room / 4, literal room / 8, output
  room / 64) common sequences fit the margins, so the loop only counts
  down k.
- `CompressFastX64`: level 1, same algorithm as `CompressFastCore` and the
  same output byte for byte. Used only when `cap >= SylzBound(n)`, which
  guarantees every sequence fits.

Both handle SysV (Linux) and Microsoft x64 (Win64: argument in rcx, rsi
and rdi callee-saved). Tested: the fuzzer alternates the paths and checks
the two compressors agree byte for byte; silesia.tar level 1 is identical
from both; Win64 build on the win10 VM roundtrips Silesia files with
both paths and gives the same sizes.

## Measurements

silesia.tar (211,957,760 bytes), one block, single thread pinned with
`taskset`, Xeon E5-2697A v4 (Broadwell, 2.6 GHz). Shared machine: runs
vary by up to ~10%.

2026-10-17 22:00, first levels, lzbench 2.4.1 (GCC 14.2):

| codec | compress | decompress | ratio |
|---|---|---|---|
| lz4 1.10.0 | 515 MB/s | 3105 MB/s | 47.59 |
| lz4 --fast -4 | 613 MB/s | 3169 MB/s | 51.45 |
| misa77 --1 | 260 MB/s | 3746 MB/s | 46.74 |
| misa77 -0 | 157 MB/s | 3907 MB/s | 44.60 |
| misa77 -1 | 50.4 MB/s | 4101 MB/s | 42.64 |
| lizard -10 | 433 MB/s | 2965 MB/s | 48.78 |
| zstd -1 | 345 MB/s | 1135 MB/s | 34.53 |
| zstd --fast=1 | 397 MB/s | 1405 MB/s | 41.01 |
| **sylz v1 -1** | 269 MB/s | 2347 MB/s | 44.69 |
| **sylz v1 -2** | 78 MB/s | 2257 MB/s | 41.05 |
| **sylz v1 -9** | 22.6 MB/s | 2493 MB/s | 36.88 |

2026-10-17 22:30, x86_64 assembler (same machine and core):

| codec | compress | decompress | ratio |
|---|---|---|---|
| **sylz -1, asm** | 402 MB/s | 2930 MB/s | 44.62 |
| sylz -1, Pascal | 262 MB/s | 2303 MB/s | 44.62 |
| **sylz -9, asm decoder** | 22.5 MB/s | 3150 MB/s | 36.88 |
| sylz -9, Pascal | 22.5 MB/s | 2456 MB/s | 36.88 |

Decoder asm steps: plain port +25% (2950 / 3100 MB/s at -1 / -9), counted
mode +2-3% more. At ~15 cycles per sequence for ~25 instructions, the
rest is stalls (memory, mispredicted extension and long-match branches);
`perf` is not available to tell which (perf_event_paranoid = 3).

### Decoder profile (perf, 2026-10-17 23:00)

`perf stat` on 20 decodes of silesia.tar minus a 0-iteration run (file
loading), asm decoder:

| | level 1 | level 9 |
|---|---|---|
| cycles per sequence | 17.4 | 16.0 |
| instructions per sequence | 40.8 | 39.0 |
| IPC | 2.34 | 2.44 |
| branch misses per sequence | 0.22 | 0.16 |
| L1 load misses per sequence | 0.57 | 0.73 |

Mispredictions at ~16 cycles each are about 20% of the time.
`perf record -e branch-misses:pp` (PEBS, exact branch) on level 1:

| branch | share of misses |
|---|---|
| literal field extended (`jae @ext` + its compare) | 49% |
| match field extended (`je @ext` + its compare) | 16% |
| long-literal copy loop exit | 12% |
| long-match copy loop exit | 9% |
| offset < 16 | 8% |
| match > 32 | 2% |

Tried and dropped:

- Branch-free one-byte extensions (cmov): 2400 vs 2930 MB/s. The next
  token's address then depends on this sequence's loaded bytes, a serial
  chain of loads; with the branch, the CPU predicts ctrl + 3 and runs
  ahead. The extension misses are a format problem, not a code one.
- Copying 48 match bytes unconditionally to drop the "match > 32" branch:
  4% more cycles, and that branch was only 2% of the misses.

2026-10-17 23:18, format v2, quieter machine (load ~1):

| codec | compress | decompress | ratio |
|---|---|---|---|
| lz4 1.10.0 | 544 MB/s | 3302 MB/s | 47.59 |
| misa77 --1 | 284 MB/s | 3995 MB/s | 46.74 |
| misa77 -0 | 171 MB/s | 3962 MB/s | 44.60 |
| misa77 -1 | 51.8 MB/s | 4118 MB/s | 42.64 |
| misa77 -3 | 11.3 MB/s | 3785 MB/s | 37.76 |
| lizard -10 | 436 MB/s | 2960 MB/s | 48.78 |
| zstd --fast=1 | 392 MB/s | 1402 MB/s | 41.01 |
| zstd -1 | 345 MB/s | 1146 MB/s | 34.53 |
| lz4hc -9 | 28.2 MB/s | 3230 MB/s | 36.75 |
| **sylz v2 -1** | 423 MB/s | 3178 MB/s | 44.18 |
| **sylz v2 -2** | 77.3 MB/s | 3069 MB/s | 40.75 |
| **sylz v2 -9** | 21.9 MB/s | 3229 MB/s | 36.60 |

### Decoder after format v2 (perf, 2026-10-18)

Method: per-decode counters as (40 iterations - 20 iterations) / 20, which
cancels file loading (a 0-iteration baseline varied by 20% with the page
cache).

silesia.tar -1, v0.2.2 decoder: 238 M cycles, 504 M instructions, 2.49 M
branch misses per decode. Branch misses by site (`branch-misses:pp`):
escape entry 52% (inherent to the format), offset < 16 14%, long-match
loop exit 11%, long-literal loop exit 9%, "match > 32" 8%.

- Counted path rewritten: its own 32-byte match copy without a length
  test (exact tokens have match <= 32), the stored distance - 1 kept with
  the -1 folded into the address displacement: 504 -> 453 M instructions,
  238 -> 236 M cycles.
- Escape path: 32 literal bytes and 64 match bytes copied
  unconditionally, loops only past them: 2.49 -> 2.32 M misses, 234 M
  cycles. Together +1-4% wall clock, same output.

Where the rest goes (`cycles:pp`): the match-source loads and their
stores. Per decode 2.77 M loads blocked by store forwarding (the match
source was written a few cycles earlier, by stores of another size or
alignment: offsets under ~64), 2.56 M L1 misses (nearly all L2 hits).

Encoder-side policies tried (format unchanged), silesia.tar:

| | size | decode cycles |
|---|---|---|
| -1 as is | 93.64 M | 232 M |
| -1, distance >= 32 | 98.23 M (+4.9%) | 220 M (-5%) |
| -1, distance >= 64 | 99.59 M (+6.3%) | 216 M (-7%) |
| -1, match >= 6 | 95.28 M (+1.8%) | 218 M (-7%), 19% fewer sequences |
| -1, match >= 6, distance >= 32 | 99.68 M (+6.4%) | 212 M (-9%) |
| -9 as is | 77.58 M | 224 M |
| -9, distance >= 64 | 78.47 M (+1.2%) | 212 M (-5%) |
| -9, match >= 6 | 83.40 M (+7.5%) | 217 M (-3.5%) |

Trade-offs, not wins; none made default. Each store-forwarding block
costs ~8 cycles (they overlap with other work), less than the ~15
assumed. A minimum distance is how misa77's format avoids them (its
distances start at hashtab_lag + 1). The only cheap one is match >= 6 at
level 1 (+1.8% size for -7% decode), a candidate for a decode-speed
level.

### Fast levels, 2026-10-18: 6-byte hash and a table-size ladder

Level 1 hashed 5 bytes into 2^14 entries. Sweep of hash width x table
size, silesia.tar (decode cycles per decode, perf, asm decoder):

| hash | table | compress | decode cycles | ratio | mixed ratio |
|---|---|---|---|---|---|
| 5 B | 2^13 | 481 MB/s | 232 M | 45.26% | 65.37% |
| 5 B | 2^14 (old -1) | 415 MB/s | 233 M | 44.18% | 64.96% |
| 5 B | 2^15 | 356 MB/s | 231 M | 43.55% | 64.71% |
| 6 B | 2^12 | 605 MB/s | 221 M | 48.64% | 66.96% |
| 6 B | 2^13 | 535 MB/s | 219 M | 46.51% | 66.31% |
| 6 B | 2^14 | 450 MB/s | 220 M | 45.26% | 65.86% |
| 6 B | 2^15 | 361 MB/s | 219 M | 44.57% | 65.60% |
| 6 B | 2^16 | 332 MB/s | 220 M | 44.20% | 65.45% |
| 7 B | 2^14 | 465 MB/s | 221 M | 47.24% | 67.27% |

A 6-byte hash decodes ~6% faster at every table size (fewer, longer
matches) and compresses faster; each doubling of the table costs ~15% of
compression speed for ~1 point of ratio. So the fast levels became a
ladder, all 6-byte hash: --fast=2 (level -2) 2^12, --fast=1 (-1) 2^13,
-1 2^14, -2 2^16; the chain levels moved up to -3..-12 (attempts
2..1024). --fast=1 beats lz4 on all three numbers in the same session
(508 vs 492 MB/s, 3433 vs 2979 MB/s, 46.51 vs 47.59%) and matches zxc -3
(3464 MB/s, 46.65%) at 3.2x its compression speed.

The cost is on executables, full of 4-5 byte matches: ooffice at -1
went 67.82% -> 70.27% (-2 gives 68.57%). Silesia lost 1.08 points at
-1, the mixed corpus 0.90.

The table size is now a run-time parameter, so the assembler shifts by
cl reloaded from the stack at each hash (rcx is free at all five): 2-4%
slower compression than an immediate shift, within the noise.

Tried and dropped (2026-10-18): two candidates per fast-level hash entry
(newest + previous, keep the longer match). Pascal compressor, so speeds
are relative only; silesia.tar unless noted:

| | memory | compress | ratio | decode cycles |
|---|---|---|---|---|
| 1 way 2^13 | 32 KB | 294 MB/s | 46.51% | 224 M |
| 2 ways 2^12 | 32 KB | 238 MB/s | 45.87% | 218 M |
| 1 way 2^15 | 128 KB | 250 MB/s | 44.57% | 221 M |
| 2 ways 2^13 | 64 KB | 200 MB/s | 44.33% | 218 M |
| 1 way 2^16 | 256 KB | 222 MB/s | 44.20% | 221 M |
| 2 ways 2^14 | 128 KB | 174 MB/s | 43.57% | 219 M |
| ooffice, 1 way 2^15 | | 176 MB/s | 69.16% | |
| ooffice, 2 ways 2^13 | | 168 MB/s | 69.68% | |
| ooffice, 1 way 2^16 | | 147 MB/s | 68.54% | |
| ooffice, 2 ways 2^14 | | 130 MB/s | 68.41% | |

At equal compression speed a bigger single table wins on ratio,
executables included; two ways only win on memory and by 1-2% decode
cycles.

### Optimal parser, levels 11-12 (2026-10-18)

A forward dynamic program over windows of 4096 positions: one literal
and every match length of every candidate (each length priced with the
nearest candidate reaching it), prices in bytes plus decode penalties
(per sequence, per escape token, per offset < 16). Literal runs are
priced as they grow; charging the literal extension to the match that
ends a run made the first version never end one (x-ray at 100%).

silesia.tar, CPU 20 (socket 1), sizes and decode cycles per decode:

| | size | compress | decode cycles |
|---|---|---|---|
| lazy, 256 attempts (level 10) | 77.58 M | 18.3 MB/s | 217 M |
| lazy, 1024 attempts (old level 12) | 77.43 M | 13.8 MB/s | 218 M |
| optimal, 64, no penalties | 77.04 M | 5.4 MB/s | 215 M |
| optimal, 64, penalties 0.5/1/0.5 | 77.06 M | 5.7 MB/s | 210 M |
| optimal, 64, penalties 2/4/2 | 79.58 M | 5.8 MB/s | 202 M |
| optimal, 64, penalties 4/8/4 | 88.09 M | 5.7 MB/s | 175 M |
| optimal, 16, skip 16 | 79.26 M | 17.4 MB/s | 217 M |
| optimal, 64, skip 32 | 77.51 M | 8.4 MB/s | 208 M |
| optimal, 256, penalties 1/2/1 | 76.67 M | 2.8 MB/s | 217 M |

At equal compression speed lazy parsing with deep chains beats the
optimal parser with shallow ones, and skipping inside long matches costs
more ratio than it saves time, so the optimal parser only takes the top:
level 11 = 64 attempts, level 12 = 256, penalties 0.5/1/0.5, every match
length up to 36 (limiting it barely changed speed: the cost is per
position, not per length). The lazy levels moved to 3..10.

Full ladder, same session:

| level | silesia | compress | decompress | mixed | compress | decompress |
|---|---|---|---|---|---|---|
| 10 | 36.60% | 22.0 MB/s | 3349 MB/s | 60.73% | 26.9 MB/s | 3148 MB/s |
| 11 | 36.37% | 5.79 MB/s | **3683 MB/s** | 60.63% | 9.98 MB/s | **3398 MB/s** |
| 12 | 36.12% | 2.77 MB/s | 3351 MB/s | 60.49% | 5.22 MB/s | 3326 MB/s |

Level 11 decodes fastest of all levels (the penalties pick cheaper
sequences). Against zxc -6 (36.28%, 2755 MB/s, 9.42 MB/s): level 11
decodes 34% faster at about its ratio, level 12 is smaller and 22%
faster; both compress slower.

### Fast levels 0-2, 2026-10-18: 16-bit hash tables

perf on the level-1 assembler compressor (silesia.tar): IPC 1.29, 28.7 M
branch misses (~26% of the time: "is the candidate a match" is
inherently unpredictable) and 108 M L1 misses: the 2^14-entry table of
u32 positions is 64 KiB, twice the L1. The window is 64 KiB, so a table
entry only needs the low 16 bits of a position: distance = (pos - entry)
mod 2^16, 0 meaning 65536; an entry older than 64 KiB was useless anyway
and now aliases to some position inside the window, which the 4-byte
check rejects. Half the memory, same or slightly better ratio. Pascal
and assembler still write the same bytes.

With cheaper tables the ladder moved up one step at levels 0 and 1
(2^12/2^14/2^16 -> 2^13/2^15/2^16): level 0's 2^13 table (16 KiB) still
fits in L1, and level 1's 2^15 trades 2.6% of speed for 0.7 points.
2^17 at level 2 cost 17% of speed for 0.18 points: no.

Same session, against the previous commit (assembler):

| | compress | ratio silesia | ratio mixed | decompress |
|---|---|---|---|---|
| 0 before | 572 MB/s | 48.64% | 66.96% | 3422 MB/s |
| 0 now | 539 MB/s | 46.51% | 66.31% | 3512 MB/s |
| 1 before | 426 MB/s | 45.26% | 65.86% | 3497 MB/s |
| 1 now | 503 MB/s | 44.55% | 65.59% | 3523 MB/s |
| 2 before | 320 MB/s | 44.20% | 65.45% | 3481 MB/s |
| 2 now | 479 MB/s | 44.19% | 65.45% | 3522 MB/s |

After the change, perf (cycles:pp) puts the level-1 compressor's time
in the 4-byte check of each candidate (random reads up to 64 KiB back,
often L2 hits: 8% + 6.6% of the samples), the table loads, and the match
length loop (~10%). A software prefetch of the next probe's candidate
(prefetcht0, output unchanged) made it 6-10% slower: the extra
instructions cost more than the latency they hide, which the out-of-order
core already overlaps.

The new fast parses need more escape tokens (silesia 14.9% at level 0,
12.6% at level 1; mixed 19.2% / 17.6%) than the token table was trained
on. A table retrained on them would cut that by 0.1-0.3 points, and a
larger fixed-copy region (literals <= 31, match <= 64) by at most 1.6:
those sequences have literal runs or matches long enough to need copy
loops whatever the table. Not worth a format change.

Register tweak in the fast compressor: mflimit compared from memory
(once per probe) frees r12 as scratch, so rcx keeps the hash shift for
the whole routine instead of a reload before each of the five hashes:
3% fewer instructions, cycles per silesia.tar compression -2.6% at level
0, -0.4% at 1, +0.3% at 2 (perf; wall clock is within noise). The rest
of the time is the inherently unpredictable "is the candidate a match"
branch (~16 M misses per compression) and the candidate loads.

Tried at the same time and dropped (Pascal compressor, relative): a
repeat-offset candidate when the hash misses (-0.1 to -0.3 points, -1
to -10% speed), inserting ip-1 or the start of long matches too (~0 /
up to -0.22 points at level 1 for -1 to -5%), a faster probe step
(skip 5: +3-9% speed in Pascal for +0.1-0.24 points, but no speed gain
at all in the assembler with 16-bit tables, where probing is no longer
the bottleneck).

Status (2026-10-18): levels 0 and 1 are closed. With the hash shift kept
in cl (-2.6% cycles at level 0) and the retrained token table measured
and dropped, what is left is the match branch and the candidate loads;
going further needs a different search design, not more tuning.

Fast-level hash table size (sylz v1 -1): 2^12 entries 281 MB/s, 47.70%;
2^13 264 MB/s, 45.78%; 2^14 236 MB/s, 44.69% (chosen); 2^15 207 MB/s,
44.08%; 2^16 194 MB/s, 43.74%. With lz4's table size (2^12) the ratio
matches lz4's, at 55% of its compression speed: the gap is codegen.

Earlier, 2026-10-17 21:05 (v0):

| codec | compress | decompress | ratio |
|---|---|---|---|
| lz4hc -9 | 27.9 MB/s | 2977 MB/s | 36.75 |
| lz4hc -12 | 8.98 MB/s | 2889 MB/s | 36.45 |
| misa77 -3 | 10.3 MB/s | 3517 MB/s | 37.76 |
| lizard -19 | 3.61 MB/s | 2720 MB/s | 36.52 |
| sylz v0 -1 | 172 MB/s | 1663 MB/s | 45.52 |
| sylz v0 -9 | 21.3 MB/s | 2238 MB/s | 37.13 |

Decoder history on level 9: v0 830 MB/s (`ip`/`op` on the stack) → 2031
(call-free fast loop) → 2095 (smaller live set); v1 1834 (ll/ml passed by
var) → 2210 (extensions written inline) → 2458 (limits moved to a record).
