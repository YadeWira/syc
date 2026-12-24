{ sycblocks — what syc's commands share: CRC-32, the errors and their exit
  codes, small stream helpers, and the pipeline that compresses or
  decompresses blocks N at a time. }
unit sycblocks;

{$mode objfpc}{$H+}

interface

uses
  {$ifdef windows}Windows,{$endif}
  {$ifdef unix}termio,{$endif}
  {$ifdef unix}BaseUnix,{$endif}
  SysUtils, Classes, Math, sylz, syccodec, sycui, sycfs;

const
  MAX_BLOCK   = 512 shl 20;
  MAX_THREADS = 64;
  TMP_SUFFIX  = '.syc-partial';

  { exit codes }
  EXIT_OK      = 0;
  EXIT_WARN    = 1;   { finished, but some inputs were skipped or unreadable }
  EXIT_USAGE   = 2;
  EXIT_CORRUPT = 3;   { a checksum or the data's structure is wrong }
  EXIT_FATAL   = 4;   { I/O error, out of memory }

type
  { an error ending a command (or one input of it), with its exit code }
  ESycError = class(Exception)
    code: Integer;
    constructor Create(aCode: Integer; const msg: string);
  end;

  { a usage error about one input among several (a password for a file
    that is not encrypted): exit 2, but the other inputs are still done }
  EInputUsage = class(ESycError);

procedure Fail(code: Integer; const msg: string);

function crc32(crc: UInt32; p: PByte; n: SizeInt): UInt32;

var
  { the C version of crc32 (when built in); False: the Pascal one }
  CrcUseC: Boolean = {$ifdef SYLZ_PUREPASCAL}False{$else}True{$endif};
  { with it, the CPU's own instructions (PCLMULQDQ; arm64's CRC32); set at
    startup where the CPU has them }
  CrcUseHw: Boolean = False;

{ whether this CPU (and this build) has them }
function CrcHasHw: Boolean;


procedure WriteU32(s: TStream; v: UInt32);
function ReadU32(s: TStream): UInt32;
{ Reads up to n bytes; fewer only at the end of the stream. A read that
  fails raises ESycError(EXIT_FATAL) (TStream.Read of a file or a pipe
  would return 0, as at the end). }
function ReadFull(s: TStream; p: PByte; n: SizeInt): SizeInt;
{ one read: what s.Read does, but a failure raises as in ReadFull }
function ReadSome(s: TStream; var buf; n: LongInt): LongInt;
{ Moves src over dst in one step, replacing it. }
function ReplaceFile(const src, dst: string): Boolean;
{ Moves src to dst unless something is at dst (also a name that differs
  only in case, where the file system ignores case). }
function RenameNew(const src, dst: string): Boolean;
{ A new file to write final's data into before it is renamed over final:
  final + TMP_SUFFIX, or final.N + TMP_SUFFIX when that name is taken. It
  is created exclusively, so never through a symlink, nor over a file
  that is already there. Raises EFCreateError when it cannot be made. }
function CreateTemp(const final: string; out tmp: string): THandleStream;
{ CreateTemp's files are deleted if a signal (Ctrl-C, a kill; Windows: the
  console's Ctrl-C or close) ends the process: InstallCleanup sets that
  up, ForgetTemp says one was renamed or deleted, CleanTemps (safe in a
  signal handler) deletes those left. }
procedure InstallCleanup;
procedure ForgetTemp(const path: string);
procedure CleanTemps;
function StdStream(std: Integer): THandleStream;

