program AcpMonitorDashboard;

{$APPTYPE CONSOLE}

{ AcpMonitorDashboard - read-only ACP session monitoring dashboard.

  Enumerates ACP-related processes (opencode.exe, BatchACPClient.exe,
  InteractiveACPClient.exe, ...) and scans audit-log files
  (logs/acp_audit_<RunId>.jsonl) to classify each session as ACTIVE, IDLE,
  STUCK, EXITED, or GONE.

  The tool is strictly read-only: it never modifies/deletes any audit log
  file and never kills any process.

  Usage:
    AcpMonitorDashboard [options]

  Options:
    --workdir=<path>           project directory to monitor (default: cwd)
    --procname=<n1,n2,...>     extra process names to match (comma-separated,
                               with or without .exe suffix). Default set:
                               opencode, BatchACPClient, InteractiveACPClient
    --interval=<ms>            refresh interval in ms (default 2000)
    --stuck-threshold=<ms>     STUCK threshold: no new audit event for this
                               many ms while process still alive (default 15000)
    --once                     print one snapshot and exit (no loop)
    -h, --help, /?             show usage
}

uses
  System.SysUtils,
  System.Classes,
  System.IOUtils,
  System.JSON,
  System.Types,
  System.DateUtils,
  System.Math,
  Winapi.Windows,
  Winapi.TlHelp32,
  Acp.JsonUtils in 'ACP\Acp.JsonUtils.pas';

const
  DEFAULT_INTERVAL        = 2000;
  DEFAULT_STUCK_THRESHOLD = 15000;
  AUDIT_LOG_PATTERN       = 'acp_audit_*.jsonl';
  AUDIT_LOG_PREFIX        = 'acp_audit_';
  AUDIT_LOG_SUFFIX        = '.jsonl';

type
  TSessionStatus = (ssActive, ssIdle, ssStuck, ssExited, ssGone);

  { Info about a process matched by --procname }
  TProcInfo = record
    Pid: DWORD;
    ExeName: string;       { e.g. 'BatchACPClient.exe' }
    CreateTime: TDateTime; { from GetProcessTimes (creation time) }
    CreateFileTime: TFileTime;
    HasCreateTime: Boolean;
  end;

  { Info parsed from one audit log file }
  TAuditLogInfo = record
    FilePath: string;
    FileName: string;
    RunId: string;
    LastEventTs: string;       { raw ts field from last line }
    LastEvent: string;        { event field from last line }
    LastSequence: Int64;      { sequence field from last line }
    FileSize: Int64;
    LastWriteTime: TDateTime; { OS file modification time }
    HasExit: Boolean;          { event="exit" seen }
    HasRunSummary: Boolean;    { event="run_summary" seen }
    ExitPid: DWORD;            { payload.pid from exit event, 0 if none }
    ExitPidValid: Boolean;
    LineCount: Integer;
  end;

  { Combined view: process + audit log (may be one or both) }
  TSessionRow = record
    Pid: DWORD;
    ExeName: string;
    CreateTime: TDateTime;
    HasCreateTime: Boolean;
    RunId: string;
    LastEvent: string;
    LastEventTs: string;
    LastWriteTime: TDateTime;
    SecondsSinceLastEvent: Double;
    Status: TSessionStatus;
    MatchMethod: string; { 'pid-exact', 'heuristic', 'log-only', 'proc-only' }
  end;

const
  StatusNames: array[TSessionStatus] of string = (
    'ACTIVE', 'IDLE', 'STUCK', 'EXITED', 'GONE'
  );

var
  GWorkDir: string;
  GProcNames: TArray<string>;
  GInterval: Cardinal;
  GStuckThreshold: Cardinal;
  GOnce: Boolean;

{ -------------------------------------------------------------------------- }
{ Utility helpers                                                            }
{ -------------------------------------------------------------------------- }

function NowAsIso: string;
begin
  Result := FormatDateTime('yyyy-mm-dd"T"hh:nn:ss.zzz', Now);
end;

function FileTimeToDateTime(const FT: TFileTime): TDateTime;
var
  LocalFT: TFileTime;
  ST: TSystemTime;
