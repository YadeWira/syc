{ sylzwin — sylz formats v6 and v7: v4 and v5 with a window of up to 16 MiB.

  Frozen at syc 1.1.0. The layout is v4's (sylz.pas has it), with these
  differences:

    block    := mark:u32le  v4-block
    mark     := $70000000 (v6: raw literals) or $F0000000 (v7: v5's literal
                chunks). As a v4/v5 header it is one those formats forbid
                (one chunk, no tokens, a table update), so an older syc
                refuses the block. The header after it has bit 31 set in v7
                and clear in v6.
    offCount := the size of the offset stream in bytes
    entry    := v4's u16, and bit 12: far offset, only with bit 11 (previous
                offset) clear. Bits 13..15 are zero.
    offsets  := per token that takes one, in token order: distance - 1 in 2
                bytes, or in 3 where the token's entry says far

  A far token's extended match counts from 4, as a near one's. The previous
  offset may be a far one. The table at the block's start is SYLZ_TOKENS4,
  which has no far entries: a chunk's update brings them.

  This unit is apart from sylz.pas because the third kind of token costs the
  decoder a few percent, which v4 and v5 do not have to pay, and because its
  encoder is only an optimal parser. Prices are integers and nothing depends
  on the platform: the same input gives the same block everywhere. }
unit sylzwin;

{$mode objfpc}{$H+}
{$R-}{$Q-}
{$inline on}
{$pointermath on}

interface

const
  SYLZ_WIN_MARK6 = UInt32($70000000);
  SYLZ_WIN_MARK7 = UInt32($F0000000);
  SYLZ_WIN_MINLOG = 17;
  SYLZ_WIN_MAXLOG = 24;
  { a block this small has no far distances: it stays v4 or v5 }
  SYLZ_WIN_MINBLOCK = 65536 + 1;

