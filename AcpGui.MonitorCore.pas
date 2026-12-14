unit AcpGui.MonitorCore;

{ Pure-logic unit for ACP session monitoring. Extracted verbatim (adapted to
  library form) from AcpMonitorDashboard.dpr which was independently verified
  under task MON01 (PASS). Absolutely read-only: never modifies/deletes any
  file, never kills any process.

  Usage: call ScanSessions(WorkDir, ProcNames, StuckThresholdMs) to get an
  array of TMonitorRow that the GUI can bind directly to a TListView. }

interface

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
  Acp.JsonUtils;

const
  DEFAULT_INTERVAL        = 2000;
  DEFAULT_STUCK_THRESHOLD = 15000;
  AUDIT_LOG_PATTERN       = 'acp_audit_*.jsonl';
  AUDIT_LOG_PREFIX        = 'acp_audit_';
  AUDIT_LOG_SUFFIX        = '.jsonl';

type
  TSessionStatus = (ssActive, ssIdle, ssStuck, ssExited, ssGone);

const
  StatusNames: array[TSessionStatus] of string = (
    'ACTIVE', 'IDLE', 'STUCK', 'EXITED', 'GONE'
  );

type
  TProcInfo = record
    Pid: DWORD;
    ExeName: string;
    CreateTime: TDateTime;
    CreateFileTime: TFileTime;
    HasCreateTime: Boolean;
  end;

  TAuditLogInfo = record
    FilePath: string;
    FileName: string;
    RunId: string;
    LastEventTs: string;
    LastEvent: string;
    LastSequence: Int64;
    FileSize: Int64;
    LastWriteTime: TDateTime;
    HasExit: Boolean;
    HasRunSummary: Boolean;
    ExitPid: DWORD;
    ExitPidValid: Boolean;
    LineCount: Integer;
  end;

  { Row exposed to the GUI layer. Keep fields primitive/strings so callers can
    bind without further parsing. }
  TMonitorRow = record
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
    MatchMethod: string;
  end;

{ Main entry: enumerate matching processes, scan audit logs, associate and
  classify. Returns an array of TMonitorRow ready for GUI binding. }
function ScanSessions(const WorkDir: string;
  const ProcNames: TArray<string>;
  StuckThresholdMs: Cardinal): TArray<TMonitorRow>;

{ Default proc-name list, matching the CLI tool. }
function DefaultProcNames: TArray<string>;

{ Read an audit log file and return its content as formatted (indented) JSON,
  one JSON object per block. Tolerates concurrent writes (fmShareDenyNone).
  Truncates output to MaxBytes; sets OutTruncated accordingly. }
function FormatAuditLog(const FilePath: string; out OutTruncated: Boolean;
  MaxBytes: Int64 = 1048576): string;

implementation

{ -------------------------------------------------------------------------- }
{ Utility helpers  (verbatim from AcpMonitorDashboard.dpr)                   }
{ -------------------------------------------------------------------------- }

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

      HProc := OpenProcess($1000 or $400, False, PInfo.Pid);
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
      var Fs := TFileStream.Create(FilePath, fmOpenRead or fmShareDenyNone);
      try
        Lines.LoadFromStream(Fs, TEncoding.UTF8);
      finally
        Fs.Free;
      end;
    except
      on E: Exception do
        Exit;
    end;

    Result.LineCount := Lines.Count;
    if Lines.Count = 0 then Exit;

    for I := 0 to Lines.Count - 1 do
    begin
      { Fast pre-check: skip JSON parsing for lines that don't contain "exit"
        or "run_summary" events (except the last line, which is needed for
        last-event info). This avoids parsing tens of thousands of JSON
        objects in large audit logs (e.g. 49K-line / 17MB files), which caused
        60+ second UI freezes. String search is ~100x faster than JSON parse. }
      if (I <> Lines.Count - 1) and
         (not Lines[I].Contains('"exit"')) and
         (not Lines[I].Contains('"run_summary"')) then
        Continue;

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

function ClassifyStatus(const LogInfo: TAuditLogInfo;
  ProcessAlive: Boolean; NowDt: TDateTime;
  StuckThresholdMs: Cardinal): TSessionStatus;
var
  LastEventDt: TDateTime;
  MsSinceEvent: Int64;
begin
  if LogInfo.HasExit and LogInfo.HasRunSummary then
    Exit(ssExited);

  if not ProcessAlive then
    Exit(ssGone);

  if ParseAuditTs(LogInfo.LastEventTs, LastEventDt) then
  else
    LastEventDt := LogInfo.LastWriteTime;

  if LastEventDt > 0 then
    MsSinceEvent := MilliSecondsBetween(NowDt, LastEventDt)
  else
    MsSinceEvent := StuckThresholdMs + 1;

  if MsSinceEvent >= StuckThresholdMs then
    Exit(ssStuck)
  else if MsSinceEvent > 1000 then
    Exit(ssIdle)
  else
    Exit(ssActive);