begin
  if not FileTimeToLocalFileTime(FT, LocalFT) then
    Exit(0);
  if not FileTimeToSystemTime(LocalFT, ST) then
    Exit(0);
  Result := EncodeDate(ST.wYear, ST.wMonth, ST.wDay) +
    EncodeTime(ST.wHour, ST.wMinute, ST.wSecond, ST.wMilliseconds);
end;

{ Parse the audit log ts field 'yyyy-mm-dd"T"hh:nn:ss.zzz' into TDateTime.
  Returns False if parsing fails. }
function ParseAuditTs(const Ts: string; out Dt: TDateTime): Boolean;
var
  DatePart, TimePart: string;
  Y, M, D, H, N, S, MS: Integer;
  SepPos: Integer;
begin
  Result := False;
  Dt := 0;
  if Ts = '' then Exit;
  SepPos := Pos('T', Ts);
  if SepPos < 11 then Exit;
  DatePart := Copy(Ts, 1, SepPos - 1);
  TimePart := Copy(Ts, SepPos + 1, MaxInt);
  if Length(DatePart) < 10 then Exit;
  if not TryStrToInt(Copy(DatePart, 1, 4), Y) then Exit;
  if not TryStrToInt(Copy(DatePart, 6, 2), M) then Exit;
  if not TryStrToInt(Copy(DatePart, 9, 2), D) then Exit;
  if Length(TimePart) < 8 then Exit;
  if not TryStrToInt(Copy(TimePart, 1, 2), H) then Exit;
  if not TryStrToInt(Copy(TimePart, 4, 2), N) then Exit;
  if not TryStrToInt(Copy(TimePart, 7, 2), S) then Exit;
  MS := 0;
  if Length(TimePart) >= 12 then
    TryStrToInt(Copy(TimePart, 10, 3), MS);
  if not TryEncodeDateTime(Y, M, D, H, N, S, MS, Dt) then Exit;
  Result := True;
end;

{ Extract RunId from filename: acp_audit_<RunId>.jsonl }
function ExtractRunId(const FileName: string): string;
var
  Base, Core: string;
begin
  Base := ExtractFileName(FileName);
  if Base.StartsWith(AUDIT_LOG_PREFIX, True) then
    Core := Base.Substring(Length(AUDIT_LOG_PREFIX))
  else
    Core := Base;
  if Core.EndsWith(AUDIT_LOG_SUFFIX, True) then
    Core := Core.Substring(0, Core.Length - Length(AUDIT_LOG_SUFFIX));
  Result := Core;
end;

{ Compare two TDateTime values for sorting (descending) }
function CompareDateTimeDesc(const A, B: TDateTime): Integer;
begin
  if A > B then
    Result := -1
  else if A < B then
    Result := 1
  else
    Result := 0;
end;

{ -------------------------------------------------------------------------- }
{ Process enumeration                                                        }
{ -------------------------------------------------------------------------- }

function EnumerateProcesses(const ProcNames: TArray<string>): TArray<TProcInfo>;
var
  Snap: THandle;
  PE32: TProcessEntry32;
  MatchSet: array of string;
  I: Integer;
  Count: Integer;
  PInfo: TProcInfo;
  HProc: THandle;
  CreateTime, ExitTime, KernelTime, UserTime: TFileTime;
  NameLower: string;
  MatchFound: Boolean;
begin
  SetLength(Result, 0);
  SetLength(MatchSet, Length(ProcNames));
  for I := 0 to High(ProcNames) do
  begin
    MatchSet[I] := LowerCase(Trim(ProcNames[I]));
    if MatchSet[I] = '' then Continue;
    if not MatchSet[I].EndsWith('.exe') then
      MatchSet[I] := MatchSet[I] + '.exe';
  end;

  Snap := CreateToolhelp32Snapshot(TH32CS_SNAPPROCESS, 0);
  if Snap = INVALID_HANDLE_VALUE then Exit;
  try
    PE32.dwSize := SizeOf(TProcessEntry32);
    if not Process32First(Snap, PE32) then Exit;
    Count := 0;
    repeat
      NameLower := LowerCase(PE32.szExeFile);
      MatchFound := False;
      for I := 0 to High(MatchSet) do
      begin
        if MatchSet[I] = '' then Continue;
        if NameLower = MatchSet[I] then
        begin
          MatchFound := True;
          Break;
        end;
      end;
      if not MatchFound then
        Continue;

      PInfo.Pid := PE32.th32ProcessID;
      PInfo.ExeName := PE32.szExeFile;
      PInfo.HasCreateTime := False;
      PInfo.CreateTime := 0;
      FillChar(PInfo.CreateFileTime, SizeOf(TFileTime), 0);

      { Try to get process creation time via GetProcessTimes }
      HProc := OpenProcess($1000 or $400,  { PROCESS_QUERY_LIMITED_INFORMATION | PROCESS_QUERY_INFORMATION }
                           False, PInfo.Pid);
      if HProc <> 0 then
      try
        if GetProcessTimes(HProc, CreateTime, ExitTime, KernelTime, UserTime) then
        begin
          PInfo.CreateFileTime := CreateTime;
          PInfo.CreateTime := FileTimeToDateTime(CreateTime);
          PInfo.HasCreateTime := PInfo.CreateTime > 0;
        end;
      finally
        CloseHandle(HProc);
      end;

      SetLength(Result, Count + 1);
      Result[Count] := PInfo;
      Inc(Count);
    until not Process32Next(Snap, PE32);
  finally
    CloseHandle(Snap);
  end;