type
  TSylzWinParams = record
    winLog: Integer;      { the window: 2^winLog bytes }
    depth: Integer;       { the binary tree's }
    maxLen: Integer;      { the longest match the tree compares }
    sufficient: Integer;  { a match at least this long is taken as is }
    minFar: Integer;      { the shortest match at a far offset }
    farBits: Integer;     { what a far match is priced above its size, in bits }
    seqBits: Integer;     { the same, any sequence (its decode time) }
    entropy: Boolean;     { v7 }
    { the fast levels' parser instead of the optimal one. Of the above it
      takes winLog, minFar and entropy; depth: hash chain steps; sufficient:
      a match this long is not improved; farBits: a far match's whole cost }
    fast: Boolean;
    farWays: Integer;     { positions the far table keeps for each hash }
    farStep: Integer;     { it takes one position of each farStep }
    lazy: Integer;        { how many bytes ahead a better match may start }
    accel: Integer;       { steps grow by 1 every 2^accel bytes without one }
    rate: Integer;        { what a matched byte is worth, in 1/8 bit }
  end;

  { Kept between calls, one per thread. }
  TSylzWinCtx = record
    buf: Pointer;         { literals and offsets before they go to the block }
    bufSize: SizeInt;
    head: PUInt32;        { the match finder: hash heads and the tree }
    son: PUInt32;
    sonLog: Integer;
    work: Pointer;        { the parser's nodes, candidates, path, sequences }
    near: Pointer;        { the fast parser's: heads and chain, }
    far: PUInt32;         { the far table, }
    farSize: SizeInt;     { its bytes, }
    seqs: Pointer;        { and the sequences }
  end;

  TSylzWinDCtx = record
    lits: PByte;
  end;

{ The parameters syc uses for a window of 2^winLog at level 4 to 10. }
function SylzWinDefaults(winLog, level: Integer; entropy: Boolean): TSylzWinParams;

procedure SylzWinCtxInit(out ctx: TSylzWinCtx);
procedure SylzWinCtxFree(var ctx: TSylzWinCtx);
procedure SylzWinDCtxInit(out dctx: TSylzWinDCtx);
procedure SylzWinDCtxFree(var dctx: TSylzWinDCtx);

{ src[0..n) as a v6 block (v7 with p.entropy, where that is smaller) in at
  most cap bytes at dst. Returns its size, or -1 when it does not fit. }
function SylzWinCompress(var ctx: TSylzWinCtx; src: PByte; n: SizeInt; dst: PByte;
  cap: SizeInt; const p: TSylzWinParams): SizeInt;

{ Whether src[0..n) starts as a v6 (6) or v7 (7) block; 0: neither. }
function SylzWinFormat(src: PByte; n: SizeInt): Integer;

{ Decodes a v6 or v7 block into exactly dstLen bytes at dst. Safe on corrupt
  input: never reads or writes out of bounds. Returns dstLen, or -1. }
function SylzWinDecompress(var dctx: TSylzWinDCtx; src: PByte; n: SizeInt;
  dst: PByte; dstLen: SizeInt): SizeInt;

implementation

uses
  sylz, sylzhuf;

{ C versions of the hot loops (sylzcw.c, built by build.sh), taken where
  SylzUseAsm says so; the Pascal ones are the reference }
{$ifndef SYLZ_PUREPASCAL}
{$define SYLZ_C}
{$L sylzcw.o}
{$endif}

const
  HDR_V4      = UInt32($40000000);
  HDR_ENTROPY = UInt32($80000000);
  HDR_ONE     = UInt32($20000000);
  HDR_UPDATE  = UInt32($10000000);
  HDR_TOKMASK = UInt32($1FFFFFFF);
  ONE_BITS    = 14;
  OFFCOUNT_MAX = 5;
  LIT_CHUNK   = 65536;

  CHUNK_UPDATE   = 1;
  CHUNK_LONG     = 2;
  CHUNK_SHORTMAX = 1 shl 14;
  UPDATE_BYTES   = 3;

  { kinds of token }
  NEAR_OFF = 0;
  PREV_OFF = 1;
  FAR_OFF  = 2;
  NEAR_MAX = 65536;
  MAX_LL   = 16;
  MAX_ML   = 32;
  ROW_EXT  = MAX_LL + 1;
  COL_EXT  = MAX_ML + 1;
  MIN_ML: array[0..2] of SizeInt = (SYLZ_MINMATCH, SYLZ_MINREP, SYLZ_MINMATCH);

  { a table entry unpacked: sylz.pas's, with 3 in the offset bytes' field
    for a far one }
  TOK_OFFSH = 16;
  TOK_FAR   = $30000;

  EXT_LIMIT = 1 shl 30;

type
  TWinTable = array[0..255] of UInt32;

function Read32(p: PByte): UInt32; inline;
begin
  Result := PUInt32(p)^;
end;

procedure Copy16(d, s: PByte); inline;
begin
  PUInt64(d)^ := PUInt64(s)^;
  PUInt64(d + 8)^ := PUInt64(s + 8)^;
end;

{ An entry as the block stores it, unpacked; false: not one. }
function UnpackEntry(v: UInt32; out e: UInt32): Boolean;
var
  ll, ml: UInt32;
begin
  e := 0;
  case (v shr 11) and 3 of
    0: e := SYLZ_TOK4_OFF;
    2: e := TOK_FAR;
    3: Exit(False);
  end;
  ll := v and 31;
  ml := (v shr 5) and 63;
  Result := (v shr 13 = 0) and ((ll <= MAX_LL) or (ll = 31)) and ((ml <= MAX_ML) or (ml = 63));
  if ll = 31 then
    e := e or SYLZ_TOK4_LLEXT
  else
    e := e or ll;
  if ml <> 63 then
    e := e or (ml shl 8)
  else if e shr TOK_OFFSH and 3 = 0 then
    e := e or SYLZ_TOK4_MLEXT or (SYLZ_MINREP shl 8)
  else
    e := e or SYLZ_TOK4_MLEXT or (SYLZ_MINMATCH shl 8);
end;

{ ── decoder ──────────────────────────────────────────────────────────────── }

const
  LITBUF_KEEP = 16;
  LITBUF_SIZE = LITBUF_KEEP + LIT_CHUNK + 16;

type
  TFastTable = array[0..255] of UInt64;

  { Where the decoding stands; fixed field order (sylzcw.c reads it). fast:
    table's entries, each with the mask of its offset bytes above it. }
  TWinState = record
    tok, off, lit, op: PByte;
    tend, offend, lend, oend, dst: PByte;
    rep: SizeInt;
    table: PUInt32;
    fast: ^TFastTable;
    { v7: the literal chunks not decoded yet, the literals in them, the
      buffer lit .. lend is in }
    litSrc, litSrcEnd: PByte;
    litLeft: SizeInt;
    litBuf: PByte;
  end;

function GetExt(var p: PByte; pend: PByte; var v: SizeInt): Boolean;
var
  b: SizeInt;
begin
  repeat
    if p >= pend then
      Exit(False);
    b := p^;
    Inc(p);
    Inc(v, b);
    if v > EXT_LIMIT then
      Exit(False);
  until b <> 255;
  Result := True;
end;

{ v7: the next literal chunk, behind the literals decoded and not used yet. }
function RefillLits(var st: TWinState): Boolean;
var
  keep, c, r: SizeInt;
begin
  keep := st.lend - st.lit;
  if (st.litLeft <= 0) or (keep > LITBUF_KEEP) then
    Exit(False);
  c := st.litLeft;
  if c > LIT_CHUNK then
    c := LIT_CHUNK;
  Move(st.lit^, (st.litBuf + LITBUF_KEEP - keep)^, keep);
  r := HufDecodeChunk8(st.litSrc, st.litSrcEnd - st.litSrc, st.litBuf + LITBUF_KEEP, c);
  if r < 0 then
    Exit(False);
  Inc(st.litSrc, r);
  Dec(st.litLeft, c);
  st.lit := st.litBuf + LITBUF_KEEP - keep;
  st.lend := st.litBuf + LITBUF_KEEP + c;
  Result := True;
end;

{ One token, exact and fully checked. }
function DecodeOne(var st: TWinState): Boolean;
var
  e: UInt32;
  ll, ml, c, i, k: SizeInt;
  m, op: PByte;
begin
  Result := False;
  e := st.table[st.tok^];
  Inc(st.tok);
  ll := e and $FF;
  ml := (e shr 8) and $FF;
  if (e and SYLZ_TOK4_LLEXT <> 0) and not GetExt(st.tok, st.tend, ll) then
    Exit;
  if (e and SYLZ_TOK4_MLEXT <> 0) and not GetExt(st.tok, st.tend, ml) then
    Exit;
  k := (e shr TOK_OFFSH) and 3;
  if k > st.offend - st.off then
    Exit;
  if k <> 0 then
  begin
    st.rep := SizeInt(st.off[0] or (UInt32(st.off[1]) shl 8)) + 1;
    if k = 3 then
      Inc(st.rep, SizeInt(st.off[2]) shl 16);
    Inc(st.off, k);
  end;
  if ll > st.oend - st.op then
    Exit;
  while ll > st.lend - st.lit do
  begin
    c := st.lend - st.lit;
    Move(st.lit^, st.op^, c);
    Inc(st.op, c);
    Dec(ll, c);
    st.lit := st.lend;
    if not RefillLits(st) then
      Exit;
  end;
  Move(st.lit^, st.op^, ll);
  Inc(st.lit, ll);
  Inc(st.op, ll);
  if (st.rep > st.op - st.dst) or (ml > st.oend - st.op) then
    Exit;
  op := st.op;
  m := op - st.rep;
  Inc(st.op, ml);
  if st.rep >= ml then
    Move(m^, op^, ml)
  else
  begin
    { over itself: what is there is a period of st.rep bytes, and each copy
      can take all of what the ones before it left }
    c := st.rep;
    i := 0;
    while i < ml do
    begin
      if c > ml - i then
        c := ml - i;
      Move(m^, op[i], c);
      Inc(i, c);
      c := st.rep + i;
    end;
  end;
  Result := True;
end;

{ Plain tokens in wide steps, as many as are sure to fit: it stops, at a
  token, at an escape or near the end of a stream. False on corrupt input. }
function DecodeFast(var st: TWinState): Boolean;
var
  tok, off, lit, op, m, dst: PByte;
  table: PUInt32;
  e: UInt32;
  k, c, rep: SizeInt;
begin
  tok := st.tok;
  off := st.off;
  lit := st.lit;
  op := st.op;
  dst := st.dst;
  rep := st.rep;
  table := st.table;
  repeat
    { 4 offset bytes (3 used), 16 literals, 64 output bytes a token }
    k := st.tend - tok;
    c := (st.offend - off) shr 2;
    if c < k then
      k := c;
    c := (st.lend - lit) shr 4;
    if c < k then
      k := c;
    c := (st.oend - op) shr 6;
    if c < k then
      k := c;
    if k <= 0 then
      Break;
    repeat
      e := table[tok^];
      if e >= SYLZ_TOK4_LLEXT then
        Break;
      Inc(tok);
      Copy16(op, lit);
      c := e and $FF;
      Inc(op, c);
      Inc(lit, c);
      c := e shr TOK_OFFSH;
      if c <> 0 then
      begin
        rep := SizeInt(Read32(off) and ($FFFFFFFF shr (32 - 8 * c))) + 1;
        Inc(off, c);
      end;
      if rep > op - dst then
        Exit(False);
      m := op - rep;
      c := (e shr 8) and $FF;
      if rep >= 16 then
      begin
        Copy16(op, m);
        Copy16(op + 16, m + 16);
        Inc(op, c);
      end
      else if rep >= 8 then
      begin
        PUInt64(op)^ := PUInt64(m)^;
        PUInt64(op + 8)^ := PUInt64(m + 8)^;
        PUInt64(op + 16)^ := PUInt64(m + 16)^;
        PUInt64(op + 24)^ := PUInt64(m + 24)^;
        Inc(op, c);
      end
      else
        while c > 0 do
        begin
          op^ := m^;
          Inc(op);
          Inc(m);
          Dec(c);
        end;
      Dec(k);
    until k = 0;
  until k > 0;
  st.tok := tok;
  st.off := off;
  st.lit := lit;
  st.op := op;
  st.rep := rep;
  Result := True;
end;

{$ifdef SYLZ_C}
function sylzcw_decode(var st: TWinState): SizeInt; cdecl; external name 'sylzcw_decode';
{$endif}

function FastEntry(e: UInt32): UInt64; inline;
begin
  Result := e;
  case (e shr TOK_OFFSH) and 3 of
    2: Result := Result or (UInt64($FFFF) shl 32);
    3: Result := Result or (UInt64($FFFFFF) shl 32);
  end;
end;

{ The token chunks at sec .. secEnd, then the tail literals. one < 0: each
  chunk behind its header; else one chunk with no header, and one is its
  flags. }
function DecodeStreams(var st: TWinState; sec, secEnd: PByte; one: Int32): Boolean;
var
  own: TWinTable;
  fast: TFastTable;
  w: UInt32;
  c: SizeInt;
  ok: Boolean;
begin
  Result := False;
  st.rep := 1;
  st.table := @SYLZ_TOKENS4[0];
  for c := 0 to 255 do
    fast[c] := FastEntry(SYLZ_TOKENS4[c]);
  st.fast := @fast;
  while sec < secEnd do
  begin
    if one >= 0 then
      w := UInt32(one)
    else
    begin
      if secEnd - sec < 2 then
        Exit;
      w := sec[0] or (UInt32(sec[1]) shl 8);
      if w and CHUNK_LONG <> 0 then
      begin
        if secEnd - sec < 4 then
          Exit;
        w := w or (UInt32(sec[2]) shl 16) or (UInt32(sec[3]) shl 24);
        Inc(sec, 2);
      end;
      Inc(sec, 2);
    end;
    if w and CHUNK_UPDATE <> 0 then
    begin
      if sec >= secEnd then
        Exit;
      c := SizeInt(sec^) + 1;
      Inc(sec);
      if secEnd - sec < UPDATE_BYTES * c then
        Exit;
      if st.table <> @own[0] then
      begin
        Move(SYLZ_TOKENS4, own, SizeOf(own));
        st.table := @own[0];
      end;
      while c > 0 do
      begin
        if not UnpackEntry(sec[1] or (UInt32(sec[2]) shl 8), own[sec[0]]) then
          Exit;
        fast[sec[0]] := FastEntry(own[sec[0]]);
        Inc(sec, UPDATE_BYTES);
        Dec(c);
      end;
    end;
    st.tok := sec;
    if one >= 0 then
      st.tend := secEnd
    else
    begin
      if SizeInt(w shr 2) > secEnd - sec then
        Exit;
      st.tend := sec + (w shr 2);
    end;
    while st.tok < st.tend do
    begin
      if (st.litLeft > 0) and (st.lend - st.lit < LITBUF_KEEP) and not RefillLits(st) then
        Exit;
{$ifdef SYLZ_C}
      if SylzUseAsm then
        ok := sylzcw_decode(st) = 0
      else
{$endif}
        ok := DecodeFast(st);
      if not ok then
        Exit;
      if (st.tok < st.tend) and not DecodeOne(st) then
        Exit;
    end;
    sec := st.tend;
  end;
  if st.off <> st.offend then
    Exit;
  repeat
    c := st.lend - st.lit;
    if c > st.oend - st.op then
      Exit;
    Move(st.lit^, st.op^, c);
    Inc(st.op, c);
    st.lit := st.lend;
    if st.litLeft = 0 then
      Break;
    if not RefillLits(st) then
      Exit;
  until False;
  Result := (st.op = st.oend) and (st.litSrc = st.litSrcEnd);
end;

function SylzWinFormat(src: PByte; n: SizeInt): Integer;
var
  mark: UInt32;
begin
  Result := 0;
  if n < 4 then
    Exit;
  mark := Read32(src);
  if mark = SYLZ_WIN_MARK6 then
    Result := 6
  else if mark = SYLZ_WIN_MARK7 then
    Result := 7;
end;

function SylzWinDecompress(var dctx: TSylzWinDCtx; src: PByte; n: SizeInt;
  dst: PByte; dstLen: SizeInt): SizeInt;
var
  st: TWinState;
  hdr, count, b: UInt32;
  one: Int32;
  tokLen, c: SizeInt;
  tokens, p, send: PByte;
begin
  Result := -1;
  if (n < 8) or (SylzWinFormat(src, n) = 0) then
    Exit;
  hdr := Read32(src + 4);
  if (hdr and HDR_V4 = 0) or ((hdr xor Read32(src)) and HDR_ENTROPY <> 0) then
    Exit;
  send := src + n;
  tokens := src + 8;
  one := -1;
  tokLen := hdr and HDR_TOKMASK;
  if hdr and HDR_ONE <> 0 then
    tokLen := hdr and (1 shl ONE_BITS - 1);
  if tokLen > send - tokens then
    Exit;
  p := tokens + tokLen;
  count := 0;
  if hdr and HDR_ONE <> 0 then
  begin
    one := Ord(hdr and HDR_UPDATE <> 0) * CHUNK_UPDATE;
    if (one <> 0) and (tokLen = 0) then
      Exit;
    count := (hdr shr ONE_BITS) and (1 shl ONE_BITS - 1);
  end
  else if tokLen > 0 then
  begin
    c := 0;
    repeat
      if (p >= send) or (c = 7 * OFFCOUNT_MAX) then
        Exit;
      b := p^;
      Inc(p);
      if (c = 7 * (OFFCOUNT_MAX - 1)) and (b > 15) then
        Exit;
      count := count or ((b and 127) shl c);
      Inc(c, 7);
    until b < 128;
  end;
  if count > UInt32(send - p) then
    Exit;
  st.off := p;
  Inc(p, count);
  st.offend := p;
  st.op := dst;
  st.dst := dst;
  st.oend := dst + dstLen;
  if hdr and HDR_ENTROPY = 0 then
  begin
    st.lit := p;
    st.lend := send;
    st.litSrc := nil;
    st.litSrcEnd := nil;
    st.litLeft := 0;
    st.litBuf := nil;
  end
  else
  begin
    if send - p < 4 then
      Exit;
    count := Read32(p);
    if (count = 0) or (count > UInt32(High(Int32))) or (SizeInt(count) > dstLen) then
      Exit;
    if dctx.lits = nil then
      dctx.lits := GetMem(LITBUF_SIZE);
    st.litBuf := dctx.lits;
    st.lit := dctx.lits;
    st.lend := dctx.lits;
    st.litSrc := p + 4;
    st.litSrcEnd := send;
    st.litLeft := count;
  end;
  if DecodeStreams(st, tokens, tokens + tokLen, one) then
    Result := dstLen;
end;

procedure SylzWinDCtxInit(out dctx: TSylzWinDCtx);
begin
  dctx.lits := nil;
end;

procedure SylzWinDCtxFree(var dctx: TSylzWinDCtx);
begin
  FreeMem(dctx.lits);
  dctx.lits := nil;
end;

{ ── encoder: the block's writer ──────────────────────────────────────────── }

const
  SLACK      = 16;
  CHUNK_SEQS = 131072;
  NO_CODE    = -1;

type
  TSeq = record
    ll, ml, dist: Int32;
  end;
  PSeq = ^TSeq;

  { by cell: kind, literals (ROW_EXT: extended), match length (COL_EXT) }
  TCodes  = array[0..2, 0..ROW_EXT, 0..COL_EXT] of Int16;
  TCounts = array[0..2, 0..ROW_EXT, 0..COL_EXT] of UInt32;

  TWriter = record
    dst, p, oend: PByte;       { the block, where its token stream stands }
    lits, lit: PByte;          { the literal stream }
    offs, off: PByte;          { the offset stream }
    seqs, seq: PSeq;           { the sequences not written yet }
    rep: SizeInt;              { the distance before seqs }
    table: TWinTable;
    codes: TCodes;
    failed: Boolean;           { no room }
  end;

  { One sequence as tokens: at most a literal-only one, the match's, and
    the rest of a match over MAX_ML at the previous offset. This does not
    depend on the table; a cell with no code takes more tokens (PutCell). }
  TSplit = record
    pre: SizeInt;              { literals in a token of their own before }
    kind, row, col: SizeInt;
    post: SizeInt;             { match bytes in a token of their own after }
  end;

procedure SplitSeq(const s: TSeq; kind: SizeInt; out t: TSplit); inline;
begin
  t.pre := 0;
  t.post := 0;
  t.kind := kind;
  t.row := s.ll;
  t.col := s.ml;
  if s.ll > 2 * MAX_LL then
    t.row := ROW_EXT
  else if s.ll > MAX_LL then
  begin
    t.pre := MAX_LL;
    Dec(t.row, MAX_LL);
  end;
  if s.ml > 2 * MAX_ML then
    t.col := COL_EXT
  else if s.ml > MAX_ML then
  begin
    t.col := MAX_ML;
    if s.ml - MAX_ML < SYLZ_MINREP then
      t.col := s.ml - SYLZ_MINREP;
    t.post := s.ml - t.col;
  end;
end;

function KindOf(dist, rep: SizeInt): SizeInt; inline;
begin
  if dist = rep then
    Result := PREV_OFF
  else if dist > NEAR_MAX then
    Result := FAR_OFF
  else
    Result := NEAR_OFF;
end;

{ The cells every table keeps: with them any sequence can be written (a
  match length with no code of its own goes as an extended one). }
function FixedCell(k, row, col: SizeInt): Boolean; inline;
begin
  Result := ((row = 0) and (col = COL_EXT)) or ((k = PREV_OFF) and (col = 0));
end;

procedure CellOf(e: UInt32; out k, row, col: SizeInt);
begin
  case (e shr TOK_OFFSH) and 3 of
    0: k := PREV_OFF;
    2: k := NEAR_OFF;
  else
    k := FAR_OFF;
  end;
  row := e and $FF;
  col := (e shr 8) and $FF;
  if e and SYLZ_TOK4_LLEXT <> 0 then
    row := ROW_EXT;
  if e and SYLZ_TOK4_MLEXT <> 0 then
    col := COL_EXT;
end;

{ The u16 the block stores for a cell. }
function PackCell(k, row, col: SizeInt): UInt32;
begin
  if row = ROW_EXT then
    row := 31;
  if col = COL_EXT then
    col := 63;
  Result := UInt32(row or (col shl 5));
  if k = PREV_OFF then
    Result := Result or $800
  else if k = FAR_OFF then
    Result := Result or $1000;
end;

procedure BuildCodes(const t: TWinTable; out c: TCodes);
var
  i: Integer;
  k, row, col: SizeInt;
begin
  FillChar(c, SizeOf(c), $FF);
  for i := 0 to 255 do
  begin
    CellOf(t[i], k, row, col);
    c[k, row, col] := Int16(i);
  end;
end;

type
  { what UpdateTable sorts: count shl 32 or an index that breaks ties }
  TKeys = array[0..3 * (ROW_EXT + 1) * (COL_EXT + 1) - 1] of UInt64;

{ keys[0..n) in ascending order. }
procedure SortKeys(var keys: TKeys; n: SizeInt);
var
  gap, i, j: SizeInt;
  x: UInt64;
begin
  gap := n div 2;
  while gap > 0 do
  begin
    for i := gap to n - 1 do
    begin
      x := keys[i];
      j := i;
      while (j >= gap) and (keys[j - gap] > x) do
      begin
        keys[j] := keys[j - gap];
        Dec(j, gap);
      end;
      keys[j] := x;
    end;
    gap := gap div 2;
  end;
end;

{ Changes w's table for a chunk that asks for cnt: the cells asked for most
  take the codes of those asked for least, while that saves more than the
  UPDATE_BYTES an entry costs. A cell with no code costs one byte more each
  time, and with literals it asks for the same match without them instead:
  hence two rounds. changed: which codes. }
procedure UpdateTable(var w: TWriter; const cnt: TCounts; far: Boolean;
  out changed: array of Boolean);
var
  start: TWinTable;
  c: TCounts;
  add, del: TKeys;
  na, nd, i, round, code: Integer;
  k, row, col: SizeInt;
  a, d: UInt64;
begin
  start := w.table;
  c := cnt;
  for round := 0 to 1 do
  begin
    if round = 1 then
    begin
      c := cnt;
      for k := 0 to 2 do
        for row := 1 to ROW_EXT do
          for col := 1 to MAX_ML do
            if w.codes[k, row, col] = NO_CODE then
              Inc(c[k, 0, col], cnt[k, row, col]);
      w.table := start;
      BuildCodes(w.table, w.codes);
    end;
    na := 0;
    for k := 0 to 2 do
      for row := 0 to ROW_EXT do
        for col := 0 to COL_EXT do
          if w.codes[k, row, col] = NO_CODE then
          begin
            a := c[k, row, col];
            { the far escape comes with the first chunk that has far matches }
            if far and (k = FAR_OFF) and FixedCell(k, row, col) then
              a := High(UInt32);
            if a > UPDATE_BYTES then
            begin
              add[na] := ((High(UInt32) - a) shl 32)
                or UInt64((k * (ROW_EXT + 1) + row) * (COL_EXT + 1) + col);
              Inc(na);
            end;
          end;
    nd := 0;
    for code := 0 to 255 do
    begin
      CellOf(w.table[code], k, row, col);
      if FixedCell(k, row, col) then
        Continue;
      del[nd] := (UInt64(c[k, row, col]) shl 32) or UInt64(code);
      Inc(nd);
    end;
    SortKeys(add, na);
    SortKeys(del, nd);
    if na > nd then
      na := nd;
    for i := 0 to na - 1 do
    begin
      a := High(UInt32) - (add[i] shr 32);
      d := del[i] shr 32;
      if a <= d + UPDATE_BYTES then
        Break;
      code := Int32(del[i] and 255);
      k := SizeInt(add[i] and $FFFF);
      col := k mod (COL_EXT + 1);
      k := k div (COL_EXT + 1);
      row := k mod (ROW_EXT + 1);
      k := k div (ROW_EXT + 1);
      UnpackEntry(PackCell(k, row, col), w.table[code]);
    end;
    BuildCodes(w.table, w.codes);
  end;
  for code := 0 to 255 do
    changed[code] := w.table[code] <> start[code];
end;

procedure PutExt(var p: PByte; v: SizeInt);
begin
  while v >= 255 do
  begin
    p^ := 255;
    Inc(p);
    Dec(v, 255);
  end;
  p^ := Byte(v);
  Inc(p);
end;

{ The tokens of the split t of s at p. }
procedure PutSeq(const c: TCodes; var p: PByte; const s: TSeq; const t: TSplit);
var
  row, code: SizeInt;
begin
  if t.pre > 0 then
  begin
    p^ := Byte(c[PREV_OFF, t.pre, 0]);
    Inc(p);
  end;
  row := t.row;
  code := c[t.kind, row, t.col];
  if (code = NO_CODE) and (row > 0) then
  begin
    { the literals on their own }
    p^ := Byte(c[PREV_OFF, row, 0]);
    Inc(p);
    if row = ROW_EXT then
      PutExt(p, s.ll);
    row := 0;
    code := c[t.kind, 0, t.col];
  end;
  if code = NO_CODE then
  begin
    { no literals and no code for the length: extended }
    p^ := Byte(c[t.kind, 0, COL_EXT]);
    Inc(p);
    PutExt(p, t.col - MIN_ML[t.kind]);
  end
  else
  begin
    p^ := Byte(code);
    Inc(p);
    if row = ROW_EXT then
      PutExt(p, s.ll);
    if t.col = COL_EXT then
      PutExt(p, s.ml - MIN_ML[t.kind]);
  end;
  if t.post > 0 then
  begin
    code := c[PREV_OFF, 0, t.post];
    if code = NO_CODE then
    begin
      p^ := Byte(c[PREV_OFF, 0, COL_EXT]);
      Inc(p);
      PutExt(p, t.post - SYLZ_MINREP);
    end
    else
    begin
      p^ := Byte(code);
      Inc(p);
    end;
  end;
end;

{ The recorded sequences as a chunk of the token stream. }
procedure FlushChunk(var w: TWriter);
var
  cnt: TCounts;
  changed: array[0..255] of Boolean;
  s: PSeq;
  t: TSplit;
  rep, kind, n: SizeInt;
  far: Boolean;
  head, p, limit: PByte;
  v: UInt32;
  i: Integer;
begin
  if w.failed or (w.seq = w.seqs) then
    Exit;
  FillChar(cnt, SizeOf(cnt), 0);
  far := False;
  rep := w.rep;
  s := w.seqs;
  while s < w.seq do
  begin
    kind := KindOf(s^.dist, rep);
    rep := s^.dist;
    far := far or (kind = FAR_OFF);
    SplitSeq(s^, kind, t);
    Inc(cnt[t.kind, t.row, t.col]);
    if t.pre > 0 then
      Inc(cnt[PREV_OFF, t.pre, 0]);
    if t.post > 0 then
      Inc(cnt[PREV_OFF, 0, t.post]);
    Inc(s);
  end;
  UpdateTable(w, cnt, far, changed);
  limit := w.oend - (w.lit - w.lits) - (w.off - w.offs);
  head := w.p;
  if head + 4 + 1 + 256 * UPDATE_BYTES > limit then
  begin
    w.failed := True;
    Exit;
  end;
  p := head + 5;
  n := 0;
  for i := 0 to 255 do
    if changed[i] then
    begin
      CellOf(w.table[i], kind, t.row, t.col);
      v := PackCell(kind, t.row, t.col);
      p[0] := Byte(i);
      p[1] := Byte(v);
      p[2] := Byte(v shr 8);
      Inc(p, UPDATE_BYTES);
      Inc(n);
    end;
  if n > 0 then
    head[4] := Byte(n - 1)
  else
    p := head + 4;
  w.p := p;
  rep := w.rep;
  s := w.seqs;
  while s < w.seq do
  begin
    if p + 8 + (s^.ll + s^.ml) div 255 > limit then
    begin
      w.failed := True;
      Exit;
    end;
    kind := KindOf(s^.dist, rep);
    rep := s^.dist;
    SplitSeq(s^, kind, t);
    PutSeq(w.codes, p, s^, t);
    if kind <> PREV_OFF then
    begin
      v := UInt32(rep - 1);
      w.off[0] := Byte(v);
      w.off[1] := Byte(v shr 8);
      Inc(w.off, 2);
      Dec(limit, 2);
      if kind = FAR_OFF then
      begin
        w.off^ := Byte(v shr 16);
        Inc(w.off);
        Dec(limit);
      end;
    end;
    Inc(s);
  end;
  w.rep := rep;
  w.seq := w.seqs;
  v := UInt32(p - w.p) shl 2;
  if n > 0 then
    v := v or CHUNK_UPDATE;
  if p - w.p < CHUNK_SHORTMAX then
  begin
    Move(head[4], head[2], p - (head + 4));
    Dec(p, 2);
  end
  else
  begin
    v := v or CHUNK_LONG;
    head[2] := Byte(v shr 16);
    head[3] := Byte(v shr 24);
  end;
  head[0] := Byte(v);
  head[1] := Byte(v shr 8);
  w.p := p;
end;

procedure PutSequence(var w: TWriter; lit: PByte; ll, dist, ml: SizeInt);
begin
  if w.seq = w.seqs + CHUNK_SEQS then
    FlushChunk(w);
  if w.failed then
    Exit;
  w.seq^.ll := Int32(ll);
  w.seq^.ml := Int32(ml);
  w.seq^.dist := Int32(dist);
  Inc(w.seq);
  Move(lit^, w.lit^, ll);
  Inc(w.lit, ll);
end;

{ The literals as v5's chunks in at most cap bytes; -1: they do not fit. }
function PutLiteralChunks(lits: PByte; count: SizeInt; p: PByte; cap: SizeInt): SizeInt;
var
  pos, c, r: SizeInt;
begin
  if cap < 4 then
    Exit(-1);
  PUInt32(p)^ := UInt32(count);
  Result := 4;
  pos := 0;
  while pos < count do
  begin
    c := count - pos;
    if c > LIT_CHUNK then
      c := LIT_CHUNK;
    r := HufEncodeChunk8(lits + pos, c, p + Result, cap - Result);
    if r < 0 then
      Exit(-1);
    Inc(Result, r);
    Inc(pos, c);
  end;
end;

{ The end of the block: its last chunk, the tail literals, the offsets, the
  literal stream and the header. }
function FinishBlock(var w: TWriter; tail: PByte; tailLen: SizeInt; entropy: Boolean): SizeInt;
var
  first: PByte;
  tokLen, offLen, litLen, r: SizeInt;
  hdr, mark, v: UInt32;
  one: Boolean;
begin
  Result := -1;
  first := w.dst + 8;
  one := w.p = first;
  FlushChunk(w);
  if w.failed then
    Exit;
  Move(tail^, w.lit^, tailLen);
  Inc(w.lit, tailLen);
  offLen := w.off - w.offs;
  litLen := w.lit - w.lits;
  hdr := HDR_V4;
  tokLen := w.p - first;
  one := one and (tokLen > 0) and (first^ and CHUNK_LONG = 0)
    and (tokLen - 2 < 1 shl ONE_BITS) and (offLen < 1 shl ONE_BITS);
  if one then
  begin
    { a single small chunk: no header of its own }
    if first^ and CHUNK_UPDATE <> 0 then
      hdr := hdr or HDR_UPDATE;
    Dec(tokLen, 2);
    Dec(w.p, 2);
    Move(first[2], first^, tokLen);
    hdr := hdr or HDR_ONE or (UInt32(offLen) shl ONE_BITS);
  end;
  if tokLen > SizeInt(HDR_TOKMASK) then
    Exit;
  hdr := hdr or UInt32(tokLen);
  if w.p + OFFCOUNT_MAX + offLen + litLen > w.oend then
    Exit;
  if not one and (tokLen > 0) then
  begin
    v := UInt32(offLen);
    while v >= 128 do
    begin
      w.p^ := Byte(v) or 128;
      Inc(w.p);
      v := v shr 7;
    end;
    w.p^ := Byte(v);
    Inc(w.p);
  end;
  Move(w.offs^, w.p^, offLen);
  Inc(w.p, offLen);
  mark := SYLZ_WIN_MARK6;
  r := -1;
  if entropy and (litLen > 0) then
    r := PutLiteralChunks(w.lits, litLen, w.p, w.oend - w.p);
  if (r >= 0) and (r < litLen) then
  begin
    mark := SYLZ_WIN_MARK7;
    hdr := hdr or HDR_ENTROPY;
  end
  else
  begin
    Move(w.lits^, w.p^, litLen);
    r := litLen;
  end;
  PUInt32(w.dst)^ := mark;
  PUInt32(w.dst + 4)^ := hdr;
  Result := (w.p - w.dst) + r;
end;

{ ── encoder: match finder ────────────────────────────────────────────────── }

const
  HASH_LOG  = 18;
  MAX_CANDS = 64;
  SEARCH_TAIL = 12;   { no search this close to the end }
  FORCED_KEEP = 64;   { of a match taken as is, the last positions go into }
  FORCED_STEP = 4;    { the tree, and before them one in this many }

type
  TFinder = record
    src: PByte;
    n: SizeInt;
    head, son: PUInt32;   { positions + 1; 0: none }
    window, mask: SizeInt;
    depth, maxLen: SizeInt;
  end;

  TCand = record
    len, dist: Int32;
  end;
  PCand = ^TCand;

{ Inserts pos in the binary tree of its hash. With cands, lists there every
  match longer than the one before it (4 bytes and up), nearest first, and
  returns how many. }
function TreeInsert(const f: TFinder; pos: SizeInt; cands: PCand): SizeInt;
var
  cur, m: PByte;
  h: UInt32;
  at, len, len0, len1, limit, best, cut: SizeInt;
  p0, p1, pair: PUInt32;
begin
  Result := 0;
  cur := f.src + pos;
  limit := f.n - pos;
  if limit > f.maxLen then
    limit := f.maxLen;
  h := UInt32(Read32(cur) * UInt32(2654435761)) shr (32 - HASH_LOG);
  at := SizeInt(f.head[h]) - 1;
  f.head[h] := UInt32(pos + 1);
  p1 := f.son + 2 * (pos and f.mask);
  p0 := p1 + 1;
  len0 := 0;
  len1 := 0;
  best := SYLZ_MINMATCH - 1;
  cut := f.depth;
  while True do
  begin
    if (at < 0) or (cut = 0) or (pos - at >= f.window) then
    begin
      p0^ := 0;
      p1^ := 0;
      Exit;
    end;
    Dec(cut);
    pair := f.son + 2 * (at and f.mask);
    m := f.src + at;
    len := len0;
    if len1 < len then
      len := len1;
    while (len < limit) and (m[len] = cur[len]) do
      Inc(len);
    if len > best then
    begin
      best := len;
      if (cands <> nil) and (Result < MAX_CANDS) then
      begin
        cands[Result].len := Int32(len);
        cands[Result].dist := Int32(pos - at);
        Inc(Result);
      end;
    end;
    if len = limit then
    begin
      p1^ := pair[0];
      p0^ := pair[1];
      Exit;
    end;
    if m[len] < cur[len] then
    begin
      p1^ := UInt32(at + 1);
      p1 := pair + 1;
      at := SizeInt(p1^) - 1;
      len1 := len;
    end
    else
    begin
      p0^ := UInt32(at + 1);
      p0 := pair;
      at := SizeInt(p0^) - 1;
      len0 := len;
    end;
  end;
end;

{ ── encoder: optimal parser ──────────────────────────────────────────────── }

const
  PARSE_WINDOW = 4096;     { positions parsed at a time }
  REGION_SHIFT = 18;       { v7: the input's regions with literal prices of their own }
  LIT_PENALTY  = 1;        { v7: bits over a literal's code length (see sylz.pas) }
  HUF_PAYS_PCT = 100 - HUF_MIN_GAIN_PCT;
  TOKEN_BITS   = 8;
  COST_NONE    = High(Int32);

type
  { cost in bits from the parse window's start; dist: of the last match on
    the way here; ml = 0: reached by a literal }
  TNode = record
    cost, ll, ml, dist: Int32;
  end;
  PNode = ^TNode;

  TWork = record
    nodes: array[0..PARSE_WINDOW] of TNode;
    first, count: array[0..PARSE_WINDOW] of Int32;   { each position's candidates }
    cands: array[0..PARSE_WINDOW * MAX_CANDS - 1] of TCand;
    path: array[0..PARSE_WINDOW] of TSeq;
    seqs: array[0..CHUNK_SEQS - 1] of TSeq;
  end;
  PWork = ^TWork;

  TPrices = array[0..255] of Int32;
  PPrices = ^TPrices;
  THist = array[0..255] of UInt32;
  PHist = ^THist;

{ The bits a match length over MAX_ML adds, min the kind's shortest: the
  second token up to 2 * MAX_ML, then the extension. }
function LongBits(ml, min: SizeInt): Int32; inline;
begin
  if ml <= MAX_ML then
    Result := 0
  else if ml <= 2 * MAX_ML then
    Result := TOKEN_BITS
  else
    Result := Int32(8 * ((ml - min) div 255 + 1));
end;

{ The bits the ll-th literal of a run adds besides itself. }
function RunBits(ll: SizeInt): Int32; inline;
begin
  if (ll = MAX_LL + 1) or ((ll > 2 * MAX_LL) and (ll mod 255 = 0)) then
    Result := 8
  else
    Result := 0;
end;

{$ifdef SYLZ_C}
procedure sylzcw_insert(constref f: TFinder; pos: SizeInt); cdecl; external name 'sylzcw_insert';
function sylzcw_cands(constref f: TFinder; start, size, sufficient: SizeInt; cands: PCand;
  first, counts, last: PInt32): SizeInt; cdecl; external name 'sylzcw_cands';
procedure sylzcw_parse(nodes: PNode; w: SizeInt; src: PByte; before: SizeInt;
  cands: PCand; first, counts, lit, prices: PInt32); cdecl; external name 'sylzcw_parse';
{$endif}

{ The cheapest way through w positions from start: nodes[0] is set, and
  every position's candidates. }
procedure ParseWindow(var k: TWork; const f: TFinder; start, w: SizeInt;
  const lit: TPrices; const p: TSylzWinParams);
var
  i, ml, len, dist, rep, prev, c: SizeInt;
  cost, base, t: Int32;
  nodes: PNode = nil;
  cur: PByte;
  cand: PCand;

  procedure Reach(j: SizeInt; tc: Int32; len, dist: SizeInt); inline;
  begin
    if tc < nodes[j].cost then
    begin
      nodes[j].cost := tc;
      nodes[j].ll := 0;
      nodes[j].ml := Int32(len);
      nodes[j].dist := Int32(dist);
    end;
  end;

begin
  nodes := @k.nodes[0];
  for i := 0 to w - 1 do
  begin
    cost := nodes[i].cost;
    rep := nodes[i].dist;
    cur := f.src + start + i;
    t := cost + lit[cur^] + RunBits(nodes[i].ll + 1);
    if t < nodes[i + 1].cost then
    begin
      nodes[i + 1].cost := t;
      nodes[i + 1].ll := nodes[i].ll + 1;
      nodes[i + 1].ml := 0;
      nodes[i + 1].dist := Int32(rep);
    end;
    base := cost + TOKEN_BITS + p.seqBits;
    if (rep <= start + i) and (PUInt16(cur)^ = PUInt16(cur - rep)^) and (i + 2 <= w) then
    begin
      len := 2;
      while (i + len < w) and (cur[len] = cur[len - rep]) do
        Inc(len);
      for ml := SYLZ_MINREP to len do
        Reach(i + ml, base + LongBits(ml, SYLZ_MINREP), ml, rep);
    end;
    prev := SYLZ_MINMATCH - 1;
    cand := @k.cands[k.first[i]];
    for c := 1 to k.count[i] do
    begin
      len := cand^.len;
      dist := cand^.dist;
      Inc(cand);
      if len > w - i then
        len := w - i;
      t := base + 16;
      if dist > NEAR_MAX then
      begin
        t := base + 24 + p.farBits;
        if prev < p.minFar - 1 then
          prev := p.minFar - 1;
      end;
      for ml := prev + 1 to len do
        Reach(i + ml, t + LongBits(ml, SYLZ_MINMATCH), ml, dist);
      if len > prev then
        prev := len;
    end;
  end;
end;

{ Parses the input and hands each sequence to w, or with hist counts the
  literals there, by region. prices: by region too. Returns where the tail
  starts. }
function ParseBlock(var k: TWork; var f: TFinder; const p: TSylzWinParams;
  prices: PPrices; hist: PHist; var w: TWriter): SizeInt;
var
  anchor, start, size, limit, i, j, total, c, next, inserted, npath, forcedLen,
    forcedDist, lastDist: SizeInt;
  s: PSeq;
  useC: Boolean;
{$ifdef SYLZ_C}
  last: Int32;
  extra: array[0..2] of Int32;
{$endif}

  procedure Take(pos, len, dist: SizeInt);
  var
    q: SizeInt;
  begin
    if hist <> nil then
      for q := anchor to pos - 1 do
        Inc(hist[q shr REGION_SHIFT][f.src[q]])
    else
      PutSequence(w, f.src + anchor, pos - anchor, dist, len);
    anchor := pos + len;
    lastDist := dist;
  end;

begin
  FillChar(f.head^, SizeOf(UInt32) shl HASH_LOG, 0);
  anchor := 0;
  start := 0;
  inserted := 0;
  lastDist := 1;
  limit := f.n - SEARCH_TAIL;
{$ifdef SYLZ_C}
  useC := SylzUseAsm;
  extra[0] := p.seqBits;
  extra[1] := p.farBits;
  extra[2] := p.minFar;
{$else}
  useC := False;
{$endif}
  while start < limit do
  begin
    size := PARSE_WINDOW;
    if size > limit - start then
      size := limit - start;
    { the candidates, up to a match long enough to be taken as is }
    forcedLen := 0;
    forcedDist := 0;
{$ifdef SYLZ_C}
    if useC then
    begin
      size := sylzcw_cands(f, start, size, p.sufficient, @k.cands[0], @k.first[0], @k.count[0], @last);
      inserted := start + size;
      if last >= 0 then
      begin
        forcedLen := k.cands[last].len;
        forcedDist := k.cands[last].dist;
        Inc(inserted);
      end;
    end;
{$endif}
    total := 0;
    i := 0;
    while not useC and (i < size) do
    begin
      c := TreeInsert(f, start + i, @k.cands[total]);
      k.first[i] := Int32(total);
      k.count[i] := Int32(c);
      if (c > 0) and (k.cands[total + c - 1].len >= p.sufficient) then
      begin
        forcedLen := k.cands[total + c - 1].len;
        forcedDist := k.cands[total + c - 1].dist;
        inserted := start + i + 1;
        size := i;
        Break;
      end;
      Inc(total, c);
      Inc(i);
      inserted := start + i;
    end;

    k.nodes[0].cost := 0;
    k.nodes[0].ll := Int32(start - anchor);
    k.nodes[0].ml := 0;
    k.nodes[0].dist := Int32(lastDist);
    for i := 1 to size do
      k.nodes[i].cost := COST_NONE;
{$ifdef SYLZ_C}
    if useC then
      sylzcw_parse(@k.nodes[0], size, f.src + start, start, @k.cands[0], @k.first[0],
        @k.count[0], @prices[start shr REGION_SHIFT][0], @extra[0])
    else
{$endif}
    ParseWindow(k, f, start, size, prices[start shr REGION_SHIFT], p);

    npath := 0;
    j := size;
    while j > 0 do
      if k.nodes[j].ml = 0 then
        Dec(j)
      else
      begin
        s := @k.path[npath];
        s^.ml := k.nodes[j].ml;
        s^.dist := k.nodes[j].dist;
        Dec(j, s^.ml);
        s^.ll := Int32(j);   { here: where the match starts }
        Inc(npath);
      end;
    for i := npath - 1 downto 0 do
      Take(start + k.path[i].ll, k.path[i].ml, k.path[i].dist);
    Inc(start, size);

    if forcedLen > 0 then
    begin
      while (start + forcedLen < f.n)
            and (f.src[start + forcedLen] = f.src[start + forcedLen - forcedDist]) do
        Inc(forcedLen);
      Take(start, forcedLen, forcedDist);
      start := anchor;
      next := inserted;
      while next < start do
      begin
        if next >= limit then
          Break;
{$ifdef SYLZ_C}
        if useC then
          sylzcw_insert(f, next)
        else
{$endif}
        TreeInsert(f, next, nil);
        if next < start - FORCED_KEEP then
          Inc(next, FORCED_STEP)
        else
          Inc(next);
      end;
    end;
    if w.failed then
      Break;
  end;
  Result := anchor;
end;

{ v7: each region's literal prices from the literals counted in it. }
procedure LiteralPrices(hist: PHist; regions: SizeInt; prices: PPrices);
var
  r, i: SizeInt;
  len: array[0..255] of Byte;
  total, bits: UInt64;
begin
  for r := 0 to regions - 1 do
  begin
    total := 0;
    bits := 0;
    for i := 0 to 255 do
    begin
      Inc(total, hist[r][i]);
      prices[r][i] := 8;
    end;
    if total = 0 then
      Continue;
    HufLengths(@hist[r][0], @len[0]);
    for i := 0 to 255 do
      Inc(bits, UInt64(hist[r][i]) * len[i]);
    if bits * 100 > total * 8 * HUF_PAYS_PCT then
      Continue;   { they would stay raw }
    for i := 0 to 255 do
      if len[i] > 0 then
        prices[r][i] := len[i] + LIT_PENALTY
      else
        prices[r][i] := HUF_MAXBITS + 1 + LIT_PENALTY;
  end;
end;

{ ── encoder: the fast levels' parser ─────────────────────────────────────── }

{ Levels under 9: hash chains for the last 64 KiB, and for the whole window
  a table of a few positions by hash of minFar (8 at most) bytes, whose size
  does not grow with the window's. Each position's best match is the one
  with the highest rate * length - cost, and a match waits for a better one
  up to lazy bytes ahead. }
const
  FAST_HASHLOG = 16;
  FAST_TAIL    = 16;         { the last bytes start no match: what is read
                               and copied stays inside the input }
  FAST_MAXLEN  = 1 shl 20;   { so that scores fit in 32 bits }
  { in 1/8 bit }
  REP_COST  = 64;
  NEAR_COST = 192;
  LIT_COST  = 64;

type
  { Fixed field order: sylzcw.c reads it. }
  TFastState = record
    src: PByte;
    n, window: SizeInt;
    head: PUInt32;           { the last position + 1 of each 4-byte hash }
    chain: PUInt16;          { distance to the one before, 0: none }
    far: PUInt32;            { buckets of positions + 1, newest first }
    farLog, farWays, farStep, depth, lazy, accel, minFar, enough, farCost, rate: SizeInt;
    pos, anchor, rep, nextNear, nextFar: SizeInt;
    seq, seqEnd: PSeq;
    lit: PByte;
  end;

  TBest = record
    len, dist, score: SizeInt;   { len 0: none }
  end;

{$ifdef SYLZ_C}
function sylzcw_fast(var s: TFastState): Int32; cdecl; external name 'sylzcw_fast';
{$endif}

{ The common prefix of a and b, at most limit bytes, knowing len of them. }
function MatchLen(a, b: PByte; len, limit: SizeInt): SizeInt; inline;
begin
  while (len + 8 <= limit) and (PUInt64(a + len)^ = PUInt64(b + len)^) do
    Inc(len, 8);
  while (len < limit) and (a[len] = b[len]) do
    Inc(len);
  Result := len;
end;

function HashNear(p: PByte): SizeInt; inline;
begin
  Result := UInt32(Read32(p) * UInt32(2654435761)) shr (32 - FAST_HASHLOG);
end;

function Bucket(const s: TFastState; p: PByte): PUInt32; inline;
var
  v: UInt64;
begin
  v := PUInt64(p)^;
  if s.minFar < 8 then
    v := v shl (8 * (8 - s.minFar));
  Result := s.far + SizeInt((v * UInt64($9E3779B185EBCA87)) shr (64 - s.farLog)) * s.farWays;
end;

{ Every position before pos goes in the tables. }
procedure FastFill(var s: TFastState; pos: SizeInt);
var
  i, d, k: SizeInt;
  h, b: PUInt32;
begin
  i := s.nextNear;
  while i < pos do
  begin
    h := s.head + HashNear(s.src + i);
    d := i + 1 - SizeInt(h^);
    if (h^ = 0) or (d > 65535) then
      d := 0;
    s.chain[i and $FFFF] := UInt16(d);
    h^ := UInt32(i + 1);
    Inc(i);
  end;
  s.nextNear := i;
  i := s.nextFar;
  while i < pos do
  begin
    b := Bucket(s, s.src + i);
    for k := s.farWays - 1 downto 1 do
      b[k] := b[k - 1];
    b[0] := UInt32(i + 1);
    Inc(i, s.farStep);
  end;
  s.nextFar := i;
end;

procedure FastFind(var s: TFastState; pos: SizeInt; out b: TBest);
var
  cur: PByte;
  f: PUInt32;
  first: UInt32;
  limit, blen, at, l, d, sc, t, k: SizeInt;

  procedure Take; inline;
  begin
    if (b.len = 0) or (sc > b.score) then
    begin
      b.len := l;
      b.dist := d;
      b.score := sc;
    end;
  end;

begin
  cur := s.src + pos;
  limit := s.n - pos;
  if limit > FAST_MAXLEN then
    limit := FAST_MAXLEN;
  b.len := 0;
  b.dist := 0;
  b.score := 0;
  if (s.rep <= pos) and (PUInt16(cur)^ = PUInt16(cur - s.rep)^) then
  begin
    b.len := MatchLen(cur, cur - s.rep, 2, limit);
    b.dist := s.rep;
    b.score := s.rate * b.len - REP_COST;
    if b.len >= s.enough then
      Exit;
  end;
  FastFill(s, pos);
  first := Read32(cur);
  blen := 3;
  at := SizeInt(s.head[HashNear(cur)]) - 1;
  t := s.depth;
  while (t > 0) and (at >= 0) and (pos - at <= 65535) do
  begin
    { (at >= pos: put there while looking ahead) }
    if (at < pos) and (Read32(s.src + at + blen - 3) = Read32(cur + blen - 3))
       and (Read32(s.src + at) = first) then
    begin
      l := MatchLen(cur, s.src + at, 4, limit);
      if l > blen then
      begin
        blen := l;
        d := pos - at;
        sc := s.rate * l - NEAR_COST;
        Take;
        if (l >= s.enough) or (l + 1 >= limit) then
          Break;
      end;
    end;
    d := s.chain[at and $FFFF];
    if d = 0 then
      Break;
    Dec(at, d);
    Dec(t);
  end;
  f := Bucket(s, cur);
  for k := 0 to s.farWays - 1 do
  begin
    at := SizeInt(f[k]) - 1;
    d := pos - at;
    if (at < 0) or (d >= s.window) then
      Break;
    if (d <= 0) or (Read32(s.src + at) <> first) then
      Continue;
    l := MatchLen(cur, s.src + at, 4, limit);
    if (d > NEAR_MAX) and (l < s.minFar) then
      Continue;
    if d > NEAR_MAX then
      sc := s.rate * l - s.farCost
    else
      sc := s.rate * l - NEAR_COST;
    Take;
  end;
end;

{ The sequences from s.pos on. True: s.seq has no more room, call again. }
function FastParse(var s: TFastState): Boolean;
var
  pos, last, m, d, i: SizeInt;
  b, c: TBest;
begin
{$ifdef SYLZ_C}
  if SylzUseAsm then
    Exit(sylzcw_fast(s) <> 0);
{$endif}
  pos := s.pos;
  last := s.n - FAST_TAIL;
  while pos < last do
  begin
    if s.seq = s.seqEnd then
    begin
      s.pos := pos;
      Exit(True);
    end;
    FastFind(s, pos, b);
    if b.len = 0 then
    begin
      Inc(pos, 1 + (pos - s.anchor) shr s.accel);
      Continue;
    end;
    d := 1;
    while (d <= s.lazy) and (b.len < s.enough) and (pos + d < last) do
    begin
      FastFind(s, pos + d, c);
      if (c.len > 0) and (c.score + (s.rate - LIT_COST) * d > b.score) then
      begin
        b := c;
        Inc(pos, d);
        d := 0;
      end;
      Inc(d);
    end;
    m := pos - b.dist;
    while (pos > s.anchor) and (m > 0) and (s.src[pos - 1] = s.src[m - 1]) do
    begin
      Dec(pos);
      Dec(m);
      Inc(b.len);
    end;
    s.seq^.ll := pos - s.anchor;
    s.seq^.ml := b.len;
    s.seq^.dist := b.dist;
    Inc(s.seq);
    i := s.anchor;
    while i < pos do
    begin
      Copy16(s.lit + (i - s.anchor), s.src + i);
      Inc(i, 16);
    end;
    Inc(s.lit, pos - s.anchor);
    Inc(pos, b.len);
    s.anchor := pos;
    s.rep := b.dist;
  end;
  s.pos := pos;
  Result := False;
end;

{ ── the encoder's interface ──────────────────────────────────────────────── }

function SylzWinDefaults(winLog, level: Integer; entropy: Boolean): TSylzWinParams;
begin
  Result.winLog := winLog;
  Result.fast := level < 9;
  Result.entropy := entropy;
  if Result.fast then
  begin
    Result.lazy := 1;
    Result.accel := 8;
    Result.farStep := 1;
    Result.minFar := 8;
    Result.farBits := 38;
    Result.rate := 42;
    case level of
      8: begin Result.farWays := 8; Result.depth := 32; Result.lazy := 2; Result.sufficient := 128; Result.rate := 44; end;
      7: begin Result.farWays := 4; Result.depth := 8; Result.lazy := 2; Result.sufficient := 96; end;
      6: begin Result.farWays := 2; Result.depth := 4; Result.lazy := 2; Result.sufficient := 64; Result.accel := 7; end;
      5: begin Result.farWays := 1; Result.depth := 4; Result.sufficient := 48; Result.farBits := 40; Result.accel := 7; end;
    else
      Result.farWays := 1; Result.depth := 1; Result.sufficient := 48; Result.farBits := 40; Result.accel := 6;
      Result.farStep := 2;
    end;
    Result.maxLen := 0;
    Result.seqBits := 0;
    Exit;
  end;
  Result.farWays := 0;
  Result.farStep := 0;
  Result.lazy := 0;
  Result.accel := 0;
  Result.rate := 0;
  if level >= 10 then
  begin
    Result.depth := 64;
    Result.maxLen := 256;
    Result.sufficient := 256;
  end
  else
  begin
    Result.depth := 16;
    Result.maxLen := 128;
    Result.sufficient := 128;
  end;
  Result.minFar := 8;
  Result.farBits := 8;
  Result.seqBits := 4;
end;

procedure SylzWinCtxInit(out ctx: TSylzWinCtx);
begin
  FillChar(ctx, SizeOf(ctx), 0);
end;

procedure SylzWinCtxFree(var ctx: TSylzWinCtx);
begin
  FreeMem(ctx.buf);
  FreeMem(ctx.head);
  FreeMem(ctx.son);
  FreeMem(ctx.work);
  FreeMem(ctx.near);
  FreeMem(ctx.far);
  FreeMem(ctx.seqs);
  SylzWinCtxInit(ctx);
end;

{ The far table's size, by the window: 2^20 has 2^17 buckets, and past it
  they grow by half as much (more of them would leave the cache). }
function FarLog(log: Integer): Integer; inline;
begin
  if log <= 20 then
    Result := log - 3
  else
    Result := 17 + (log - 20) div 2;
end;

procedure FastTables(var ctx: TSylzWinCtx; log: Integer; const p: TSylzWinParams);
var
  size: SizeInt;
begin
  if ctx.near = nil then
    ctx.near := GetMem((SizeOf(UInt32) shl FAST_HASHLOG) + 65536 * SizeOf(UInt16));
  if ctx.seqs = nil then
    ctx.seqs := GetMem(CHUNK_SEQS * SizeOf(TSeq));
  size := (SizeInt(p.farWays) * SizeOf(UInt32)) shl FarLog(log);
  if ctx.farSize < size then
  begin
    FreeMem(ctx.far);
    ctx.far := nil;
    ctx.farSize := 0;
    ctx.far := GetMem(size);
    ctx.farSize := size;
  end;
end;

{ The block's sequences, by the fast parser. Returns where the last
  literals start. }
function FastBlock(var ctx: TSylzWinCtx; src: PByte; n: SizeInt; log: Integer;
  const p: TSylzWinParams; var w: TWriter): SizeInt;
var
  s: TFastState;
  more: Boolean;
begin
  s.src := src;
  s.n := n;
  s.window := SizeInt(1) shl log;
  s.head := ctx.near;
  s.chain := PUInt16(s.head + (1 shl FAST_HASHLOG));
  s.far := ctx.far;
  s.farLog := FarLog(log);
  s.farWays := p.farWays;
  s.farStep := p.farStep;
  s.depth := p.depth;
  s.lazy := p.lazy;
  s.accel := p.accel;
  s.minFar := p.minFar;
  s.enough := p.sufficient;
  s.farCost := 8 * p.farBits;
  s.rate := p.rate;
  FillChar(s.head^, SizeOf(UInt32) shl FAST_HASHLOG, 0);
  FillChar(s.far^, (s.farWays * SizeOf(UInt32)) shl s.farLog, 0);
  s.pos := 0;
  s.anchor := 0;
  s.rep := 1;
  s.nextNear := 0;
  s.nextFar := 0;
  s.lit := w.lit;
  repeat
    s.seq := w.seqs;
    s.seqEnd := w.seqs + CHUNK_SEQS;
    more := FastParse(s);
    w.seq := s.seq;
    w.lit := s.lit;
    if more then
      FlushChunk(w);
  until not more or w.failed;
  Result := s.anchor;
end;

function SylzWinCompress(var ctx: TSylzWinCtx; src: PByte; n: SizeInt; dst: PByte;
  cap: SizeInt; const p: TSylzWinParams): SizeInt;
var
  w: TWriter;
  f: TFinder;
  log, i: Integer;
  regions, size, tail: SizeInt;
  prices: PPrices;
  hist: PHist;
begin
  if (cap < 8) or (n < 0) or (n > EXT_LIMIT) then
    Exit(-1);
  { a tree no bigger than the block needs }
  log := p.winLog;
  if log > SYLZ_WIN_MAXLOG then
    log := SYLZ_WIN_MAXLOG;
  if log < SYLZ_WIN_MINLOG then
    log := SYLZ_WIN_MINLOG;
  while (log > SYLZ_WIN_MINLOG) and (SizeInt(1) shl (log - 1) >= n) do
    Dec(log);
  if p.fast then
    FastTables(ctx, log, p)
  else if (ctx.son = nil) or (ctx.sonLog < log) then
  begin
    { cleared first: GetMem may raise, and the context is used again }
    FreeMem(ctx.son);
    ctx.son := nil;
    ctx.sonLog := 0;
    ctx.son := GetMem(SizeInt(8) shl log);
    ctx.sonLog := log;
  end;
  if not p.fast then
  begin
    if ctx.head = nil then
      ctx.head := GetMem(SizeOf(UInt32) shl HASH_LOG);
    if ctx.work = nil then
      ctx.work := GetMem(SizeOf(TWork));
  end;
  { the literals (all of the input at most) and the offsets (3 bytes for 4
    at most) }
  size := n + SLACK + n div 4 * 3 + SLACK;
  if ctx.bufSize < size then
  begin
    FreeMem(ctx.buf);
    ctx.buf := nil;
    ctx.bufSize := 0;
    ctx.buf := GetMem(size);
    ctx.bufSize := size;
  end;

  f.src := src;
  f.n := n;
  f.head := ctx.head;
  f.son := ctx.son;
  f.window := SizeInt(1) shl log;
  f.mask := f.window - 1;
  f.depth := p.depth;
  f.maxLen := p.maxLen;

  w.dst := dst;
  w.p := dst + 8;
  w.oend := dst + cap;
  w.lits := ctx.buf;
  w.lit := w.lits;
  w.offs := w.lits + n + SLACK;
  w.off := w.offs;
  if p.fast then
    w.seqs := ctx.seqs
  else
    w.seqs := @PWork(ctx.work)^.seqs[0];
  w.seq := w.seqs;
  w.rep := 1;
  w.failed := False;
  Move(SYLZ_TOKENS4, w.table, SizeOf(w.table));
  BuildCodes(w.table, w.codes);

  if p.fast then
  begin
    tail := FastBlock(ctx, src, n, log, p, w);
    if w.failed then
      Exit(-1);
    Exit(FinishBlock(w, src + tail, n - tail, p.entropy));
  end;

  regions := (n shr REGION_SHIFT) + 1;
  prices := GetMem(regions * SizeOf(TPrices));
  for i := 0 to 256 * regions - 1 do
    PInt32(prices)[i] := 8;
  if p.entropy then
  begin
    { a first parse, priced by the bytes of each region, counts the literals
      whose code lengths price the second }
    hist := GetMem(regions * SizeOf(THist));
    FillChar(hist^, regions * SizeOf(THist), 0);
    for i := 0 to n - 1 do
      Inc(hist[i shr REGION_SHIFT][src[i]]);
    LiteralPrices(hist, regions, prices);
    FillChar(hist^, regions * SizeOf(THist), 0);
    tail := ParseBlock(PWork(ctx.work)^, f, p, prices, hist, w);
    for i := tail to n - 1 do
      Inc(hist[i shr REGION_SHIFT][src[i]]);
    LiteralPrices(hist, regions, prices);
    FreeMem(hist);
  end;
  tail := ParseBlock(PWork(ctx.work)^, f, p, prices, nil, w);
  FreeMem(prices);
  if w.failed then
    Exit(-1);
  Result := FinishBlock(w, src + tail, n - tail, p.entropy);
end;

end.
