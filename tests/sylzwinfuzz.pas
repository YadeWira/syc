{ sylzwinfuzz — sylzfuzz for sylz formats v6 and v7 (sylzwin.pas).

  Usage: sylzwinfuzz [-s SEED] [-d DIR COUNT] [ITERATIONS] [SAMPLE-FILE...]

  Every buffer sits flush against a PROT_NONE guard page. Blocks of any
  size and parameters go there and back; into a buffer of any size the
  encoder must fit or say no; damaged and cut blocks must be refused or
  decode within bounds. -d writes the first COUNT blocks to DIR as
  NAME.orig and NAME.0.blk, for tools/sylz_ref.py --check. }
program sylzwinfuzz;

{$mode objfpc}{$H+}

uses
  BaseUnix, SysUtils, Classes, sylz, sylzhuf, sylzwin;

const
  PAGE = 16384;   { a multiple of every target's page (Apple arm64: 16 KiB) }

type
  { n usable bytes ending exactly at a guard page }
  TGuarded = record
    base: Pointer;
    total: SizeUInt;
    p: PByte;
  end;

function GuardedAlloc(n: SizeInt): TGuarded;
var
  body: SizeUInt;
begin
  body := (SizeUInt(n) + PAGE - 1) div PAGE * PAGE;
  if body = 0 then
    body := PAGE;
  Result.total := body + PAGE;
  Result.base := fpmmap(nil, Result.total, PROT_READ or PROT_WRITE,
    MAP_PRIVATE or MAP_ANONYMOUS, -1, 0);
  if Result.base = MAP_FAILED then
  begin
    WriteLn(StdErr, 'mmap failed');
    Halt(2);
  end;
  fpmprotect(PByte(Result.base) + body, PAGE, PROT_NONE);
  Result.p := PByte(Result.base) + body - SizeUInt(n);
end;

procedure GuardedFree(var g: TGuarded);
begin
  fpmunmap(g.base, g.total);
end;

var
  samples: array of TBytes;
  ctx: TSylzWinCtx;
  dctx: TSylzWinDCtx;
  rng: UInt64 = UInt64($9E3779B97F4A7C15);
  roundtrips: Int64 = 0;
  damaged: Int64 = 0;
  accepted: Int64 = 0;
  dumpDir: string = '';
  dumpLeft: Integer = 0;

function Rand: UInt32;
begin
  { xorshift64* }
  rng := rng xor (rng shr 12);
  rng := rng xor (rng shl 25);
  rng := rng xor (rng shr 27);
  Result := UInt32((rng * UInt64(2685821657736338717)) shr 32);
end;

function RandBelow(n: UInt32): UInt32;
begin
  if n = 0 then
    Exit(0);
  Result := Rand mod n;
end;

procedure LoadSample(const path: string);
var
  fs: TFileStream;
  i: Integer;
begin
  fs := TFileStream.Create(path, fmOpenRead or fmShareDenyWrite);
  try
    i := Length(samples);
    SetLength(samples, i + 1);
    SetLength(samples[i], fs.Size);
    if fs.Size > 0 then
      fs.ReadBuffer(samples[i][0], fs.Size);
  finally
    fs.Free;
  end;
end;

function Min(a, b: SizeInt): SizeInt; inline;
begin
  if a < b then Result := a else Result := b;
end;

{ Fills buf with one of several kinds of data. }
procedure MakeInput(buf: PByte; n: SizeInt);
var
  kind, i, period: SizeInt;
  s: TBytes;
  start: SizeInt = 0;
  alphabet: UInt32;
begin
  if Length(samples) > 0 then
    kind := RandBelow(7)
  else
    kind := RandBelow(6);
  case kind of
    0: { random }
      for i := 0 to n - 1 do
        buf[i] := Byte(Rand);
    1: { small alphabet: many short matches }
      begin
        alphabet := 2 + RandBelow(6);
        for i := 0 to n - 1 do
          buf[i] := Byte(RandBelow(alphabet));
      end;
    2: { periodic: overlapping matches at every small offset }
      begin
        period := 1 + RandBelow(20);
        for i := 0 to n - 1 do
          if i < period then
            buf[i] := Byte(Rand)
          else
            buf[i] := buf[i - period];
      end;
    3: { long runs }
      begin
        i := 0;
        while i < n do
        begin
          period := 1 + RandBelow(600);
          FillChar(buf[i], Min(period, n - i), Byte(Rand));
          Inc(i, period);
        end;
      end;
    4: { copies of earlier stretches with noise: long and far matches }
      for i := 0 to n - 1 do
        if (i > 64) and (RandBelow(100) < 97) then
          buf[i] := buf[i - 1 - SizeInt(RandBelow(Min(i - 1, 70000)))]
        else
          buf[i] := Byte(Rand);
    5: { skewed bytes with few matches, and a stretch of them repeated:
         literal runs longer than a Huffman chunk, coded }
      begin
        for i := 0 to n - 1 do
          buf[i] := Byte(Rand and Rand and Rand);
        if n > 3000 then
          Move(buf[0], buf[n div 2], 1 + RandBelow(1000));
      end;
  else { slice of a real file }
    s := samples[RandBelow(Length(samples))];
    if Length(s) = 0 then
      FillChar(buf^, n, 0)
    else
      for i := 0 to n - 1 do
      begin
        if i = 0 then
          start := RandBelow(Length(s));
        buf[i] := s[(start + i) mod Length(s)];
      end;
  end;
end;

procedure Fail(const what: string; n: SizeInt);
begin
  WriteLn(StdErr, 'FAIL: ', what, ' (n=', n, ' rng=', rng, ')');
  Halt(1);
end;

{ Pieces of the input repeated from anywhere before them: far matches. }
procedure AddFar(buf: PByte; n: SizeInt);
var
  i, len, at, from: SizeInt;
begin
  if n < 100 then
    Exit;
  for i := 1 to 1 + RandBelow(400) do
  begin
    len := 4 + RandBelow(1 + RandBelow(300));
    at := RandBelow(n);
    if at + len > n then
      Continue;
    from := RandBelow(at + 1);
    Move(buf[from], buf[at], len);
  end;
end;

procedure Dump(src: PByte; n: SizeInt; blk: PByte; size: SizeInt);
var
  f: TFileStream;
  name: string;
begin
  Dec(dumpLeft);
  name := Format('%s/%4.4d', [dumpDir, dumpLeft]);
  f := TFileStream.Create(name + '.orig', fmCreate);
  f.WriteBuffer(src^, n);
  f.Free;
  f := TFileStream.Create(name + '.0.blk', fmCreate);
  f.WriteBuffer(blk^, size);
  f.Free;
end;

procedure OneCase;
var
  n, cap, size, r, i, flips, cut: SizeInt;
  input, comp, back, bad, other: TGuarded;
  p: TSylzWinParams;
begin
  case RandBelow(5) of
    0: n := RandBelow(64);
    1: n := RandBelow(5000);
    2: n := RandBelow(140000);
  else
    n := 65000 + RandBelow(700000);
  end;
  input := GuardedAlloc(n);
  MakeInput(input.p, n);
  if RandBelow(3) > 0 then
    AddFar(input.p, n);
  p := SylzWinDefaults(16 + RandBelow(6), 10, RandBelow(2) = 0);
  p.depth := 1 + RandBelow(40);
  p.minFar := 4 + RandBelow(8);
  p.farBits := RandBelow(12);
  p.seqBits := RandBelow(8);
  p.maxLen := 16 + RandBelow(600);
  p.sufficient := 16 + RandBelow(p.maxLen - 15);
  { the fast levels' parser, with more than syc asks of it }
  p.fast := RandBelow(2) = 0;
  p.farWays := 1 + RandBelow(9);
  p.farStep := 1 + RandBelow(3);
  p.lazy := RandBelow(5);
  p.accel := 3 + RandBelow(7);
  p.rate := 30 + RandBelow(30);
  if p.fast then
    p.farBits := 20 + RandBelow(40);

  { room for any block, or not }
  cap := SylzBound(n) + 1024;
  comp := GuardedAlloc(cap);
  size := SylzWinCompress(ctx, input.p, n, comp.p, cap, p);
  if size < 0 then
    Fail('does not fit in SylzBound + 1024', n);
  { the C and Pascal encoders write the same bytes }
  bad := GuardedAlloc(cap);
  SylzUseAsm := not SylzUseAsm;
  r := SylzWinCompress(ctx, input.p, n, bad.p, cap, p);
  SylzUseAsm := not SylzUseAsm;
  if (r <> size) or (CompareByte(bad.p^, comp.p^, size) <> 0) then
    Fail('C and Pascal encoders disagree', n);
  GuardedFree(bad);
  SylzUseAsm := RandBelow(2) = 0;
  i := RandBelow(size + size div 8 + 2);
  bad := GuardedAlloc(i);
  r := SylzWinCompress(ctx, input.p, n, bad.p, i, p);
  if (r <> -1) and ((r <> size) or (CompareByte(bad.p^, comp.p^, size) <> 0)) then
    { with less room the literals may stay raw }
    if not (p.entropy and (r > 0) and (r <= i)) then
      Fail('another block in a smaller buffer', n);
  if r > 0 then
  begin
    back := GuardedAlloc(n);
    if (SylzWinDecompress(dctx, bad.p, r, back.p, n) <> n)
       or ((n > 0) and (CompareByte(input.p^, back.p^, n) <> 0)) then
      Fail('roundtrip mismatch in a smaller buffer', n);
    GuardedFree(back);
  end;
  GuardedFree(bad);

  bad := GuardedAlloc(size);
  Move(comp.p^, bad.p^, size);
  back := GuardedAlloc(n);
  if (SylzWinDecompress(dctx, bad.p, size, back.p, n) <> n)
     or ((n > 0) and (CompareByte(input.p^, back.p^, n) <> 0)) then
    Fail('roundtrip mismatch', n);
  if not (SylzWinFormat(bad.p, size) in [6, 7]) then
    Fail('SylzWinFormat', n);
  if (SylzWinFormat(bad.p, size) = 7) and not p.entropy then
    Fail('v7 not asked for', n);
  Inc(roundtrips);
  if dumpLeft > 0 then
    Dump(input.p, n, bad.p, size);

  { damaged }
  other := GuardedAlloc(n);
  for i := 1 to 8 do
  begin
    Move(comp.p^, bad.p^, size);
    for flips := 0 to RandBelow(4) do
      case RandBelow(3) of
        0: bad.p[RandBelow(size)] := Byte(Rand);
        1: bad.p[RandBelow(Min(size, 900))] := Byte(Rand);
      else
        bad.p[RandBelow(size)] := bad.p[RandBelow(size)] xor (1 shl RandBelow(8));
      end;
    r := SylzWinDecompress(dctx, bad.p, size, back.p, n);
    { every decoder says the same }
    SylzUseAsm := not SylzUseAsm;
    if (SylzWinDecompress(dctx, bad.p, size, other.p, n) <> r)
       or ((r = n) and (n > 0) and (CompareByte(back.p^, other.p^, n) <> 0)) then
      Fail('C and Pascal decoders disagree on a damaged block', n);
    if (r <> -1) and (r <> n) then
      Fail('a damaged block gives another length', n);
    Inc(accepted, Ord(r = n));
    Inc(damaged);
  end;
  GuardedFree(bad);
  GuardedFree(other);

  { cut: refused }
  for i := 0 to 19 do
  begin
    cut := i;
    if i > 12 then
      cut := RandBelow(size);
    if cut >= size then
      Continue;
    bad := GuardedAlloc(cut);
    Move(comp.p^, bad.p^, cut);
    if SylzWinDecompress(dctx, bad.p, cut, back.p, n) <> -1 then
      Fail('cut block accepted', n);
    GuardedFree(bad);
    Inc(damaged);
  end;
  GuardedFree(back);
  { a byte less, and a byte more, of output }
  if n > 0 then
  begin
    back := GuardedAlloc(n - 1);
    if SylzWinDecompress(dctx, comp.p, size, back.p, n - 1) <> -1 then
      Fail('short output accepted', n);
    GuardedFree(back);
  end;
  back := GuardedAlloc(n + 1);
  if SylzWinDecompress(dctx, comp.p, size, back.p, n + 1) <> -1 then
    Fail('long output accepted', n);
  GuardedFree(back);
  { the v4/v5 decoder refuses it }
  back := GuardedAlloc(n);
  if SylzDecompress(comp.p, size, back.p, n) <> -1 then
    Fail('taken by the v4/v5 decoder', n);
  GuardedFree(back);
  GuardedFree(comp);
  GuardedFree(input);
end;

var
  i, iterations: Integer;
begin
  iterations := 300;
  i := 1;
  while i <= ParamCount do
  begin
    if ParamStr(i) = '-s' then
    begin
      Inc(i);
      rng := rng xor (UInt64(StrToInt(ParamStr(i))) * UInt64($D1B54A32D192ED03));
    end
    else if ParamStr(i) = '-d' then
    begin
      dumpDir := ParamStr(i + 1);
      dumpLeft := StrToInt(ParamStr(i + 2));
      Inc(i, 2);
    end
    else if StrToIntDef(ParamStr(i), -1) > 0 then
      iterations := StrToInt(ParamStr(i))
    else
      LoadSample(ParamStr(i));
    Inc(i);
  end;
  SylzWinCtxInit(ctx);
  SylzWinDCtxInit(dctx);
  for i := 1 to iterations do
    OneCase;
  SylzWinCtxFree(ctx);
  SylzWinDCtxFree(dctx);
  WriteLn(Format('ok: %d roundtrips, %d damaged or cut (%d decoded all the same)',
    [roundtrips, damaged, accepted]));
end.