end;

{ -------------------------------------------------------------------------- }
{ Audit log scanning                                                        }
{ -------------------------------------------------------------------------- }

{ Scan a single audit log file. Reads all lines, parses the last line's
  event/ts/sequence, and checks for exit/run_summary. }
function ScanAuditLog(const FilePath: string): TAuditLogInfo;
var
  Lines: TStringList;
  I: Integer;
  Obj: TJSONObject;
  EventStr, TsStr, RunIdStr: string;
  SeqVal: Int64;
  Payload: TJSONObject;
  PidVal: Int64;
begin
  FillChar(Result, SizeOf(Result), 0);
  Result.FilePath := FilePath;
  Result.FileName := ExtractFileName(FilePath);
  Result.RunId := ExtractRunId(Result.FileName);
  Result.LastSequence := 0;
  Result.HasExit := False;
  Result.HasRunSummary := False;
  Result.ExitPid := 0;
  Result.ExitPidValid := False;
  Result.LineCount := 0;

  { Get file size and last write time. Be defensive: some log files may be
    locked by the writing process. If we cannot open the file, we still
    return what we can (size=0, mtime=0). }
  if TFile.Exists(FilePath) then
  begin
    try
      var Fs := TFileStream.Create(FilePath, fmOpenRead or fmShareDenyNone);
      try
        Result.FileSize := Fs.Size;
      finally
        Fs.Free;
      end;
    except
      { File may be locked - try getting size via TFile }
      try
        Result.FileSize := TFile.GetSize(FilePath);
      except
        Result.FileSize := 0;
      end;
    end;
    try
      Result.LastWriteTime := TFile.GetLastWriteTime(FilePath);
    except
      Result.LastWriteTime := 0;
    end;
  end
  else
  begin
    Result.FileSize := 0;
    Result.LastWriteTime := 0;
  end;

  Lines := TStringList.Create;
  try
    try
      { Load with fmShareDenyNone so we can read files that are currently
        being written by the running ACP client process. TStringList.LoadFromFile
        uses fmShareDenyWrite which fails on locked files. }
      var Fs := TFileStream.Create(FilePath, fmOpenRead or fmShareDenyNone);
      try
        Lines.LoadFromStream(Fs, TEncoding.UTF8);
      finally
        Fs.Free;
      end;
    except
      on E: Exception do
      begin
        { If we cannot read the file, return what we have (size + mtime) }
        Exit;
      end;
    end;

    Result.LineCount := Lines.Count;
    if Lines.Count = 0 then Exit;

    { Scan all lines for exit/run_summary; parse last line for ts/event }
    for I := 0 to Lines.Count - 1 do
    begin
      Obj := ParseJsonLenient(Lines[I]);
      if not Assigned(Obj) then Continue;
      try
        if TryGetString(Obj, 'event', EventStr) then
        begin
          if SameText(EventStr, 'exit') then
          begin
            Result.HasExit := True;
            if TryGetObject(Obj, 'payload', Payload) then
            begin
              if TryGetInt(Payload, 'pid', PidVal) then
              begin
                Result.ExitPid := DWORD(PidVal);
                Result.ExitPidValid := True;
              end;
            end;
          end
          else if SameText(EventStr, 'run_summary') then
            Result.HasRunSummary := True;
        end;

        { On the last line, capture ts/event/sequence/run_id }
        if I = Lines.Count - 1 then
        begin
          TryGetString(Obj, 'ts', TsStr);
          TryGetString(Obj, 'event', EventStr);
          TryGetString(Obj, 'run_id', RunIdStr);
          if TryGetInt(Obj, 'sequence', SeqVal) then
            Result.LastSequence := SeqVal;
          Result.LastEventTs := TsStr;
          Result.LastEvent := EventStr;
          if RunIdStr <> '' then
            Result.RunId := RunIdStr;
        end;
      finally
        Obj.Free;
      end;
    end;
  finally
    Lines.Free;
  end;
