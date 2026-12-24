{ sylzwin (formats v6 and v7) on files: sylzwintest [-b BLOCKLOG] [-w WINLOG]
  [-l LEVEL] [-ec] [-n] [-r ROUNDS] [-seq BITS] [-far BITS] [-minfar N] [-pascal] FILE...: compresses each in blocks, decodes them back and
  prints size and speeds; -n: once each way, for a quick check. }
program sylzwintest;

{$mode objfpc}{$H+}
{$pointermath on}

uses
  {$ifdef LINUX}Linux, UnixType,{$endif} SysUtils, Math, sylz, sylzhuf, sylzwin;

var
  blockLog: Integer = 22;
  winLog: Integer = 20;
  level: Integer = 10;
  ec: Boolean = False;
  rounds: Integer = 9;
  seqBits: Integer = -1;
  farBits: Integer = -1;
  minFar: Integer = -1;

{ nanoseconds }
function Now64: Int64;
{$ifdef LINUX}
var
  t: TTimeSpec;
begin
  clock_gettime(CLOCK_MONOTONIC, @t);
  Result := Int64(t.tv_sec) * 1000000000 + t.tv_nsec;
end;
{$else}
begin
  Result := Int64(GetTickCount64) * 1000000;
end;
{$endif}

function LoadFile(const name: string): TBytes;
var
  f: THandle;
  n: Int64;
begin
  f := FileOpen(name, fmOpenRead or fmShareDenyNone);
  if f = THandle(-1) then
    raise Exception.Create('cannot open ' + name);
  n := FileSeek(f, Int64(0), fsFromEnd);
  FileSeek(f, Int64(0), fsFromBeginning);
  SetLength(Result, n);
  if (n > 0) and (FileRead(f, Result[0], n) <> n) then
    raise Exception.Create('cannot read ' + name);
  FileClose(f);
end;

procedure Run(const name: string);
var
  src, comp, back: TBytes;
  sizes: array of SizeInt;
  ctx: TSylzWinCtx;
  dctx: TSylzWinDCtx;
  p: TSylzWinParams;
  block, n, at, c, r, total, i, round: SizeInt;
  t, tc, td: Int64;
begin
  src := LoadFile(name);
  n := Length(src);
  block := SizeInt(1) shl blockLog;
  SetLength(sizes, (n + block - 1) div block);
  SetLength(comp, SylzBound(block) + 16);
  p := SylzWinDefaults(winLog, level, ec);
  if seqBits >= 0 then
    p.seqBits := seqBits;
  if farBits >= 0 then
    p.farBits := farBits;
  if minFar >= 0 then
    p.minFar := minFar;
  SylzWinCtxInit(ctx);
  SylzWinDCtxInit(dctx);
  SetLength(comp, n + n div 100 + 1000 * (Length(sizes) + 1));
  t := Now64;
  total := 0;
  for i := 0 to High(sizes) do
  begin
    at := i * block;
    c := Min(block, n - at);
    r := SylzWinCompress(ctx, @src[at], c, @comp[total], Length(comp) - total, p);
    if r < 0 then
      raise Exception.CreateFmt('%s: block %d does not fit', [name, i]);
    sizes[i] := r;
    Inc(total, r);
  end;
  tc := Now64 - t;
  SetLength(back, n);
  td := High(Int64);
  for round := 1 to rounds do
  begin
    t := Now64;
    r := 0;
    for i := 0 to High(sizes) do
    begin
      at := i * block;
      c := Min(block, n - at);
      if SylzWinDecompress(dctx, @comp[r], sizes[i], @back[at], c) <> c then
        raise Exception.CreateFmt('%s: block %d does not decode', [name, i]);
      Inc(r, sizes[i]);
    end;
    td := Min(td, Now64 - t);
  end;
  if (n > 0) and (CompareByte(src[0], back[0], n) <> 0) then
    raise Exception.Create(name + ': decodes to other bytes');
  WriteLn(Format('%-16s %11d -> %11d %7.3f%%  c %.1f MB/s  d %.0f MB/s',
    [ExtractFileName(name), n, total, 100 * total / Max(n, 1),
     n * 1000 / Max(tc, 1), n * 1000 / Max(td, 1)]));
  SylzWinCtxFree(ctx);
  SylzWinDCtxFree(dctx);
end;

var
  i: Integer;
begin
  i := 1;
  while i <= ParamCount do
  begin
    case ParamStr(i) of
      '-b': begin Inc(i); blockLog := StrToInt(ParamStr(i)); end;
      '-w': begin Inc(i); winLog := StrToInt(ParamStr(i)); end;
      '-l': begin Inc(i); level := StrToInt(ParamStr(i)); end;
      '-ec': ec := True;
      '-n': rounds := 1;
      '-r': begin Inc(i); rounds := StrToInt(ParamStr(i)); end;
      '-seq': begin Inc(i); seqBits := StrToInt(ParamStr(i)); end;
      '-far': begin Inc(i); farBits := StrToInt(ParamStr(i)); end;
      '-minfar': begin Inc(i); minFar := StrToInt(ParamStr(i)); end;
      '-pascal': begin SylzUseAsm := False; HufUseAsm := False; end;
    else
      try
        Run(ParamStr(i));
      except
        on e: Exception do
        begin
          WriteLn(StdErr, 'FAIL ', e.Message);
          Halt(1);
        end;
      end;
    end;
    Inc(i);
  end;
end.