end;

function BuildSessionRows(const Procs: TArray<TProcInfo>;
  const Logs: TArray<TAuditLogInfo>;
  StuckThresholdMs: Cardinal): TArray<TMonitorRow>;
var
  ProcUsed: array of Boolean;
  LogUsed: array of Boolean;
  I, J, BestJ: Integer;
  Row: TMonitorRow;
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

    if LogInfo.ExitPidValid then
      Exit;

    LogStartDt := RunIdToDateTime(LogInfo.RunId);
    if LogStartDt <= 0 then Exit;
    BestJ := -1;
    BestDiff := MaxInt;
    for K := 0 to High(Procs) do
    begin
      if not Procs[K].HasCreateTime then Continue;
      ProcStartDt := Procs[K].CreateTime;
      Diff := Abs(MilliSecondsBetween(ProcStartDt, LogStartDt));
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

  for I := 0 to High(Logs) do
  begin
    LogInfo := Logs[I];
    var MatchedProc: TProcInfo;
    var MatchMethod: string;
    var Alive: Boolean;
    var MatchedProcIdx: Integer;

    Alive := ProcessAliveForLog(LogInfo, MatchedProc, MatchMethod);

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

    var LastDt: TDateTime;
    if ParseAuditTs(LogInfo.LastEventTs, LastDt) and (LastDt > 0) then
      Row.SecondsSinceLastEvent := SecondsBetween(NowDt, LastDt)
    else if LogInfo.LastWriteTime > 0 then
      Row.SecondsSinceLastEvent := SecondsBetween(NowDt, LogInfo.LastWriteTime)
    else
      Row.SecondsSinceLastEvent := -1;

    Row.Status := ClassifyStatus(LogInfo, Alive, NowDt, StuckThresholdMs);
    LogUsed[I] := True;

    Result[RowCount] := Row;
    Inc(RowCount);
  end;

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
    Row.Status := ssIdle;
    Result[RowCount] := Row;
    Inc(RowCount);
  end;

  SetLength(Result, RowCount);
end;

{ -------------------------------------------------------------------------- }
{ Public entry                                                              }
{ -------------------------------------------------------------------------- }

function ScanSessions(const WorkDir: string;
  const ProcNames: TArray<string>;
  StuckThresholdMs: Cardinal): TArray<TMonitorRow>;
var
  LogDir: string;
  Procs: TArray<TProcInfo>;
  Logs: TArray<TAuditLogInfo>;
begin
  LogDir := TPath.Combine(WorkDir, 'logs');
  Procs := EnumerateProcesses(ProcNames);
  Logs := ScanAllAuditLogs(LogDir);
  Result := BuildSessionRows(Procs, Logs, StuckThresholdMs);
end;

function DefaultProcNames: TArray<string>;
begin
  SetLength(Result, 3);
  Result[0] := 'opencode';
  Result[1] := 'BatchACPClient';
  Result[2] := 'InteractiveACPClient';
end;

function FormatAuditLog(const FilePath: string; out OutTruncated: Boolean;
  MaxBytes: Int64): string;
var
  Lines: TStringList;
  I: Integer;
  Obj: TJSONValue;
  SB: TStringBuilder;
  Formatted: string;
  LinesParsed: Integer;
const
  MAX_LINES = 200;
begin
  OutTruncated := False;
  Result := '';
  if not TFile.Exists(FilePath) then Exit;

  Lines := TStringList.Create;
  try
    try
      var Fs := TFileStream.Create(FilePath, fmOpenRead or fmShareDenyNone);
      try
        Lines.LoadFromStream(Fs, TEncoding.UTF8);
      finally
        Fs.Free;
      end;
    except
      on E: Exception do
        Exit;
    end;

    SB := TStringBuilder.Create;
    try
      LinesParsed := 0;
      for I := 0 to Lines.Count - 1 do
      begin
        if Lines[I] = '' then Continue;
        Obj := TJSONValue.ParseJSONValue(Lines[I]);
        if not Assigned(Obj) then
        begin
          SB.AppendLine('--- (unparseable line ' + IntToStr(I + 1) + ') ---');
        end
        else
        try
          Formatted := Obj.Format(2);
          SB.AppendLine('Line ' + IntToStr(I + 1) + ':');
          SB.AppendLine(Formatted);
          SB.AppendLine('');
        finally
          Obj.Free;
        end;
        Inc(LinesParsed);
        if (LinesParsed >= MAX_LINES) or (SB.Length >= MaxBytes) then
        begin
          OutTruncated := True;
          SB.AppendLine('--- truncated (' + IntToStr(LinesParsed) + ' lines shown, ' +
            IntToStr(Lines.Count) + ' total) ---');
          Break;
        end;
      end;
      Result := SB.ToString;
    finally
      SB.Free;
    end;
  finally
    Lines.Free;
  end;
end;

end.