end;

function ScanAllAuditLogs(const LogDir: string): TArray<TAuditLogInfo>;
var
  Files: TArray<string>;
  I, Count: Integer;
begin
  SetLength(Result, 0);
  if not DirectoryExists(LogDir) then Exit;

  Files := TDirectory.GetFiles(LogDir, AUDIT_LOG_PATTERN);
  Count := 0;
  SetLength(Result, Length(Files));
  for I := 0 to High(Files) do
  begin
    Result[Count] := ScanAuditLog(Files[I]);
    Inc(Count);
  end;
  SetLength(Result, Count);
end;

{ -------------------------------------------------------------------------- }
{ Status classification & association                                        }
{ -------------------------------------------------------------------------- }

{ Classify a session given its audit log info and whether a matching
  process is still alive.

  Logic:
    - EXITED: audit log has both 'exit' and 'run_summary' events -> normal
      shutdown.
    - GONE: audit log does NOT have exit/run_summary, AND no matching
      process found. The process was likely killed externally.
    - STUCK: process still alive, no exit/run_summary, and time since last
      audit event exceeds --stuck-threshold.
    - IDLE: process still alive, no exit/run_summary, time since last event
      is below stuck threshold but above a small idle window (> 1 second).
    - ACTIVE: process still alive, no exit/run_summary, and audit log has
      very recent events (within ~1 second).

  Note: "process still alive" is determined by the caller based on
  pid-exact match (from exit event) or heuristic matching.
}
function ClassifyStatus(const LogInfo: TAuditLogInfo;
  ProcessAlive: Boolean; NowDt: TDateTime): TSessionStatus;
var
  LastEventDt: TDateTime;
  MsSinceEvent: Int64;
begin
  { If the log shows exit + run_summary, the session finished normally }
  if LogInfo.HasExit and LogInfo.HasRunSummary then
    Exit(ssExited);

  if not ProcessAlive then
  begin
    { No matching process and no exit/run_summary -> likely killed }
    Exit(ssGone);
  end;

  { Process is alive - check how long since last audit event }
  { Prefer the ts field from the last audit line; fall back to file
    last-write time if ts cannot be parsed. The ts field is more
    authoritative because it represents when the application actually
    wrote the event (application clock), while the file last-write time
    depends on OS flush timing and can lag slightly. However, if the
    file is brand-new and the first line's ts hasn't been flushed yet,
    the file mtime is a reasonable fallback. }
  if ParseAuditTs(LogInfo.LastEventTs, LastEventDt) then
    { Use the ts field from the last audit line }
  else
    LastEventDt := LogInfo.LastWriteTime;

  if LastEventDt > 0 then
  begin
    MsSinceEvent := MilliSecondsBetween(NowDt, LastEventDt);
  end
  else
  begin
    { No usable timestamp at all - treat as IDLE to be safe }
    MsSinceEvent := GStuckThreshold + 1;
  end;

  if MsSinceEvent >= GStuckThreshold then
    Exit(ssStuck)
  else if MsSinceEvent > 1000 then
    Exit(ssIdle)
  else
    Exit(ssActive);
end;

{ Build the combined session rows by associating processes with audit logs.
  Association strategy:
    1. If an audit log has an 'exit' event with a pid, match that pid
       exactly to a process (but the process is typically gone by then).
    2. For processes without an exact pid match, try heuristic matching:
       match by the workdir and the RunId timestamp embedded in the
       filename vs. the process creation time. The RunId format is
       'yyyymmddhhnnss-<hex>' so we can extract the start time.
    3. Audit logs with no matching process get a 'log-only' row.
    4. Processes with no matching audit log get a 'proc-only' row.

  Note: precise pid-based matching is only possible AFTER the exit event
  is written. While a process is still running, we can only do heuristic
  association. This is a known limitation. }
