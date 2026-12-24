{ oomtest — the codecs' contexts when memory runs out. Compresses and
  decompresses a small block and then a bigger one with the same context,
  once for each allocation they make, with that one failing (EOutOfMemory);
  then uses the context again, which must give the same bytes, and frees
  it. Freed memory is kept, filled with a pattern: a second FreeMem of it,
  or a write to it, is a failure. Every format and level.
  Usage: oomtest }
program oomtest;

{$mode objfpc}{$H+}
{$pointermath on}

uses
  SysUtils, sylz, syccodec;

const
  MAXBLOCKS = 4096;
  DEAD = $D5;
  SMALL = 3000;
  BIG = 200000;

type
  TBlock = record
    p: PByte;
    size: PtrUInt;
    dead: Boolean;
  end;

var
  old, mine: TMemoryManager;
  tracking: Boolean = False;
  blocks: array[0..MAXBLOCKS - 1] of TBlock;
  nBlocks: Integer = 0;
  countdown: Integer = -1;   { allocations until the one that fails; -1: none }
  doubleFree: Boolean = False;

function MyGetMem(size: PtrUInt): Pointer;
begin
  if tracking and (countdown >= 0) then
  begin
    if countdown = 0 then
    begin
      countdown := -1;
      tracking := False;   { the exception's own memory }
      raise EOutOfMemory.Create('oomtest');
    end;
    Dec(countdown);
  end;
  Result := old.GetMem(size);
  if tracking then
  begin
    if nBlocks = MAXBLOCKS then
    begin
      WriteLn('FAIL: too many allocations');
      Halt(1);
    end;
    blocks[nBlocks].p := Result;
    blocks[nBlocks].size := size;
    blocks[nBlocks].dead := False;
    Inc(nBlocks);
  end;
end;

function MyFreeMem(p: Pointer): PtrUInt;
var
  i: Integer;
begin
  if p <> nil then
    for i := 0 to nBlocks - 1 do
      if blocks[i].p = p then
      begin
        if blocks[i].dead then
          doubleFree := True
        else
          FillChar(p^, blocks[i].size, DEAD);
        blocks[i].dead := True;
        Exit(blocks[i].size);
      end;
  Result := old.FreeMem(p);
end;

{ Gives everything back; false: written after its FreeMem, or not freed. }
function Settle(out leaked: Boolean): Boolean;
var
  i: Integer;
  k: PtrUInt;
begin
  Result := True;
  leaked := False;
  for i := 0 to nBlocks - 1 do
  begin
    if blocks[i].dead then
    begin
      for k := 0 to blocks[i].size - 1 do
        if blocks[i].p[k] <> DEAD then
          Result := False;
    end
    else
      leaked := True;
    old.FreeMem(blocks[i].p);
  end;
  nBlocks := 0;
end;

var
  data, back, packed_: PByte;
  ref: array[0..1] of PByte;
  refLen: array[0..1] of SizeInt;
  cap: SizeInt;
  fails, cases: Integer;

procedure Bad(const what: string; flags, level, k: Integer);
begin
  WriteLn(Format('FAIL: %s: flags %d, level %d, allocation %d', [what, flags, level, k]));
  Inc(fails);
end;

function SizeOfCase(i: Integer): SizeInt;
begin
  if i = 0 then
    Result := SMALL
  else
    Result := BIG;
end;

{ False: allocation k was never reached, so there are no more. }
function OneCase(flags, level, k: Integer; decompress: Boolean): Boolean;
var
  c: TCodecCtx;
  d: TCodecDCtx;
  i, pass: Integer;
  n, r: SizeInt;
  raised, leaked, same: Boolean;
begin
  raised := False;
  doubleFree := False;
  CodecCtxInit(c);
  CodecDCtxInit(d);
  countdown := k;
  for pass := 0 to 1 do
  begin
    for i := 0 to 1 do
    begin
      n := SizeOfCase(i);
      tracking := True;
      try
        if decompress then
        begin
          r := CodecDecompress(d, ref[i], refLen[i], back, n);
          same := (r = n) and (CompareByte(back^, data^, n) = 0);
        end
        else
        begin
          r := CodecCompress(c, data, n, packed_, cap, level, flags);
          same := (r = refLen[i]) and (CompareByte(packed_^, ref[i]^, r) = 0);
        end;
        tracking := False;
        if not same then
          Bad('another result', flags, level, k);
      except
        on E: EOutOfMemory do
          raised := True;
      end;
      tracking := False;
    end;
    countdown := -1;
  end;
  tracking := True;
  CodecCtxFree(c);
  CodecDCtxFree(d);
  tracking := False;
  if doubleFree then
    Bad('freed twice', flags, level, k);
  if not Settle(leaked) then
    Bad('written after it was freed', flags, level, k);
  if leaked and not raised then
    Bad('not freed', flags, level, k);
  Inc(cases);
  Result := raised;
end;

var
  ctx: TCodecCtx;
  base, w, flags, level, minLevel, i, k: Integer;
  x: UInt32;
begin
  data := GetMem(BIG);
  back := GetMem(BIG);
  cap := SylzBound(BIG) + 64;
  packed_ := GetMem(cap);
  ref[0] := GetMem(cap);
  ref[1] := GetMem(cap);
  { skewed bytes (Huffman codes pay), with repeats near and far }
  x := 1;
  for i := 0 to BIG - 1 do
  begin
    x := x * 1664525 + 1013904223;
    if (i > 100000) and ((i shr 6) and 3 <> 0) then
      data[i] := data[i - 90000]
    else if (i > 700) and ((i shr 5) and 3 = 0) then
      data[i] := data[i - 640]
    else
      data[i] := (x shr 24) and (x shr 16) and 63 + 32;
  end;
  GetMemoryManager(old);
  mine := old;
  mine.GetMem := @MyGetMem;
  mine.FreeMem := @MyFreeMem;
  SetMemoryManager(mine);

  fails := 0;
  cases := 0;
  for w := 0 to 1 do
    for base := 0 to 3 do
    begin
      flags := base;
      minLevel := SYLZ_MINLEVEL;
      if w = 1 then
      begin
        if base and SYLZ_V4 = 0 then
          Continue;
        flags := flags or (20 shl WINDOW_SHIFT);
        minLevel := WINDOW_MINLEVEL;
      end;
      for level := minLevel to SYLZ_MAXLEVEL do
      begin
        for i := 0 to 1 do
        begin
          CodecCtxInit(ctx);
          refLen[i] := CodecCompress(ctx, data, SizeOfCase(i), ref[i], cap, level, flags);
          CodecCtxFree(ctx);
          if refLen[i] <= 0 then
            Bad('no reference block', flags, level, i);
        end;
        k := 0;
        while OneCase(flags, level, k, False) do
          Inc(k);
        if k = 0 then
          Bad('no allocation to fail', flags, level, 0);
        k := 0;
        while OneCase(flags, level, k, True) do
          Inc(k);
      end;
    end;
  SetMemoryManager(old);
  if fails > 0 then
  begin
    WriteLn('oomtest: ', fails, ' failures in ', cases, ' cases');
    Halt(1);
  end;
  WriteLn('ok: ', cases, ' cases');
end.
