{ sylzwin (formats v6 and v7) on files: sylzwintest [-b BLOCKLOG] [-w WINLOG]
  [-ec] [-n] FILE...: compresses each in blocks, decodes them back and
  prints size and speeds; -n: once each way, for a quick check. }
program sylzwintest;

{$mode objfpc}{$H+}
{$pointermath on}

uses
  SysUtils, Math, sylz, sylzhuf, sylzwin;

var
  blockLog: Integer = 22;
  winLog: Integer = 20;
  ec: Boolean = False;
  rounds: Integer = 5;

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
  t, tc, td: QWord;
begin
  src := LoadFile(name);
  n := Length(src);
  block := SizeInt(1) shl blockLog;
  SetLength(sizes, (n + block - 1) div block);
  SetLength(comp, SylzBound(block) + 16);
  p := SylzWinDefaults(winLog, ec);
  SylzWinCtxInit(ctx);
  SylzWinDCtxInit(dctx);
  SetLength(comp, n + n div 100 + 1000 * (Length(sizes) + 1));
  t := GetTickCount64;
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
  tc := GetTickCount64 - t;
  SetLength(back, n);
  td := High(QWord);
  for round := 1 to rounds do
  begin
    t := GetTickCount64;
    r := 0;
    for i := 0 to High(sizes) do
    begin
      at := i * block;
      c := Min(block, n - at);
      if SylzWinDecompress(dctx, @comp[r], sizes[i], @back[at], c) <> c then
        raise Exception.CreateFmt('%s: block %d does not decode', [name, i]);
      Inc(r, sizes[i]);
    end;
    td := Min(td, GetTickCount64 - t);
  end;
  if (n > 0) and (CompareByte(src[0], back[0], n) <> 0) then
    raise Exception.Create(name + ': decodes to other bytes');
  WriteLn(Format('%-16s %11d -> %11d %7.3f%%  c %.1f MB/s  d %.0f MB/s',
    [ExtractFileName(name), n, total, 100 * total / Max(n, 1),
     n / 1000 / Max(tc, 1), n / 1000 / Max(td, 1)]));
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
      '-ec': ec := True;
      '-n': rounds := 1;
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