function BuildSessionRows(const Procs: TArray<TProcInfo>;
  const Logs: TArray<TAuditLogInfo>): TArray<TSessionRow>;
var
  ProcUsed: array of Boolean;
  LogUsed: array of Boolean;
  I, J, BestJ: Integer;
  Row: TSessionRow;
  NowDt: TDateTime;
  LogStartDt, ProcStartDt: TDateTime;
  BestDiff: Int64;
  Diff: Int64;
  RowCount: Integer;
  LogInfo: TAuditLogInfo;

  function RunIdToDateTime(const RunId: string): TDateTime;
  var
    DateStr: string;
    Y, M, D, H, N, S: Integer;
  begin
    Result := 0;
    if Length(RunId) < 14 then Exit;
    DateStr := Copy(RunId, 1, 14);
    if not TryStrToInt(Copy(DateStr, 1, 4), Y) then Exit;
    if not TryStrToInt(Copy(DateStr, 5, 2), M) then Exit;
    if not TryStrToInt(Copy(DateStr, 7, 2), D) then Exit;
    if not TryStrToInt(Copy(DateStr, 9, 2), H) then Exit;
    if not TryStrToInt(Copy(DateStr, 11, 2), N) then Exit;
    if not TryStrToInt(Copy(DateStr, 13, 2), S) then Exit;
    TryEncodeDateTime(Y, M, D, H, N, S, 0, Result);
  end;

  function ProcessAliveForLog(const LogInfo: TAuditLogInfo;
    out MatchedProc: TProcInfo; out MatchMethod: string): Boolean;
  var
    K: Integer;
  begin
    Result := False;
    MatchMethod := '';
    FillChar(MatchedProc, SizeOf(TProcInfo), 0);

    { 1. Exact pid match from exit event }
    if LogInfo.ExitPidValid then
    begin
      for K := 0 to High(Procs) do
      begin
        if Procs[K].Pid = LogInfo.ExitPid then
        begin
          MatchedProc := Procs[K];
          MatchMethod := 'pid-exact';
          Result := True;
          Exit;
        end;
      end;
    end;

    { 2. Heuristic: match by RunId start time vs process creation time }
    if LogInfo.ExitPidValid then
      Exit; { Had a pid but process is gone - do not heuristic-match }

    LogStartDt := RunIdToDateTime(LogInfo.RunId);
    if LogStartDt <= 0 then Exit;
    BestJ := -1;
    BestDiff := MaxInt;
    for K := 0 to High(Procs) do
    begin
      if not Procs[K].HasCreateTime then Continue;
      ProcStartDt := Procs[K].CreateTime;
      Diff := Abs(MilliSecondsBetween(ProcStartDt, LogStartDt));
      { Accept match if within 30 seconds of each other }
      if (Diff < BestDiff) and (Diff < 30000) then
      begin
        BestDiff := Diff;
        BestJ := K;
      end;
    end;
    if BestJ >= 0 then
    begin
      MatchedProc := Procs[BestJ];
      MatchMethod := 'heuristic';
      Result := True;
    end;
  end;

