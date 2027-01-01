{ syccodec — one block in, one block out, whatever its sylz format: v2 to v5
  (sylz.pas), and v6 and v7, those with a window over 64 KiB (sylzwin.pas).
  What the containers (.sylz, .syc) and the benchmark call. }
unit syccodec;

{$mode objfpc}{$H+}
{$pointermath on}

interface

uses
  sylz, sylzwin;

const
  { the containers' codec byte. A reader refuses one it does not know: syc
    before 1.1.0 says "codec 3 not supported". }
  CODEC_SYLZ  = 1;     { blocks of formats v2 and v3 }
  CODEC_SYLZ4 = 2;     { v2 to v5 (syc 0.7.0-; 0.6.0 wrote an earlier layout
                         of v4/v5, which is not read) }
  CODEC_SYLZW = 3;     { v2 to v7 (syc 1.1.0-) }

  { flags: sylz.pas's SYLZ_ENTROPY and SYLZ_V4, and in these bits the
    window's log2, 0 for the 64 KiB of the formats up to v5 }
  WINDOW_SHIFT = 8;
  WINDOW_MASK  = 31 shl WINDOW_SHIFT;
  { the levels a window works with, and the one it takes when none is given }
  WINDOW_MINLEVEL = 4;
  WINDOW_LEVEL    = 9;

type
  { Kept between calls, one per thread. }
  TCodecCtx = record
    base: TSylzCtx;
    win: TSylzWinCtx;
  end;
  TCodecDCtx = record
    base: TSylzDCtx;
    win: TSylzWinDCtx;
  end;

procedure CodecCtxInit(out ctx: TCodecCtx);
procedure CodecCtxFree(var ctx: TCodecCtx);
procedure CodecDCtxInit(out ctx: TCodecDCtx);
procedure CodecDCtxFree(var ctx: TCodecDCtx);

function CodecWindow(flags: Integer): Integer; inline;
{ The codec byte of what these flags write. }
function CodecOf(flags: Integer): Byte;
function CodecKnown(codec: Byte): Boolean;

{ SylzCompressEx for any flags. A block where a window is no use (64 KiB and
  under) or whose v6 form does not fit is written in v4 or v5. }
function CodecCompress(var ctx: TCodecCtx; src: PByte; n: SizeInt; dst: PByte;
  cap: SizeInt; level, flags: Integer): SizeInt;
{ A block of any format into exactly dstLen bytes: dstLen, or -1. }
function CodecDecompress(var ctx: TCodecDCtx; src: PByte; n: SizeInt; dst: PByte;
  dstLen: SizeInt): SizeInt;
function CodecDecompressOnce(src: PByte; n: SizeInt; dst: PByte; dstLen: SizeInt): SizeInt;

{ The format of the block at src, 2 .. 7, by its first 4 bytes; 0: fewer. }
function CodecBlockFormat(src: PByte; n: SizeInt): Integer;
{ The format these flags ask for. }
function CodecFlagsFormat(flags: Integer): Integer;

implementation

procedure CodecCtxInit(out ctx: TCodecCtx);
begin
  SylzCtxInit(ctx.base);
  SylzWinCtxInit(ctx.win);
end;

procedure CodecCtxFree(var ctx: TCodecCtx);
begin
  SylzCtxFree(ctx.base);
  SylzWinCtxFree(ctx.win);
end;

procedure CodecDCtxInit(out ctx: TCodecDCtx);
begin
  SylzDCtxInit(ctx.base);
  SylzWinDCtxInit(ctx.win);
end;

procedure CodecDCtxFree(var ctx: TCodecDCtx);
begin
  SylzDCtxFree(ctx.base);
  SylzWinDCtxFree(ctx.win);
end;

function CodecWindow(flags: Integer): Integer;
begin
  Result := (flags and WINDOW_MASK) shr WINDOW_SHIFT;
end;

function CodecOf(flags: Integer): Byte;
begin
  if CodecWindow(flags) > 0 then
    Result := CODEC_SYLZW
  else if flags and SYLZ_V4 <> 0 then
    Result := CODEC_SYLZ4
  else
    Result := CODEC_SYLZ;
end;

function CodecKnown(codec: Byte): Boolean;
begin
  Result := codec in [CODEC_SYLZ, CODEC_SYLZ4, CODEC_SYLZW];
end;

function CodecCompress(var ctx: TCodecCtx; src: PByte; n: SizeInt; dst: PByte;
  cap: SizeInt; level, flags: Integer): SizeInt;
var
  window: Integer;
begin
  window := CodecWindow(flags);
  flags := flags and not WINDOW_MASK;
  if (window > 0) and (n >= SYLZ_WIN_MINBLOCK) then
  begin
    Result := SylzWinCompress(ctx.win, src, n, dst, cap,
      SylzWinDefaults(window, level, flags and SYLZ_ENTROPY <> 0));
    if Result >= 0 then
      Exit;
  end;
  Result := SylzCompressEx(ctx.base, src, n, dst, cap, level, flags);
end;

function CodecDecompress(var ctx: TCodecDCtx; src: PByte; n: SizeInt; dst: PByte;
  dstLen: SizeInt): SizeInt;
begin
  if SylzWinFormat(src, n) <> 0 then
    Result := SylzWinDecompress(ctx.win, src, n, dst, dstLen)
  else
    Result := SylzDecompressCtx(ctx.base, src, n, dst, dstLen);
end;

function CodecDecompressOnce(src: PByte; n: SizeInt; dst: PByte; dstLen: SizeInt): SizeInt;
var
  ctx: TCodecDCtx;
begin
  CodecDCtxInit(ctx);
  Result := CodecDecompress(ctx, src, n, dst, dstLen);
  CodecDCtxFree(ctx);
end;

function CodecBlockFormat(src: PByte; n: SizeInt): Integer;
begin
  Result := SylzWinFormat(src, n);
  if Result = 0 then
    Result := SylzBlockFormat(src, n);
end;

function CodecFlagsFormat(flags: Integer): Integer;
begin
  Result := SylzFlagsFormat(flags and not WINDOW_MASK);
  if CodecWindow(flags) > 0 then
    Inc(Result, 2);
end;

end.