type
  { reads prefix first, then inner (not owned): for an input whose first
    bytes were read to see what it is }
  TPrefixStream = class(TStream)
  private
    prefix: array of Byte;
    at: SizeInt;
    inner: TStream;
  public
    constructor Create(const aPrefix: array of Byte; aInner: TStream);
    function Read(var Buffer; Count: LongInt): LongInt; override;
  end;

  { One block's work, done by a worker thread (or the main one with one
    thread). Compress: raw[0..n) -> payload[0..c) and its crc; data that
    does not shrink is copied there as it is, c = n. Decompress:
    payload (stored or a sylz block) -> raw[0..n), checked against sum. }
  TJob = class;
  { run by the job's thread after its block is done (and ok) }
  TJobPost = procedure(job: TJob) of object;

  TRawBuf = record
    p: PByte;
    cap: SizeInt;
  end;

  TJob = class
    raw, payload: PByte;   { raw: rawBuf's, while the job has one }
    rawBuf: TRawBuf;
    hasRaw: Boolean;
    payCap: SizeInt;
    slot: Integer;
    n, c, payLen: SizeInt;
    stored: Boolean;
    sum, crc: UInt32;
    ok: Boolean;
    noMemory: Boolean;
    post: TJobPost;
    pre: TJobPost;       { decompressing: run first (decryption); clears ok to stop }
    tag: Int64;          { the caller's: which block this is }
    failed: Int64;       { set by post: what it found wrong (0: nothing) }
    noCrc: Boolean;      { encrypted blocks: no CRC-32 (their tag checks them) }
    seal: array[0..39] of Byte;   { an encrypted block's nonce (24) and tag (16) }
    destructor Destroy; override;
    procedure ReservePayload(size: SizeInt);
    procedure DoCompress(var ctx: TCodecCtx; level, flags: Integer);
    procedure DoDecompress(var ctx: TCodecDCtx);
  end;

  { N worker threads and a ring of N + RING_EXTRA slots, which the main
    thread uses in order (block b in slot b mod Slots): it fills the next one
    and starts it, and writes the finished ones in the same order. The
    workers take the started jobs first come, first served, whichever is
    free. With one thread there is one slot and no worker: Start does the
    job.

    Memory: a block's raw data is most of it, and it is only needed until
    it is compressed, or from when it starts to be decompressed until it
    is written. So the slots do not own it: RAW_EXTRA + N buffers go round.
    Compressing, TakeRaw gives the main thread one to fill, and the worker
    gives it back once the payload is made; decompressing, a job starts
    when a worker and a buffer are free, and Recycle gives it back once
    its data was used. The payloads stay with the slots. }
  TPipeline = class;

  TWorker = class(TThread)
  public
    pipe: TPipeline;
    job: TJob;             { what to do; nil when woken: end }
    startEv: PRTLEvent;
    ctx: TCodecCtx;
    dctx: TCodecDCtx;
    constructor Create(aPipe: TPipeline);
    destructor Destroy; override;
    procedure Execute; override;
  end;

  TPipeline = class
  private
    lock: TRTLCriticalSection;
    freeRaws: array of TRawBuf;        { the buffers no job has: nFree of them }
    nFree: Integer;
    rawEv: PRTLEvent;                  { a raw buffer came back }
    idle: array of TWorker;
    nIdle: Integer;
    queue: array of Integer;           { slots started, not yet taken: a ring }
    qHead, qLen: Integer;
    ctx: TCodecCtx;                     { the main thread's, with one thread }
    dctx: TCodecDCtx;
    procedure GiveBack(job: TJob);     { its raw buffer; lock held }
    procedure Dispatch;                { jobs to idle workers; lock held }
    procedure RunJob(job: TJob; var c: TCodecCtx; var d: TCodecDCtx);
  public
    jobs: array of TJob;
    doneEv: array of PRTLEvent;
    busy: array of Boolean;            { started, not yet waited for }
    workers: array of TWorker;
    threads: Integer;
    decompressing: Boolean;
    level, flags: Integer;
    constructor Create(aThreads: Integer; aDecompressing: Boolean; aLevel, aFlags: Integer);
    destructor Destroy; override;
    function Slots: Integer;
    { compressing: the buffers, for blocks of up to rawSize }
    procedure Reserve(rawSize: SizeInt);
    procedure SetPost(p: TJobPost);
    { pre hooks, and no CRC-32 (encrypted blocks) }
    procedure SetPre(p: TJobPost; aNoCrc: Boolean);
    procedure TakeRaw(slot: Integer);  { compressing: a buffer for slot's next block }
    procedure Start(slot: Integer);    { slot's job is ready: work on it }
    procedure Finish(slot: Integer);   { wait until slot's job is done }
    procedure Recycle(slot: Integer);  { decompressing: slot's raw data was used }
  end;

  { A progress line on stderr, rewritten in place at most 5 times a second:
    percent and a bar (when the total is known; the bar on terminals wide
    enough), bytes, speed, time left. Nothing when disabled. }
  TProgress = class
    enabled: Boolean;
    title: string;      { shown before the bar: the file worked on }
    total, done: Int64;
    started, lastShown: QWord;
    width: Integer;
    columns: Integer;   { the terminal's width; 0: not a terminal }
    constructor Create(aEnabled: Boolean; aTotal: Int64);
    procedure Add(n: Int64);
    procedure Show;
    procedure Finish;   { clears the line }
    destructor Destroy; override;
  end;

  { Runs proc(0) .. proc(count - 1) on N threads (the calling one among
    them) and returns when all are done; the order is not defined. }
  TParallelProc = procedure(i: SizeInt) of object;

  TTaskPool = class;

  TPoolThread = class(TThread)
  public
    pool: TTaskPool;
    index: Integer;
    constructor Create(aPool: TTaskPool; aIndex: Integer);
    procedure Execute; override;
  end;

  TTaskPool = class
    threads: array of TPoolThread;
    startEv, doneEv: array of PRTLEvent;
    proc: TParallelProc;
    count: LongInt;
    next: LongInt;
    stopping, failed: Boolean;
    constructor Create(n: Integer);
    destructor Destroy; override;
    procedure Run(aCount: SizeInt; aProc: TParallelProc);
    procedure Work;
  end;

implementation

constructor ESycError.Create(aCode: Integer; const msg: string);
begin
  inherited Create(msg);
  code := aCode;
end;

procedure Fail(code: Integer; const msg: string);
begin
  raise ESycError.Create(code, msg);
end;

{ ── CRC-32 ─────────────────────────────────────────────────────────────── }

var
  crcTable: array[0..7, 0..255] of UInt32;

{ CRC-32 (IEEE, reflected, polynomial $EDB88320), as zlib's crc32. Here
  rather than FPC's crc unit, which the win64 RTL doesn't ship. Slicing by
  8: eight tables, eight bytes a step (one byte a step ran at a few
  hundred MB/s and held syc's fast levels back). }
procedure CrcInit;
var
  i, k: Integer;
  c: UInt32;
begin
  for i := 0 to 255 do
  begin
    c := i;
    for k := 1 to 8 do
      if c and 1 <> 0 then
        c := (c shr 1) xor $EDB88320
      else
        c := c shr 1;
    crcTable[0, i] := c;
  end;
  for i := 0 to 255 do
    for k := 1 to 7 do
      crcTable[k, i] := (crcTable[k - 1, i] shr 8) xor crcTable[0, crcTable[k - 1, i] and $FF];
end;

{$ifndef SYLZ_PUREPASCAL}
{ sylzc.o comes linked with the sylz unit }
function sylzc_crc32(crc: UInt32; p: PByte; n: SizeInt; tables: PUInt32): UInt32;
  cdecl; external name 'sylzc_crc32';
{$if defined(CPUX86_64) or defined(CPUI386) or defined(CPUAARCH64)}
{$define CRC_HW}
function sylzc_crc32_hw(crc: UInt32; p: PByte; n: SizeInt; tables: PUInt32): UInt32;
  cdecl; external name 'sylzc_crc32_hw';
{$endif}
{$if defined(CPUX86_64) or defined(CPUI386)}
function sylzc_crc32_hw_ok: LongInt; cdecl; external name 'sylzc_crc32_hw_ok';
{$endif}
{$if defined(CPUAARCH64) and defined(linux)}
function getauxval(kind: PtrUInt): PtrUInt; cdecl; external 'c' name 'getauxval';
{$endif}
{$endif}

function CrcHasHw: Boolean;
begin
{$if not defined(CRC_HW)}
  Result := False;
{$elseif defined(CPUX86_64) or defined(CPUI386)}
  Result := sylzc_crc32_hw_ok <> 0;
{$elseif defined(linux)}
  Result := getauxval(16 { AT_HWCAP }) and $80 { HWCAP_CRC32 } <> 0;
{$elseif defined(darwin)}
  Result := True;   { every Apple Silicon }
{$else}
  Result := False;
{$endif}
end;

function crc32(crc: UInt32; p: PByte; n: SizeInt): UInt32;
var
  a, b: UInt32;
begin
{$ifndef SYLZ_PUREPASCAL}
  { the C version (sylzc.c), same results: FPC ran this loop at ~1.2 GB/s }
  if CrcUseC then
  begin
  {$ifdef CRC_HW}
    if CrcUseHw and (n >= 16) then
      Exit(sylzc_crc32_hw(crc, p, n, @crcTable[0, 0]));
  {$endif}
    Exit(sylzc_crc32(crc, p, n, @crcTable[0, 0]));
  end;
{$endif}
  crc := not crc;
  while n >= 8 do
  begin
    a := (p[0] or (UInt32(p[1]) shl 8) or (UInt32(p[2]) shl 16) or (UInt32(p[3]) shl 24)) xor crc;
    b := p[4] or (UInt32(p[5]) shl 8) or (UInt32(p[6]) shl 16) or (UInt32(p[7]) shl 24);
    crc := crcTable[7, a and $FF] xor crcTable[6, (a shr 8) and $FF]
       xor crcTable[5, (a shr 16) and $FF] xor crcTable[4, a shr 24]
       xor crcTable[3, b and $FF] xor crcTable[2, (b shr 8) and $FF]
       xor crcTable[1, (b shr 16) and $FF] xor crcTable[0, b shr 24];
    Inc(p, 8);
    Dec(n, 8);
  end;
  while n > 0 do
  begin
    crc := crcTable[0, (crc xor p^) and $FF] xor (crc shr 8);
    Inc(p);
    Dec(n);
  end;
  Result := not crc;
end;


{ ── stream helpers ─────────────────────────────────────────────────────── }

procedure WriteU32(s: TStream; v: UInt32);
begin
  v := NtoLE(v);
  s.WriteBuffer(v, 4);
end;

function ReadU32(s: TStream): UInt32;
begin
  s.ReadBuffer(Result, 4);
  Result := LEtoN(Result);
end;

function ReadSome(s: TStream; var buf; n: LongInt): LongInt;
{$ifdef windows}
var
  err: DWORD;
{$endif}
begin
  if not (s is THandleStream) then
    Exit(s.Read(buf, n));
  repeat
    Result := FileRead(THandleStream(s).Handle, buf, n);
    if Result >= 0 then
      Exit;
{$ifdef unix}
    if fpgeterrno = ESysEINTR then
      Continue;
    Fail(EXIT_FATAL, 'read error: ' + SysErrorMessage(fpgeterrno));
{$else}
    err := GetLastError;
    { a pipe whose writer is done }
    if (err = ERROR_BROKEN_PIPE) or (err = ERROR_HANDLE_EOF) then
      Exit(0);
    Fail(EXIT_FATAL, 'read error: ' + SysErrorMessage(err));
{$endif}
  until False;
end;

function ReadFull(s: TStream; p: PByte; n: SizeInt): SizeInt;
var
  got: SizeInt;
begin
  Result := 0;
  while Result < n do
  begin
    got := ReadSome(s, p[Result], n - Result);
    if got <= 0 then
      Break;
    Inc(Result, got);
  end;
end;

type
  { a file handle, closed when the stream is freed }
  TOwnedHandleStream = class(THandleStream)
    destructor Destroy; override;
  end;

destructor TOwnedHandleStream.Destroy;
begin
  if Handle <> THandle(-1) then
    FileClose(Handle);
  inherited Destroy;
end;

procedure RememberTemp(const path: string); forward;

function CreateTemp(const final: string; out tmp: string): THandleStream;
var
  k: Integer;
  h: THandle;
{$ifdef windows}
  err: DWORD;
{$else}
  err: LongInt;
{$endif}
begin
  for k := 0 to 99 do
  begin
    if k = 0 then
      tmp := final + TMP_SUFFIX
    else
      tmp := final + '.' + IntToStr(k) + TMP_SUFFIX;
{$ifdef windows}
    h := CreateFileW(PWideChar(UnicodeString(LongPath(tmp))), GENERIC_READ or GENERIC_WRITE,
      FILE_SHARE_READ or FILE_SHARE_DELETE, nil, CREATE_NEW, FILE_ATTRIBUTE_NORMAL, 0);
    if h <> INVALID_HANDLE_VALUE then
    begin
      RememberTemp(tmp);
      Exit(TOwnedHandleStream.Create(h));
    end;
    err := GetLastError;
    if (err <> ERROR_FILE_EXISTS) and (err <> ERROR_ALREADY_EXISTS) then
      Break;
{$else}
    { O_EXCL: a symlink at tmp is not followed, the open fails }
    h := fpOpen(tmp, O_RDWR or O_CREAT or O_EXCL, &666);
    if h >= 0 then
    begin
      RememberTemp(tmp);
      Exit(TOwnedHandleStream.Create(h));
    end;
    err := fpgeterrno;
    if err <> ESysEEXIST then
      Break;
{$endif}
  end;
  tmp := '';
  raise EFCreateError.CreateFmt('Unable to create file "%s": %s', [final + TMP_SUFFIX,
    SysErrorMessage(err)]);
end;

{ ── temporary files ────────────────────────────────────────────────────── }

const
  MAX_TEMPS = 64;

var
  { the paths, as the system takes them (Windows: UTF-16), or nil }
{$ifdef windows}
  temps: array[0..MAX_TEMPS - 1] of PWideChar;
{$else}
  temps: array[0..MAX_TEMPS - 1] of PChar;
{$endif}
  tempsLock: TRTLCriticalSection;

procedure RememberTemp(const path: string);
var
  i: Integer;
{$ifdef windows}
  w: UnicodeString;
{$endif}
begin
  EnterCriticalSection(tempsLock);
  try
    for i := 0 to MAX_TEMPS - 1 do
      if temps[i] = nil then
      begin
{$ifdef windows}
        w := UnicodeString(LongPath(path));
        temps[i] := GetMem((Length(w) + 1) * 2);
        Move(PWideChar(w)^, temps[i]^, (Length(w) + 1) * 2);
{$else}
        temps[i] := GetMem(Length(path) + 1);
        Move(PChar(path)^, temps[i]^, Length(path) + 1);
{$endif}
        Exit;
      end;
  finally
    LeaveCriticalSection(tempsLock);
  end;
end;

procedure ForgetTemp(const path: string);
var
  i: Integer;
  p: Pointer;
{$ifdef windows}
  w: UnicodeString;
{$endif}
begin
  if path = '' then
    Exit;
{$ifdef windows}
  w := UnicodeString(LongPath(path));
{$endif}
  EnterCriticalSection(tempsLock);
  try
    for i := 0 to MAX_TEMPS - 1 do
      if (temps[i] <> nil)
{$ifdef windows}
         and (UnicodeString(temps[i]) = w)
{$else}
         and (StrComp(temps[i], PChar(path)) = 0)
{$endif}
      then
      begin
        p := temps[i];
        temps[i] := nil;
        FreeMem(p);
        Exit;
      end;
  finally
    LeaveCriticalSection(tempsLock);
  end;
end;

procedure CleanTemps;
var
  i: Integer;
begin
  for i := 0 to MAX_TEMPS - 1 do
    if temps[i] <> nil then
{$ifdef windows}
      DeleteFileW(temps[i]);
{$else}
      fpUnlink(temps[i]);
{$endif}
end;

{$ifdef windows}
function OnConsoleCtrl(ctrl: DWORD): BOOL; stdcall;
begin
  CleanTemps;
  Result := False;   { then what Windows does by default: the process ends }
end;

procedure InstallCleanup;
begin
  SetConsoleCtrlHandler(@OnConsoleCtrl, True);
end;
{$else}
procedure OnSignal(sig: LongInt); cdecl;
begin
  CleanTemps;
  fpSignal(sig, SignalHandler(SIG_DFL));
  fpKill(fpGetPid, sig);
end;

procedure InstallCleanup;
begin
  fpSignal(SIGINT, SignalHandler(@OnSignal));
  fpSignal(SIGTERM, SignalHandler(@OnSignal));
  fpSignal(SIGHUP, SignalHandler(@OnSignal));
end;
{$endif}

function RenameNew(const src, dst: string): Boolean;
begin
{$ifdef windows}
  { without MOVEFILE_REPLACE_EXISTING it fails when dst is there }
  Result := MoveFileExW(PWideChar(UnicodeString(LongPath(src))), PWideChar(UnicodeString(LongPath(dst))), 0);
{$else}
  { rename() replaces; what the name would replace is looked for right
    before (lstat finds it under another case on a file system that
    ignores case) }
  if PathExists(dst) then
    Exit(False);
  Result := RenameFile(src, dst);
{$endif}
end;

{ rename does it on Unix; on Windows it fails when dst exists, MoveFileEx
  doesn't }
function ReplaceFile(const src, dst: string): Boolean;
begin
{$ifdef windows}
  Result := MoveFileExW(PWideChar(UnicodeString(LongPath(src))), PWideChar(UnicodeString(LongPath(dst))),
    MOVEFILE_REPLACE_EXISTING);
{$else}
  Result := RenameFile(src, dst);
{$endif}
end;

function StdStream(std: Integer): THandleStream;
begin
  Result := THandleStream.Create(StdHandle(std));
end;

constructor TPrefixStream.Create(const aPrefix: array of Byte; aInner: TStream);
var
  i: Integer;
begin
  inherited Create;
  SetLength(prefix, Length(aPrefix));
  for i := 0 to High(aPrefix) do
    prefix[i] := aPrefix[i];
  inner := aInner;
end;

function TPrefixStream.Read(var Buffer; Count: LongInt): LongInt;
var
  n: LongInt;
begin
  n := 0;
  if at < Length(prefix) then
  begin
    n := Length(prefix) - at;
    if n > Count then
      n := Count;
    Move(prefix[at], Buffer, n);
    Inc(at, n);
    if n = Count then
      Exit(n);
  end;
  Result := n + ReadSome(inner, PByte(@Buffer)[n], Count - n);
end;

{ ── the pipeline ───────────────────────────────────────────────────────── }

const
  { slots past one a thread: a finished block waiting for an earlier one to
    be written, and one being written or filled }
  RING_EXTRA = 2;
  RAW_EXTRA  = 1;

procedure Grow(var b: TRawBuf; size: SizeInt);
begin
  if size <= b.cap then
    Exit;
  FreeMem(b.p);
  b.p := nil;
  b.cap := 0;
  b.p := GetMem(size);
  b.cap := size;
end;

destructor TJob.Destroy;
begin
  FreeMem(rawBuf.p);
  FreeMem(payload);
  inherited Destroy;
end;

procedure TJob.ReservePayload(size: SizeInt);
begin
  if size <= payCap then
    Exit;
  FreeMem(payload);
  payload := nil;
  payCap := 0;
  payload := GetMem(size);
  payCap := size;
end;

procedure TJob.DoCompress(var ctx: TCodecCtx; level, flags: Integer);
begin
  if noCrc then
    crc := 0
  else
    crc := crc32(0, raw, n);
  c := CodecCompress(ctx, raw, n, payload, payCap, level, flags);
  ok := c >= 0;
  if ok and (c >= n) then
  begin
    { stored: raw goes to another block before this one is written }
    Move(raw^, payload^, n);
    c := n;
  end;
end;

procedure TJob.DoDecompress(var ctx: TCodecDCtx);
begin
  if stored then
    Move(payload^, raw^, n)
  else if CodecDecompress(ctx, payload, payLen, raw, n) <> n then
  begin
    ok := False;
    Exit;
  end;
  ok := noCrc or (crc32(0, raw, n) = sum);
end;

constructor TWorker.Create(aPipe: TPipeline);
begin
  pipe := aPipe;
  startEv := RTLEventCreate;
  CodecCtxInit(ctx);
  CodecDCtxInit(dctx);
  inherited Create(False);
end;

destructor TWorker.Destroy;
begin
  inherited Destroy;
  CodecCtxFree(ctx);
  CodecDCtxFree(dctx);
  RTLEventDestroy(startEv);
end;

procedure TWorker.Execute;
var
  slot: Integer;
begin
  while True do
  begin
    RTLEventWaitFor(startEv);
    if job = nil then
      Break;
    pipe.RunJob(job, ctx, dctx);
    slot := job.slot;
    EnterCriticalSection(pipe.lock);
    if not pipe.decompressing then
      pipe.GiveBack(job);
    job := nil;
    pipe.idle[pipe.nIdle] := Self;
    Inc(pipe.nIdle);
    pipe.Dispatch;
    LeaveCriticalSection(pipe.lock);
    RTLEventSetEvent(pipe.doneEv[slot]);
  end;
end;

constructor TPipeline.Create(aThreads: Integer; aDecompressing: Boolean; aLevel, aFlags: Integer);
var
  i: Integer;
begin
  inherited Create;
  InitCriticalSection(lock);
  threads := aThreads;
  decompressing := aDecompressing;
  level := aLevel;
  flags := aFlags;
  CodecCtxInit(ctx);
  CodecDCtxInit(dctx);
  rawEv := RTLEventCreate;
  SetLength(jobs, Slots);
  SetLength(busy, Slots);
  SetLength(doneEv, Slots);
  SetLength(queue, Slots);
  for i := 0 to Slots - 1 do
  begin
    jobs[i] := TJob.Create;
    jobs[i].slot := i;
    doneEv[i] := RTLEventCreate;
  end;
  { empty, grown when first used }
  if threads > 1 then
    nFree := threads + RAW_EXTRA
  else
    nFree := 1;
  SetLength(freeRaws, nFree);
  for i := 0 to nFree - 1 do
  begin
    freeRaws[i].p := nil;
    freeRaws[i].cap := 0;
  end;
  if threads > 1 then
  begin
    SetLength(workers, threads);
    SetLength(idle, threads);
    for i := 0 to threads - 1 do
    begin
      workers[i] := TWorker.Create(Self);
      idle[i] := workers[i];
      nIdle := i + 1;
    end;
  end;
end;

destructor TPipeline.Destroy;
var
  i, n, ended, made: Integer;
begin
  ended := 0;
  { all, but if one could not be made }
  made := 0;
  while (made < Length(workers)) and (workers[made] <> nil) do
    Inc(made);
  { an error can stop the main thread early: the jobs no worker took are
    dropped, those running end, and then every worker }
  EnterCriticalSection(lock);
  qLen := 0;
  LeaveCriticalSection(lock);
  { ending is told to all of them first: TThread.WaitFor looks every
    100 ms, so one at a time they took that long each. A worker with a job
    is told once it is idle again. }
  repeat
    EnterCriticalSection(lock);
    for i := 0 to nIdle - 1 do
      RTLEventSetEvent(idle[i].startEv);
    n := nIdle;
    nIdle := 0;
    Inc(ended, n);
    LeaveCriticalSection(lock);
    if ended >= made then
      Break;
    if n = 0 then
      Sleep(1);
  until False;
  for i := 0 to made - 1 do
  begin
    workers[i].WaitFor;
    workers[i].Free;
  end;
  for i := 0 to High(jobs) do
  begin
    jobs[i].Free;
    RTLEventDestroy(doneEv[i]);
  end;
  for i := 0 to nFree - 1 do
    FreeMem(freeRaws[i].p);
  RTLEventDestroy(rawEv);
  CodecCtxFree(ctx);
  CodecDCtxFree(dctx);
  DoneCriticalSection(lock);
  inherited Destroy;
end;

function TPipeline.Slots: Integer;
begin
  if threads > 1 then
    Result := threads + RING_EXTRA
  else
    Result := 1;
end;

procedure TPipeline.Reserve(rawSize: SizeInt);
var
  i: Integer;
begin
  for i := 0 to nFree - 1 do
    Grow(freeRaws[i], rawSize);
  for i := 0 to High(jobs) do
    jobs[i].ReservePayload(SylzBound(rawSize));
end;

procedure TPipeline.GiveBack(job: TJob);
begin
  if not job.hasRaw then
    Exit;
  freeRaws[nFree] := job.rawBuf;
  Inc(nFree);
  job.hasRaw := False;
  job.raw := nil;
  job.rawBuf.p := nil;
  job.rawBuf.cap := 0;
  RTLEventSetEvent(rawEv);
end;

procedure TPipeline.Dispatch;
var
  job: TJob;
begin
  while (qLen > 0) and (nIdle > 0) and (not decompressing or (nFree > 0)) do
  begin
    job := jobs[queue[qHead]];
    qHead := (qHead + 1) mod Length(queue);
    Dec(qLen);
    if decompressing then
    begin
      Dec(nFree);
      job.rawBuf := freeRaws[nFree];
      job.hasRaw := True;
    end;
    Dec(nIdle);
    idle[nIdle].job := job;
    RTLEventSetEvent(idle[nIdle].startEv);
  end;
end;

procedure TPipeline.RunJob(job: TJob; var c: TCodecCtx; var d: TCodecDCtx);
begin
  job.noMemory := False;
  try
    job.failed := 0;
    if decompressing then
    begin
      Grow(job.rawBuf, job.n);
      job.raw := job.rawBuf.p;
      job.ok := True;
      if Assigned(job.pre) then
        job.pre(job);
      if job.ok then
        job.DoDecompress(d);
    end
    else
      job.DoCompress(c, level, flags);
    if job.ok and Assigned(job.post) then
      job.post(job);
  except
    on E: Exception do
    begin
      job.ok := False;
      job.noMemory := E is EOutOfMemory;
    end;
  end;
end;

procedure TPipeline.SetPost(p: TJobPost);
var
  i: Integer;
begin
  for i := 0 to High(jobs) do
    jobs[i].post := p;
end;

procedure TPipeline.SetPre(p: TJobPost; aNoCrc: Boolean);
var
  i: Integer;
begin
  for i := 0 to High(jobs) do
  begin
    jobs[i].pre := p;
    jobs[i].noCrc := aNoCrc;
  end;
end;

{ ── progress ───────────────────────────────────────────────────────────── }

function Human(n: Double): string;
begin
  if n < 1e4 then
    Result := Format('%.0f B', [n])
  else if n < 1e6 then
    Result := Format('%.0f kB', [n / 1e3])
  else if n < 1e9 then
    Result := Format('%.1f MB', [n / 1e6])
  else
    Result := Format('%.2f GB', [n / 1e9]);
end;

var
  { the progress line on screen, cleared before a warning is written }
  current: TProgress = nil;

procedure ClearCurrent;
begin
  if current <> nil then
    current.Finish;
end;

constructor TProgress.Create(aEnabled: Boolean; aTotal: Int64);
begin
  inherited Create;
  enabled := aEnabled;
  total := aTotal;
  started := GetTickCount64;
  lastShown := started;
  { a bar only where the line is rewritten in place and there is room }
  if enabled and IsTerminal(2) then
    columns := TermWidth(2);
  if enabled then
  begin
    current := Self;
    BeforeMessage := @ClearCurrent;
  end;
end;

procedure TProgress.Add(n: Int64);
var
  now: QWord;
begin
  Inc(done, n);
  if not enabled then
    Exit;
  now := GetTickCount64;
  if now - lastShown >= 200 then
  begin
    lastShown := now;
    Show;
  end;
end;

procedure TProgress.Show;
var
  secs, speed, left: Double;
  head, tail, bar, line: string;
  pct, room, barW, filled, nameW: Integer;
  fancy: Boolean;
begin
  secs := (GetTickCount64 - started) / 1000;
  if secs <= 0 then
    secs := 0.001;
  speed := done / secs;
  fancy := sycui.Fancy(2);
  { the numbers after the bar }
  if total > 0 then
  begin
    pct := Min(100, done * 100 div total);
    tail := Format('%3d%%  %s', [pct, Human(done)]);
    if fancy then
      tail := tail + '/' + Human(total)
    else
      tail := tail + ' / ' + Human(total);
    tail := tail + '  ' + Human(speed) + '/s';
    if (speed > 0) and (done < total) then
    begin
      left := (total - done) / speed;
      tail := tail + Format('  %d:%.2d', [Trunc(left) div 60, Trunc(left) mod 60]);
      if not fancy then
        tail := tail + ' left';
    end;
  end
  else
  begin
    pct := -1;
    tail := Human(done) + '  ' + Human(speed) + '/s';
  end;
  { a narrow terminal: the line must not wrap (each rewrite would leave
    a line behind); the time left goes first, then the speed }
  if (columns > 0) and (2 + DisplayWidth(tail) > columns - 1) and (total > 0) then
  begin
    tail := Format('%3d%%  %s', [pct, Human(done)]);
    if 2 + DisplayWidth(tail) > columns - 1 then
      tail := Format('%3d%%', [pct]);
  end;
  { the file's name, then the bar in the room left (on a terminal) }
  head := '';
  bar := '';
  if columns > 0 then
  begin
    room := columns - 1 - DisplayWidth(tail) - 2;
    if (title <> '') and (room >= 12) then
    begin
      nameW := Min(DisplayWidth(title), Max(8, room div 3));
      head := Ellipsize(2, title, nameW);
      head := Paint(2, stHead, head) + StringOfChar(' ', nameW - DisplayWidth(head)) + '  ';
      Dec(room, nameW + 2);
    end;
    barW := Min(40, room - 2);
    if (pct >= 0) and (barW >= 10) then
    begin
      filled := pct * barW div 100;
      if fancy then
        bar := Paint(2, stBar, Repeated('━', filled)) + Paint(2, stDim, Repeated('─', barW - filled))
      else
        bar := '[' + Paint(2, stBar, StringOfChar('#', filled)) + StringOfChar('.', barW - filled) + ']';
      bar := bar + '  ';
    end;
  end;
  line := '  ' + head + bar + tail;
  if DisplayWidth(line) < width then
    line := line + StringOfChar(' ', width - DisplayWidth(line));
  width := Max(width, DisplayWidth(line));
  Write(StdErr, #13, line);
end;

destructor TProgress.Destroy;
begin
  if current = Self then
    current := nil;
  inherited Destroy;
end;

procedure TProgress.Finish;
begin
  if enabled and (width > 0) then
  begin
    Write(StdErr, #13, StringOfChar(' ', width), #13);
    width := 0;
  end;
end;

{ ── the task pool ──────────────────────────────────────────────────────── }

constructor TPoolThread.Create(aPool: TTaskPool; aIndex: Integer);
begin
  pool := aPool;
  index := aIndex;
  inherited Create(False);
end;

procedure TPoolThread.Execute;
begin
  while True do
  begin
    RTLEventWaitFor(pool.startEv[index]);
    if pool.stopping then
      Break;
    try
      pool.Work;
    except
      pool.failed := True;
    end;
    RTLEventSetEvent(pool.doneEv[index]);
  end;
end;

constructor TTaskPool.Create(n: Integer);
var
  i: Integer;
begin
  inherited Create;
  SetLength(threads, n - 1);
  SetLength(startEv, n - 1);
  SetLength(doneEv, n - 1);
  for i := 0 to n - 2 do
  begin
    startEv[i] := RTLEventCreate;
    doneEv[i] := RTLEventCreate;
    threads[i] := TPoolThread.Create(Self, i);
  end;
end;

destructor TTaskPool.Destroy;
var
  i: Integer;
begin
  stopping := True;
  for i := 0 to High(threads) do
    RTLEventSetEvent(startEv[i]);
  for i := 0 to High(threads) do
  begin
    threads[i].WaitFor;
    threads[i].Free;
    RTLEventDestroy(startEv[i]);
    RTLEventDestroy(doneEv[i]);
  end;
  inherited Destroy;
end;

procedure TTaskPool.Work;
var
  i: LongInt;
begin
  while True do
  begin
    i := InterLockedIncrement(next) - 1;
    if i >= count then
      Break;
    proc(i);
  end;
end;

procedure TTaskPool.Run(aCount: SizeInt; aProc: TParallelProc);
var
  i: Integer;
begin
  if aCount <= 0 then
    Exit;
  proc := aProc;
  count := aCount;
  next := 0;
  if (Length(threads) = 0) or (aCount = 1) then
  begin
    Work;
    Exit;
  end;
  { before the workers start: one that fails at once sets it }
  failed := False;
  for i := 0 to High(threads) do
    RTLEventSetEvent(startEv[i]);
  try
    Work;
  finally
    for i := 0 to High(threads) do
      RTLEventWaitFor(doneEv[i]);
  end;
  if failed then
    raise EOutOfMemory.Create('out of memory');
end;

procedure TPipeline.TakeRaw(slot: Integer);
var
  job: TJob;
begin
  job := jobs[slot];
  { every started job has its payload buffer, so it ends and gives its raw
    one back whatever the main thread does: the wait is always short }
  EnterCriticalSection(lock);
  while nFree = 0 do
  begin
    LeaveCriticalSection(lock);
    RTLEventWaitFor(rawEv);
    EnterCriticalSection(lock);
  end;
  Dec(nFree);
  job.rawBuf := freeRaws[nFree];
  job.hasRaw := True;
  job.raw := job.rawBuf.p;
  LeaveCriticalSection(lock);
end;

procedure TPipeline.Start(slot: Integer);
begin
  if threads > 1 then
  begin
    busy[slot] := True;
    EnterCriticalSection(lock);
    queue[(qHead + qLen) mod Length(queue)] := slot;
    Inc(qLen);
    Dispatch;
    LeaveCriticalSection(lock);
    Exit;
  end;
  if decompressing then
    TakeRaw(slot);
  RunJob(jobs[slot], ctx, dctx);
  if not decompressing then
    GiveBack(jobs[slot]);
end;

procedure TPipeline.Finish(slot: Integer);
begin
  if busy[slot] then
  begin
    RTLEventWaitFor(doneEv[slot]);
    busy[slot] := False;
  end;
  if jobs[slot].noMemory then
    raise EOutOfMemory.Create('out of memory');
end;

procedure TPipeline.Recycle(slot: Integer);
begin
  EnterCriticalSection(lock);
  GiveBack(jobs[slot]);
  Dispatch;
  LeaveCriticalSection(lock);
end;

initialization
  InitCriticalSection(tempsLock);
  CrcInit;
  CrcUseHw := CrcHasHw;
end.