begin
  NowDt := Now;
  SetLength(ProcUsed, Length(Procs));
  SetLength(LogUsed, Length(Logs));
  for I := 0 to High(ProcUsed) do ProcUsed[I] := False;
  for I := 0 to High(LogUsed) do LogUsed[I] := False;

  RowCount := 0;
  SetLength(Result, Length(Procs) + Length(Logs));

  { Pass 1: For each audit log, find matching process and classify }
  for I := 0 to High(Logs) do
  begin
    LogInfo := Logs[I];
    var MatchedProc: TProcInfo;
    var MatchMethod: string;
    var Alive: Boolean;
    var MatchedProcIdx: Integer;

    Alive := ProcessAliveForLog(LogInfo, MatchedProc, MatchMethod);

    { Mark the matched process as used }
    MatchedProcIdx := -1;
    if Alive and SameText(MatchMethod, 'heuristic') then
    begin
      for J := 0 to High(Procs) do
        if Procs[J].Pid = MatchedProc.Pid then
        begin
          MatchedProcIdx := J;
          Break;
        end;
    end;

    FillChar(Row, SizeOf(Row), 0);
    Row.RunId := LogInfo.RunId;
    Row.LastEvent := LogInfo.LastEvent;
    Row.LastEventTs := LogInfo.LastEventTs;
    Row.LastWriteTime := LogInfo.LastWriteTime;

    if Alive then
    begin
      Row.Pid := MatchedProc.Pid;
      Row.ExeName := MatchedProc.ExeName;
      Row.HasCreateTime := MatchedProc.HasCreateTime;
      Row.CreateTime := MatchedProc.CreateTime;
      Row.MatchMethod := MatchMethod;
      if MatchedProcIdx >= 0 then
        ProcUsed[MatchedProcIdx] := True;
    end
    else
    begin
      if LogInfo.ExitPidValid then
        Row.Pid := LogInfo.ExitPid
      else
        Row.Pid := 0;
      Row.ExeName := '';
      Row.HasCreateTime := False;
      Row.MatchMethod := 'log-only';
    end;

    { Compute seconds since last event }
    var LastDt: TDateTime;
    if ParseAuditTs(LogInfo.LastEventTs, LastDt) and (LastDt > 0) then
      Row.SecondsSinceLastEvent := SecondsBetween(NowDt, LastDt)
    else if LogInfo.LastWriteTime > 0 then
      Row.SecondsSinceLastEvent := SecondsBetween(NowDt, LogInfo.LastWriteTime)
    else
      Row.SecondsSinceLastEvent := -1;

    Row.Status := ClassifyStatus(LogInfo, Alive, NowDt);
    LogUsed[I] := True;

    Result[RowCount] := Row;
    Inc(RowCount);
  end;

  { Pass 2: Processes with no matching audit log -> proc-only rows }
  for I := 0 to High(Procs) do
  begin
    if ProcUsed[I] then Continue;
    FillChar(Row, SizeOf(Row), 0);
    Row.Pid := Procs[I].Pid;
    Row.ExeName := Procs[I].ExeName;
    Row.HasCreateTime := Procs[I].HasCreateTime;
    Row.CreateTime := Procs[I].CreateTime;
    Row.RunId := '';
    Row.LastEvent := '(no audit log)';
    Row.LastEventTs := '';
    Row.LastWriteTime := 0;
    Row.SecondsSinceLastEvent := -1;
    Row.MatchMethod := 'proc-only';
    { A process with no audit log is considered IDLE (we don't know
      enough to say it's STUCK, and it's definitely not EXITED/GONE) }
    Row.Status := ssIdle;
    Result[RowCount] := Row;
    Inc(RowCount);
  end;

  SetLength(Result, RowCount);
end;

{ -------------------------------------------------------------------------- }
{ Display                                                                    }
{ -------------------------------------------------------------------------- }

function PadRight(const S: string; W: Integer): string;
begin
  if Length(S) >= W then
    Result := S
  else
    Result := S + StringOfChar(' ', W - Length(S));
end;

function FmtSeconds(Sec: Double): string;
begin
  if Sec < 0 then
    Result := 'N/A'
  else if Sec < 1 then
    Result := Format('%.1fs', [Sec])
  else
    Result := Format('%.0fs', [Sec]);
end;

function FmtDateTime(Dt: TDateTime): string;
begin
  if Dt <= 0 then
    Result := '-'
  else
    Result := FormatDateTime('yyyy-mm-dd hh:nn:ss', Dt);
end;

procedure PrintUsage;
begin
  Writeln(ErrOutput, 'AcpMonitorDashboard - read-only ACP session monitoring dashboard');
  Writeln(ErrOutput, 'Usage: AcpMonitorDashboard [options]');
  Writeln(ErrOutput, 'Options:');
  Writeln(ErrOutput, '  --workdir=<path>           project directory to monitor (default: current dir)');
  Writeln(ErrOutput, '  --procname=<n1,n2,...>     extra process names to match (comma-separated,');
  Writeln(ErrOutput, '                             with or without .exe suffix)');
  Writeln(ErrOutput, '                             default: opencode, BatchACPClient, InteractiveACPClient');
  Writeln(ErrOutput, '  --interval=<ms>            refresh interval in ms (default 2000)');
  Writeln(ErrOutput, '  --stuck-threshold=<ms>     STUCK threshold: no new audit event for this');
  Writeln(ErrOutput, '                             many ms while process still alive (default 15000)');
  Writeln(ErrOutput, '  --once                     print one snapshot and exit (no loop)');
  Writeln(ErrOutput, '  -h, --help, /?             show this help');
  Writeln(ErrOutput, '');
  Writeln(ErrOutput, 'The tool is strictly read-only: never modifies/deletes any file, never kills any process.');
end;

procedure PrintSnapshot(const Procs: TArray<TProcInfo>;
  const Logs: TArray<TAuditLogInfo>;
  const Rows: TArray<TSessionRow>);
const
  ColPid    = 8;
  ColName   = 24;
  ColStart  = 20;
  ColRunId  = 36;
  ColEvent  = 20;
  ColAge    = 10;
  ColStatus = 8;
  ColMatch  = 12;
var
  I: Integer;
  Sep: string;
begin
  { Clear screen in loop mode for readability }
  if not GOnce then
  begin
    Write(#27'[2J'#27'[H');
    Flush(Output);
  end;

  Writeln;
  Writeln('=== ACP Session Monitor === ', NowAsIso,
    '  workdir: ', GWorkDir);
  Writeln('  stuck-threshold: ', GStuckThreshold, 'ms   interval: ',
    GInterval, 'ms   mode: ');
  if GOnce then
    Writeln('  (once mode)')
  else
    Writeln('  (loop mode)');

  Sep := StringOfChar('-', ColPid + 1 + ColName + 1 + ColStart + 1 +
    ColRunId + 1 + ColEvent + 1 + ColAge + 1 + ColStatus + 1 + ColMatch);
  Writeln(Sep);
  Writeln(PadRight('PID', ColPid), ' ',
    PadRight('Process', ColName), ' ',
    PadRight('Started', ColStart), ' ',
    PadRight('Audit RunId', ColRunId), ' ',
    PadRight('Last Event', ColEvent), ' ',
    PadRight('Age', ColAge), ' ',
    PadRight('Status', ColStatus), ' ',
    PadRight('Match', ColMatch));
  Writeln(Sep);

  if Length(Rows) = 0 then
  begin
    Writeln('  (no matching processes or audit logs found)');
  end
  else
  begin
    for I := 0 to High(Rows) do
    begin
      Writeln(
        PadRight(IntToStr(Rows[I].Pid), ColPid), ' ',
        PadRight(Rows[I].ExeName, ColName), ' ',
        PadRight(FmtDateTime(Rows[I].CreateTime), ColStart), ' ',
        PadRight(Rows[I].RunId, ColRunId), ' ',
        PadRight(Rows[I].LastEvent, ColEvent), ' ',
        PadRight(FmtSeconds(Rows[I].SecondsSinceLastEvent), ColAge), ' ',
        PadRight(StatusNames[Rows[I].Status], ColStatus), ' ',
        PadRight(Rows[I].MatchMethod, ColMatch));
    end;
  end;

  Writeln(Sep);
  Writeln('  Processes: ', Length(Procs),
    '   Audit logs: ', Length(Logs),
    '   Sessions: ', Length(Rows));
end;

{ -------------------------------------------------------------------------- }
{ Argument parsing                                                          }
{ -------------------------------------------------------------------------- }

procedure ParseArgs;
var
  I: Integer;
  Arg, Val: string;
  Iv: Int64;
begin
  GWorkDir := GetCurrentDir;
  GInterval := DEFAULT_INTERVAL;
  GStuckThreshold := DEFAULT_STUCK_THRESHOLD;
  GOnce := False;
  SetLength(GProcNames, 0);
  SetLength(GProcNames, 3);
  GProcNames[0] := 'opencode';
  GProcNames[1] := 'BatchACPClient';
  GProcNames[2] := 'InteractiveACPClient';

  for I := 1 to ParamCount do
  begin
    Arg := ParamStr(I);

    if SameText(Arg, '--help') or SameText(Arg, '-h') or SameText(Arg, '/?') then
    begin
      PrintUsage;
      Halt(0);
    end
    else if Arg.StartsWith('--workdir=', True) then
    begin
      Val := Arg.Substring(10);
      GWorkDir := ExpandFileName(Val);
    end
    else if Arg.StartsWith('--procname=', True) then
    begin
      Val := Arg.Substring(11);
      var ExtraNames := Val.Split([',']);
      for var Pn in ExtraNames do
      begin
        var Pn2 := Trim(Pn);
        if Pn2 = '' then Continue;
        SetLength(GProcNames, Length(GProcNames) + 1);
        GProcNames[High(GProcNames)] := Pn2;
      end;
    end
    else if Arg.StartsWith('--interval=', True) then
    begin
      Val := Arg.Substring(11);
      if TryStrToInt64(Val, Iv) and (Iv > 0) then
        GInterval := Cardinal(Iv)
      else
      begin
        Writeln(ErrOutput, 'WARNING: invalid --interval value "', Val, '", using default ', DEFAULT_INTERVAL);
        GInterval := DEFAULT_INTERVAL;
      end;
    end
    else if Arg.StartsWith('--stuck-threshold=', True) then
    begin
      Val := Arg.Substring(18);
      if TryStrToInt64(Val, Iv) and (Iv > 0) then
        GStuckThreshold := Cardinal(Iv)
      else
      begin
        Writeln(ErrOutput, 'WARNING: invalid --stuck-threshold value "', Val, '", using default ', DEFAULT_STUCK_THRESHOLD);
        GStuckThreshold := DEFAULT_STUCK_THRESHOLD;
      end;
    end
    else if SameText(Arg, '--once') then
    begin
      GOnce := True;
    end
    else if Arg.StartsWith('--', True) or Arg.StartsWith('-', True) then
    begin
      Writeln(ErrOutput, 'ERROR: unknown option: ', Arg);
      PrintUsage;
      Halt(1);
    end
    else
    begin
      { First positional argument is treated as workdir }
      GWorkDir := ExpandFileName(Arg);
    end;
  end;
end;

{ -------------------------------------------------------------------------- }
{ Console control handler for Ctrl+C                                        }
{ -------------------------------------------------------------------------- }

var
  GStopFlag: Boolean = False;

function ConsoleCtrlHandler(CtrlType: DWORD): BOOL; stdcall;
begin
  GStopFlag := True;
  Result := True;
end;

{ -------------------------------------------------------------------------- }
{ Main                                                                       }
{ -------------------------------------------------------------------------- }

var
  LogDir: string;
  Procs: TArray<TProcInfo>;
  Logs: TArray<TAuditLogInfo>;
  Rows: TArray<TSessionRow>;

begin
  try
    ParseArgs;

    if not DirectoryExists(GWorkDir) then
    begin
      Writeln(ErrOutput, 'ERROR: workdir does not exist: ', GWorkDir);
      Halt(1);
    end;

    LogDir := TPath.Combine(GWorkDir, 'logs');

    { Register console control handler so Ctrl+C exits gracefully }
    SetConsoleCtrlHandler(@ConsoleCtrlHandler, True);

    if GOnce then
    begin
      Procs := EnumerateProcesses(GProcNames);
      Logs := ScanAllAuditLogs(LogDir);
      Rows := BuildSessionRows(Procs, Logs);
      PrintSnapshot(Procs, Logs, Rows);
    end
    else
    begin
      while not GStopFlag do
      begin
        Procs := EnumerateProcesses(GProcNames);
        Logs := ScanAllAuditLogs(LogDir);
        Rows := BuildSessionRows(Procs, Logs);
        PrintSnapshot(Procs, Logs, Rows);
        Flush(Output);

        if GStopFlag then Break;

        { Sleep in small increments so Ctrl+C is responsive }
        var Remaining: Cardinal := GInterval;
        while (Remaining > 0) and not GStopFlag do
        begin
          if Remaining > 200 then
          begin
            Sleep(200);
            Dec(Remaining, 200);
          end
          else
          begin
            Sleep(Remaining);
            Remaining := 0;
          end;
        end;
      end;
      { Print a final newline after Ctrl+C for clean terminal output }
      Writeln;
      Writeln('Monitor stopped.');
    end;

    ExitCode := 0;

  except
    on E: Exception do
    begin
      Writeln(ErrOutput, 'EXCEPTION: ', E.ClassName, ': ', E.Message);
      ExitCode := 1;
    end;
  end;
end.
