program AcpTaskQueueViz;

{$APPTYPE CONSOLE}

{ AcpTaskQueueViz - read-only task queue visualization / statistics tool.

  Scans <workdir>\.agents\tasks\ and <workdir>\.agents\reports\ (and optionally
  <workdir>\.agents\logs\) to produce a human-readable table or JSON summary
  of every task's status, retry count (heuristic), and aggregate statistics.

  Statuses:
    PENDING       - task brief exists, no report, no log  => not dispatched yet
    DISPATCHED    - task brief exists, no report, but .agents\logs\<ID>* exists
    DONE_PASS     - verification report with clear PASS conclusion
    DONE_FAIL     - verification report with clear FAIL conclusion
    DONE          - builder report (non-verification), treated as completed
    DONE_UNKNOWN  - report exists but conclusion is ambiguous / unreadable

  Output formats: table (default) | json
  Options: --workdir, --format, --watch, -h/--help/?

  This tool is strictly read-only: it never modifies or deletes any file
  under .agents\tasks\, .agents\reports\, or .agents\logs\. }

uses
  System.SysUtils,
  System.Classes,
  System.IOUtils,
  System.JSON,
  System.Types,
  System.Math,
  System.RegularExpressions,
  System.Generics.Collections,
  System.Generics.Defaults,
  Winapi.Windows;

const
  EXIT_SUCCESS = 0;
  EXIT_USAGE   = 1;

  { Chinese keyword constants (UTF-16 code points to avoid source encoding issues) }
  S_ROLE  = #$89D2#$8272;       { 角色 }
  S_CONCL = #$7ED3#$8BBA;       { 结论 }
  S_PASS_CN = #$901A#$8FC7;     { 通过 }
  S_FAIL_CN = #$5931#$8D25;     { 失败 }
  S_COLON_CN = #$FF1A;          { ： full-width colon }

type
  TTaskStatus = (tsPending, tsDispatched, tsDonePass, tsDoneFail, tsDone, tsDoneUnknown);

  TTaskInfo = record
    ID: string;
    Role: string;
    Status: TTaskStatus;
    ReportVersionCount: Integer;
    RetryCount: Integer;
    LastModified: TDateTime;
    TaskFile: string;
    LatestReportFile: string;
  end;

const
  STATUS_STR: array[TTaskStatus] of string = (
    'PENDING', 'DISPATCHED', 'DONE_PASS', 'DONE_FAIL', 'DONE', 'DONE_UNKNOWN'
  );

{ ---------- Helper: extract file name stem (no extension) ---------- }
function StemOf(const FileName: string): string;
begin
  Result := ChangeFileExt(ExtractFileName(FileName), '');
end;

{ ---------- Helper: normalize a task/report file name into a "group key" ---------- }
function GroupKeyOf(const FileName: string): string;
var
  S: string;
  Changed: Boolean;
begin
  S := StemOf(FileName);
  Changed := True;
  while Changed do
  begin
    Changed := False;
    if TRegEx.IsMatch(S, '[-_]retry\d*$', [roIgnoreCase]) then
    begin
      S := TRegEx.Replace(S, '[-_]retry\d*$', '', [roIgnoreCase]);
      Changed := True;
    end;
    if TRegEx.IsMatch(S, '[-_]v\d+$', [roIgnoreCase]) then
    begin
      S := TRegEx.Replace(S, '[-_]v\d+$', '', [roIgnoreCase]);
      Changed := True;
    end;
    if TRegEx.IsMatch(S, '[-_]rework$', [roIgnoreCase]) then
    begin
      S := TRegEx.Replace(S, '[-_]rework$', '', [roIgnoreCase]);
      Changed := True;
    end;
    if TRegEx.IsMatch(S, '[-_]resume\d*$', [roIgnoreCase]) then
    begin
      S := TRegEx.Replace(S, '[-_]resume\d*$', '', [roIgnoreCase]);
      Changed := True;
    end;
    if TRegEx.IsMatch(S, '[-_]final$', [roIgnoreCase]) then
    begin
      S := TRegEx.Replace(S, '[-_]final$', '', [roIgnoreCase]);
      Changed := True;
    end;
    if TRegEx.IsMatch(S, '[-_]r\d+$', [roIgnoreCase]) then
    begin
      S := TRegEx.Replace(S, '[-_]r\d+$', '', [roIgnoreCase]);
      Changed := True;
    end;
  end;
  Result := S;
end;

{ ---------- Parse role from task brief first few lines ---------- }
function ParseRole(const TaskFile: string): string;
var
  Lines: TStringList;
  I, MaxLine, P, P2: Integer;
  S: string;
  Stem: string;
begin
  Result := '?';
  if not FileExists(TaskFile) then Exit;
  Lines := TStringList.Create;
  try
    try
      Lines.LoadFromFile(TaskFile, TEncoding.UTF8);
    except
      Exit;
    end;
    MaxLine := Lines.Count - 1;
    if MaxLine > 5 then MaxLine := 5;
    for I := 0 to MaxLine do
    begin
      S := Lines[I];
      { Look for "角色" followed by optional whitespace, then ":" or "：",
        then optional whitespace, then B or V }
      P := Pos(S_ROLE, S);
      if P > 0 then
      begin
        { Skip whitespace after 角色 }
        P2 := P + 2; { LengthOf('角色') = 2 in Delphi (2 WideChars) }
        while (P2 <= Length(S)) and ((S[P2] = ' ') or (S[P2] = #9)) do
          Inc(P2);
        { Check for : or ： }
        if (P2 <= Length(S)) and ((S[P2] = ':') or (S[P2] = S_COLON_CN)) then
        begin
          Inc(P2);
          while (P2 <= Length(S)) and ((S[P2] = ' ') or (S[P2] = #9)) do
            Inc(P2);
          if (P2 <= Length(S)) and ((S[P2] = 'B') or (S[P2] = 'b') or
             (S[P2] = 'V') or (S[P2] = 'v')) then
          begin
            Result := UpperCase(S[P2]);
            Exit;
          end;
        end;
      end;
    end;
    Stem := StemOf(TaskFile);
    if Stem.StartsWith('VERIFY-', True) or Stem.StartsWith('VERIFY_', True) then
      Result := 'V'
    else
      Result := '?';
  finally
    Lines.Free;
  end;
end;

{ ---------- Determine if a task is a verification task ---------- }
function IsVerificationTask(const TaskID, TaskFile: string): Boolean;
var
  Role: string;
begin
  Result := TaskID.StartsWith('VERIFY-', True) or TaskID.StartsWith('VERIFY_', True);
  if (not Result) and FileExists(TaskFile) then
  begin
    Role := ParseRole(TaskFile);
    Result := (Role = 'V');
  end;
end;

{ ---------- Helper: check if a line is a Markdown heading containing 结论/conclusion ---------- }
function IsConclusionLine(const S: string): Boolean;
begin
  Result := S.StartsWith('#') and
    (S.Contains(S_CONCL) or LowerCase(S).Contains('conclusion'));
end;

{ ---------- Helper: word-boundary PASS check (avoids bypass/password/etc.) ---------- }
function ContainsWordPass(const S: string): Boolean;
begin
  Result := TRegEx.IsMatch(S, '\bpass\b', [roIgnoreCase]);
end;

{ ---------- Helper: word-boundary FAIL check (avoids failover/etc.) ---------- }
function ContainsWordFail(const S: string): Boolean;
begin
  Result := TRegEx.IsMatch(S, '\bfail\b', [roIgnoreCase]);
end;

{ ---------- Helper: Chinese 通过 check, excluding 通过率 ---------- }
function ContainsCnPass(const S: string): Boolean;
var
  P: Integer;
begin
  Result := False;
  P := Pos(S_PASS_CN, S);
  while P > 0 do
  begin
    if (P + 2 > Length(S)) or (S[P + 2] <> #$7387) then
      Exit(True);
    P := Pos(S_PASS_CN, S, P + 2);
  end;
end;

{ ---------- Helper: Chinese 失败 check, excluding 失败率 ---------- }
function ContainsCnFail(const S: string): Boolean;
var
  P: Integer;
begin
  Result := False;
  P := Pos(S_FAIL_CN, S);
  while P > 0 do
  begin
    if (P + 2 > Length(S)) or (S[P + 2] <> #$7387) then
      Exit(True);
    P := Pos(S_FAIL_CN, S, P + 2);
  end;
end;

{ ---------- Extract PASS/FAIL/DONE from report content ---------- }
function ExtractConclusion(const ReportFile: string; IsVerify: Boolean): string;
var
  Lines: TStringList;
  I: Integer;
  S: string;
  ConclusionLineIdx: Integer;
  LastConclusionIdx: Integer;
  LastHasPass, LastHasFail: Boolean;
  TotalPass, TotalFail: Integer;
  FirstConclusionPass, FirstConclusionFail: Boolean;
begin
  Result := '';
  ConclusionLineIdx := -1;

  if not FileExists(ReportFile) then Exit;

  Lines := TStringList.Create;
  try
    try
      Lines.LoadFromFile(ReportFile, TEncoding.UTF8);
    except
      Exit;
    end;

    { Phase 1: Find the first "结论"/"conclusion" Markdown heading }
    for I := 0 to Lines.Count - 1 do
    begin
      S := Trim(Lines[I]);
      if IsConclusionLine(S) then
      begin
        ConclusionLineIdx := I;
        Break;
      end;
    end;

    { Phase 2: Find the LAST "结论"/"conclusion" heading and check PASS/FAIL on it }
    LastConclusionIdx := -1;
    LastHasPass := False;
    LastHasFail := False;
    for I := 0 to Lines.Count - 1 do
    begin
      S := Trim(Lines[I]);
      if IsConclusionLine(S) then
      begin
        LastConclusionIdx := I;
        LastHasPass := ContainsWordPass(S) or ContainsCnPass(S);
        LastHasFail := ContainsWordFail(S) or ContainsCnFail(S);
      end;
    end;

    if LastConclusionIdx >= 0 then
    begin
      if LastHasPass and not LastHasFail then Exit('PASS');
      if LastHasFail and not LastHasPass then Exit('FAIL');
    end;

    { Phase 3: Broad scan — count PASS/FAIL keywords across entire report }
    TotalPass := 0;
    TotalFail := 0;
    for I := 0 to Lines.Count - 1 do
    begin
      S := Lines[I];
      if ContainsWordPass(S) then Inc(TotalPass);
      if ContainsWordFail(S) then Inc(TotalFail);
      if ContainsCnPass(S) then Inc(TotalPass);
      if ContainsCnFail(S) then Inc(TotalFail);
    end;

    if IsVerify then
    begin
      if (TotalPass > 0) and (TotalFail = 0) then Exit('PASS');
      if (TotalFail > 0) and (TotalPass = 0) then Exit('FAIL');
      if (TotalPass > 0) and (TotalFail > 0) then
      begin
        { Both present — use first "结论" heading as tiebreaker }
        if ConclusionLineIdx >= 0 then
        begin
          S := Trim(Lines[ConclusionLineIdx]);
          FirstConclusionPass := ContainsWordPass(S) or ContainsCnPass(S);
          FirstConclusionFail := ContainsWordFail(S) or ContainsCnFail(S);
          if FirstConclusionPass and not FirstConclusionFail then Exit('PASS');
          if FirstConclusionFail and not FirstConclusionPass then Exit('FAIL');
        end;
        Exit('');
      end;
      Exit('');
    end
    else
    begin
      { Builder report: default DONE unless explicit failure }
      if (TotalFail > 0) and (TotalPass = 0) then Exit('FAIL');
      Exit('DONE');
    end;
  finally
    Lines.Free;
  end;
end;

{ ---------- Parse optional YAML frontmatter at the very top of a report.

  Returns True (HasFrontmatter) iff the file's first trimmed line is exactly
  '---' and a matching closing '---' is found on a subsequent line. OutVerdict
  is 'PASS'/'FAIL'/'DONE' only when a valid verdict line is found inside the
  block, otherwise '' (caller falls back to ExtractConclusion). OutRetryOf is
  the declared retry_of value when present and not null/~/empty, otherwise ''.

  Intentionally a flat key:value scanner — no nested YAML, no library. A
  present & valid verdict is authoritative; anything missing/invalid yields
  '' so callers transparently fall back to the existing heuristic path. The
  existing ExtractConclusion / GroupKeyOf / IsConclusionLine / Contains*
  helpers are NOT modified — this is a pure pre-check layer. }
function ParseFrontmatter(const ReportFile: string;
  out OutVerdict: string; out OutRetryOf: string): Boolean;
var
  Lines: TStringList;
  I, EndIdx, P: Integer;
  S, Key, Val: string;
begin
  OutVerdict := '';
  OutRetryOf := '';
  Result := False;
  if not FileExists(ReportFile) then Exit;
  Lines := TStringList.Create;
  try
    try
      Lines.LoadFromFile(ReportFile, TEncoding.UTF8);
    except
      Exit;
    end;
    if Lines.Count < 2 then Exit;
    if Trim(Lines[0]) <> '---' then Exit;
    EndIdx := -1;
    for I := 1 to Lines.Count - 1 do
    begin
      if Trim(Lines[I]) = '---' then
      begin
        EndIdx := I;
        Break;
      end;
    end;
    if EndIdx = -1 then Exit;
    Result := True;
    for I := 1 to EndIdx - 1 do
    begin
      S := Lines[I];
      P := Pos(':', S);
      if P = 0 then Continue;
      Key := Trim(Copy(S, 1, P - 1));
      Val := Trim(Copy(S, P + 1, MaxInt));
      if (Length(Val) >= 2) and
         (((Val[1] = '"') and (Val[Length(Val)] = '"')) or
          ((Val[1] = '''') and (Val[Length(Val)] = ''''))) then
        Val := Copy(Val, 2, Length(Val) - 2);
      if SameText(Key, 'verdict') then
      begin
        if SameText(Val, 'PASS') then OutVerdict := 'PASS'
        else if SameText(Val, 'FAIL') then OutVerdict := 'FAIL'
        else if SameText(Val, 'DONE') then OutVerdict := 'DONE'
        else OutVerdict := '';
      end
      else if SameText(Key, 'retry_of') then
      begin
        if (Val = '') or SameText(Val, 'null') or SameText(Val, '~') then
          OutRetryOf := ''
        else
          OutRetryOf := Val;
      end;
    end;
  finally
    Lines.Free;
  end;
end;

{ ---------- Check if any log file matching <ID>* exists ---------- }
function HasLogForID(const LogsDir, ID: string): Boolean;
var
  Files: TStringDynArray;
  F, Name: string;
begin
  Result := False;
  if not DirectoryExists(LogsDir) then Exit;
  Files := TDirectory.GetFiles(LogsDir);
  for F in Files do
  begin
    Name := ExtractFileName(F);
    if Name.StartsWith(ID, True) then
    begin
      Result := True;
      Exit;
    end;
  end;
end;

{ ---------- Scan tasks and reports, build TTaskInfo list ---------- }
function ScanTasks(const WorkDir: string): TArray<TTaskInfo>;
var
  TasksDir, ReportsDir, LogsDir: string;
  TaskFiles, ReportFiles: TStringDynArray;
  TaskDict: TDictionary<string, string>;
  ReportCount: TDictionary<string, Integer>;
  ReportLatest: TDictionary<string, string>;
  ReportLatestTime: TDictionary<string, Double>;
  TempList: TList<TTaskInfo>;
  Results: TArray<TTaskInfo>;
  Idx: Integer;
  F, Ext, Key, LatestFile: string;
  T: TDateTime;
  Info: TTaskInfo;
  IsVerify: Boolean;
  Conc: string;
  Cnt: Integer;
  FmVerdict, FmRetryOf: string;
  Sorter: IComparer<TTaskInfo>;
  TaskPair: TPair<string,string>;
  Keys: TArray<string>;
  K: string;
begin
  TasksDir := TPath.Combine(WorkDir, '.agents\tasks');
  ReportsDir := TPath.Combine(WorkDir, '.agents\reports');
  LogsDir := TPath.Combine(WorkDir, '.agents\logs');

  TaskDict := TDictionary<string, string>.Create;
  ReportCount := TDictionary<string, Integer>.Create;
  ReportLatest := TDictionary<string, string>.Create;
  ReportLatestTime := TDictionary<string, Double>.Create;
  TempList := TList<TTaskInfo>.Create;
  try
    { 1. Collect task briefs }
    if DirectoryExists(TasksDir) then
    begin
      TaskFiles := TDirectory.GetFiles(TasksDir, '*.*', TSearchOption.soTopDirectoryOnly);
      for F in TaskFiles do
      begin
        Ext := LowerCase(ExtractFileExt(F));
        if (Ext = '.md') or (Ext = '.txt') then
        begin
          Key := StemOf(F);
          if (not TaskDict.ContainsKey(Key)) or (Ext = '.md') then
            TaskDict.AddOrSetValue(Key, F);
        end;
      end;
    end;

    { 2. Collect and group report files: track count + latest file per group }
    if DirectoryExists(ReportsDir) then
    begin
      ReportFiles := TDirectory.GetFiles(ReportsDir, '*.*', TSearchOption.soTopDirectoryOnly);
      for F in ReportFiles do
      begin
        Ext := LowerCase(ExtractFileExt(F));
        if (Ext = '.md') or (Ext = '.txt') then
        begin
          { Frontmatter retry_of (if declared) overrides filename-suffix grouping.
            No frontmatter / no retry_of field -> unchanged GroupKeyOf path. }
          FmVerdict := '';
          FmRetryOf := '';
          if ParseFrontmatter(F, FmVerdict, FmRetryOf) and (FmRetryOf <> '') then
            Key := FmRetryOf
          else
            Key := GroupKeyOf(F);
          T := TFile.GetLastWriteTime(F);
          if ReportCount.TryGetValue(Key, Cnt) then
          begin
            ReportCount.AddOrSetValue(Key, Cnt + 1);
            if (ReportLatestTime[Key] = 0) or (T > ReportLatestTime[Key]) then
            begin
              ReportLatest.AddOrSetValue(Key, F);
              ReportLatestTime.AddOrSetValue(Key, T);
            end;
          end
          else
          begin
            ReportCount.AddOrSetValue(Key, 1);
            ReportLatest.AddOrSetValue(Key, F);
            ReportLatestTime.AddOrSetValue(Key, T);
          end;
        end;
      end;
    end;

    { 3. Build result list: every task brief gets an entry }
    for TaskPair in TaskDict do
    begin
      Info.ID := TaskPair.Key;
      Info.TaskFile := TaskPair.Value;
      Info.Role := ParseRole(Info.TaskFile);
      Info.LatestReportFile := '';
      Info.ReportVersionCount := 0;
      Info.RetryCount := 0;
      Info.LastModified := 0;

      IsVerify := IsVerificationTask(Info.ID, Info.TaskFile);

      if ReportCount.TryGetValue(Info.ID, Cnt) and (Cnt > 0) then
      begin
        Info.ReportVersionCount := Cnt;
        Info.RetryCount := Cnt - 1;
        LatestFile := ReportLatest[Info.ID];
        Info.LatestReportFile := LatestFile;
        Info.LastModified := ReportLatestTime[Info.ID];

        { Frontmatter verdict (when present & valid) is authoritative; else
          fall back to the existing ExtractConclusion heuristic untouched. }
        FmVerdict := '';
        FmRetryOf := '';
        if ParseFrontmatter(LatestFile, FmVerdict, FmRetryOf) and (FmVerdict <> '') then
          Conc := FmVerdict
        else
          Conc := ExtractConclusion(LatestFile, IsVerify);
        if IsVerify then
        begin
          if Conc = 'PASS' then Info.Status := tsDonePass
          else if Conc = 'FAIL' then Info.Status := tsDoneFail
          else Info.Status := tsDoneUnknown;
        end
        else
        begin
          if Conc = 'FAIL' then Info.Status := tsDoneFail
          else if Conc = 'DONE' then Info.Status := tsDone
          else if Conc = 'PASS' then Info.Status := tsDonePass
          else Info.Status := tsDoneUnknown;
        end;
      end
      else
      begin
        if HasLogForID(LogsDir, Info.ID) then
          Info.Status := tsDispatched
        else
          Info.Status := tsPending;
      end;

      TempList.Add(Info);
    end;

    { Report groups without a task brief (orphan reports) }
    Keys := ReportCount.Keys.ToArray;
    for K in Keys do
    begin
      if not TaskDict.ContainsKey(K) then
      begin
        Info.ID := K;
        Info.TaskFile := '';
        Info.Role := '?';
        Cnt := ReportCount[K];
        Info.ReportVersionCount := Cnt;
        Info.RetryCount := Cnt - 1;

        IsVerify := Info.ID.StartsWith('VERIFY-', True) or Info.ID.StartsWith('VERIFY_', True);

        LatestFile := ReportLatest[K];
        Info.LatestReportFile := LatestFile;
        Info.LastModified := ReportLatestTime[K];

        FmVerdict := '';
        FmRetryOf := '';
        if ParseFrontmatter(LatestFile, FmVerdict, FmRetryOf) and (FmVerdict <> '') then
          Conc := FmVerdict
        else
          Conc := ExtractConclusion(LatestFile, IsVerify);
        if IsVerify then
        begin
          if Conc = 'PASS' then Info.Status := tsDonePass
          else if Conc = 'FAIL' then Info.Status := tsDoneFail
          else Info.Status := tsDoneUnknown;
        end
        else
        begin
          if Conc = 'FAIL' then Info.Status := tsDoneFail
          else if Conc = 'DONE' then Info.Status := tsDone
          else if Conc = 'PASS' then Info.Status := tsDonePass
          else Info.Status := tsDoneUnknown;
        end;

        TempList.Add(Info);
      end;
    end;

    { Sort by ID }
    Sorter := TDelegatedComparer<TTaskInfo>.Construct(
      function(const A, B: TTaskInfo): Integer
      begin
        Result := CompareText(A.ID, B.ID);
      end);
    TempList.Sort(Sorter);

    SetLength(Results, TempList.Count);
    for Idx := 0 to TempList.Count - 1 do
      Results[Idx] := TempList[Idx];
  finally
    TempList.Free;
    TaskDict.Free;
    ReportCount.Free;
    ReportLatest.Free;
    ReportLatestTime.Free;
  end;

  Result := Results;
end;

{ ---------- Format TDateTime for display ---------- }
function FormatDateTimeShort(const DT: TDateTime): string;
begin
  if DT = 0 then
    Result := '-'
  else
    Result := FormatDateTime('yyyy-mm-dd hh:nn', DT);
end;

{ ---------- Print usage ---------- }
procedure PrintUsage;
begin
  Writeln(ErrOutput, 'AcpTaskQueueViz - read-only task queue visualization & statistics');
  Writeln(ErrOutput, 'Usage: AcpTaskQueueViz [options]');
  Writeln(ErrOutput, 'Options:');
  Writeln(ErrOutput, '  --workdir=<path>   project root directory (default: current directory)');
  Writeln(ErrOutput, '                     Scans <workdir>\.agents\tasks\ and <workdir>\.agents\reports\');
  Writeln(ErrOutput, '  --format=table|json output format (default: table)');
  Writeln(ErrOutput, '  --watch=<ms>       refresh interval in milliseconds; if given, loops forever');
  Writeln(ErrOutput, '                     refreshing every <ms> ms. If omitted, runs once and exits.');
  Writeln(ErrOutput, '  -h, --help, /?     show this help and exit');
  Writeln(ErrOutput, 'Exit codes: 0=success, 1=usage error');
  Writeln(ErrOutput, 'This tool is read-only: it never modifies any file.');
end;

{ ---------- Output table ---------- }
procedure OutputTable(const Tasks: array of TTaskInfo);
var
  Counts: array[TTaskStatus] of Integer;
  Info: TTaskInfo;
  TotalTasks, TotalPass, TotalFail: Integer;
  FailRate, AvgRetry: string;
  TotalRetries, MaxRetries, HasReports: Integer;
  St: TTaskStatus;
begin
  for St := Low(TTaskStatus) to High(TTaskStatus) do
    Counts[St] := 0;

  TotalRetries := 0;
  MaxRetries := 0;
  HasReports := 0;

  Writeln(Format('%-28s %-4s %-14s %6s %5s %-18s',
    ['Task ID', 'Role', 'Status', 'Ver', 'Retr', 'Last Modified']));
  Writeln(StringOfChar('-', 80));

  for Info in Tasks do
  begin
    Inc(Counts[Info.Status]);

    Writeln(Format('%-28s %-4s %-14s %6d %5d %-18s',
      [Info.ID, Info.Role, STATUS_STR[Info.Status],
       Info.ReportVersionCount, Info.RetryCount,
       FormatDateTimeShort(Info.LastModified)]));

    if Info.ReportVersionCount > 0 then
    begin
      Inc(HasReports);
      TotalRetries := TotalRetries + Info.RetryCount;
      if Info.RetryCount > MaxRetries then
        MaxRetries := Info.RetryCount;
    end;
  end;

  Writeln(StringOfChar('-', 80));
  TotalTasks := Length(Tasks);
  TotalPass := Counts[tsDonePass];
  TotalFail := Counts[tsDoneFail];

  if (TotalPass + TotalFail) > 0 then
    FailRate := FormatFloat('0.0%', TotalFail / (TotalPass + TotalFail) * 100)
  else
    FailRate := 'N/A';

  if HasReports > 0 then
    AvgRetry := FormatFloat('0.0', TotalRetries / HasReports)
  else
    AvgRetry := '0';

  Writeln('');
  Writeln(Format('Total tasks: %d', [TotalTasks]));
  Writeln(Format('  PENDING:       %d', [Counts[tsPending]]));
  Writeln(Format('  DISPATCHED:    %d', [Counts[tsDispatched]]));
  Writeln(Format('  DONE_PASS:     %d', [Counts[tsDonePass]]));
  Writeln(Format('  DONE_FAIL:     %d', [Counts[tsDoneFail]]));
  Writeln(Format('  DONE:          %d', [Counts[tsDone]]));
  Writeln(Format('  DONE_UNKNOWN:  %d', [Counts[tsDoneUnknown]]));
  Writeln(Format('Failure rate: %s  (DONE_FAIL / (DONE_PASS + DONE_FAIL))', [FailRate]));
  Writeln(Format('Retry count (heuristic): avg=%s, max=%d', [AvgRetry, MaxRetries]));
end;

{ ---------- Output JSON ---------- }
procedure OutputJSON(const Tasks: array of TTaskInfo);
var
  Root: TJSONObject;
  TasksArr: TJSONArray;
  TaskObj: TJSONObject;
  Summary: TJSONObject;
  Counts: array[TTaskStatus] of Integer;
  Info: TTaskInfo;
  TotalTasks, TotalPass, TotalFail: Integer;
  TotalRetries, MaxRetries, HasReports: Integer;
  St: TTaskStatus;
  FailRateVal: Double;
begin
  for St := Low(TTaskStatus) to High(TTaskStatus) do
    Counts[St] := 0;

  TotalRetries := 0;
  MaxRetries := 0;
  HasReports := 0;

  Root := TJSONObject.Create;
  try
    TasksArr := TJSONArray.Create;
    Root.AddPair('tasks', TasksArr);

    for Info in Tasks do
    begin
      Inc(Counts[Info.Status]);

      TaskObj := TJSONObject.Create;
      TaskObj.AddPair('id', Info.ID);
      TaskObj.AddPair('role', Info.Role);
      TaskObj.AddPair('status', STATUS_STR[Info.Status]);
      TaskObj.AddPair('report_versions', TJSONNumber.Create(Info.ReportVersionCount));
      TaskObj.AddPair('retry_count', TJSONNumber.Create(Info.RetryCount));
      if Info.LastModified = 0 then
        TaskObj.AddPair('last_modified', TJSONNull.Create)
      else
        TaskObj.AddPair('last_modified', FormatDateTime('yyyy-mm-dd"T"hh:nn:ss', Info.LastModified));
      if Info.LatestReportFile <> '' then
        TaskObj.AddPair('latest_report', ExtractFileName(Info.LatestReportFile))
      else
        TaskObj.AddPair('latest_report', TJSONNull.Create);
      TasksArr.AddElement(TaskObj);

      if Info.ReportVersionCount > 0 then
      begin
        Inc(HasReports);
        TotalRetries := TotalRetries + Info.RetryCount;
        if Info.RetryCount > MaxRetries then
          MaxRetries := Info.RetryCount;
      end;
    end;

    TotalTasks := Length(Tasks);
    TotalPass := Counts[tsDonePass];
    TotalFail := Counts[tsDoneFail];

    Summary := TJSONObject.Create;
    Summary.AddPair('total_tasks', TJSONNumber.Create(TotalTasks));
    Summary.AddPair('pending', TJSONNumber.Create(Counts[tsPending]));
    Summary.AddPair('dispatched', TJSONNumber.Create(Counts[tsDispatched]));
    Summary.AddPair('done_pass', TJSONNumber.Create(Counts[tsDonePass]));
    Summary.AddPair('done_fail', TJSONNumber.Create(Counts[tsDoneFail]));
    Summary.AddPair('done', TJSONNumber.Create(Counts[tsDone]));
    Summary.AddPair('done_unknown', TJSONNumber.Create(Counts[tsDoneUnknown]));
    if (TotalPass + TotalFail) > 0 then
    begin
      FailRateVal := TotalFail / (TotalPass + TotalFail);
      Summary.AddPair('failure_rate', TJSONNumber.Create(RoundTo(FailRateVal, -4)))
    end
    else
      Summary.AddPair('failure_rate', TJSONNull.Create);
    if HasReports > 0 then
      Summary.AddPair('avg_retry_count', TJSONNumber.Create(RoundTo(TotalRetries / HasReports, -2)))
    else
      Summary.AddPair('avg_retry_count', TJSONNumber.Create(0));
    Summary.AddPair('max_retry_count', TJSONNumber.Create(MaxRetries));
    Root.AddPair('summary', Summary);

    Writeln(Root.Format(2));
  finally
    Root.Free;
  end;
end;

{ ---------- Main ---------- }
var
  WorkDir, OutFormat, Arg: string;
  WatchMs: Int64;
  DoWatch, FirstIteration: Boolean;
  i: Integer;
  Tasks: TArray<TTaskInfo>;
  ws: string;

begin
  try
    WorkDir := GetCurrentDir;
    OutFormat := 'table';
    WatchMs := 0;
    DoWatch := False;
    FirstIteration := True;

    for i := 1 to ParamCount do
    begin
      Arg := ParamStr(i);
      if Arg.StartsWith('--workdir=', True) then
        WorkDir := ExpandFileName(Arg.Substring(10))
      else if Arg.StartsWith('--format=', True) then
      begin
        OutFormat := LowerCase(Arg.Substring(9));
        if (OutFormat <> 'table') and (OutFormat <> 'json') then
        begin
          Writeln(ErrOutput, 'ERROR: invalid --format value: ', OutFormat, ' (expected: table|json)');
          Halt(EXIT_USAGE);
        end;
      end
      else if Arg.StartsWith('--watch=', True) then
      begin
        ws := Arg.Substring(8);
        if (not TryStrToInt64(ws, WatchMs)) or (WatchMs <= 0) then
        begin
          Writeln(ErrOutput, 'ERROR: invalid --watch value: ', ws, ' (expected positive integer ms)');
          Halt(EXIT_USAGE);
        end;
        DoWatch := True;
      end
      else if SameText(Arg, '--help') or SameText(Arg, '-h') or SameText(Arg, '/?') then
      begin
        PrintUsage;
        Halt(EXIT_SUCCESS);
      end
      else if Arg.StartsWith('--', True) or Arg.StartsWith('-', True) then
      begin
        Writeln(ErrOutput, 'ERROR: unknown option: ', Arg);
        PrintUsage;
        Halt(EXIT_USAGE);
      end
      else
      begin
        WorkDir := ExpandFileName(Arg);
      end;
    end;

    if not DirectoryExists(WorkDir) then
    begin
      Writeln(ErrOutput, 'ERROR: working directory not found: ', WorkDir);
      Halt(EXIT_USAGE);
    end;

    while True do
    begin
      if DoWatch and (not FirstIteration) and (OutFormat = 'table') then
        Write(#27'[2J'#27'[H');
      FirstIteration := False;

      if DoWatch and (OutFormat = 'table') then
        Writeln(ErrOutput, Format('[%s] AcpTaskQueueViz - watching %s (refresh every %d ms)', [
          FormatDateTime('yyyy-mm-dd hh:nn:ss', Now), WorkDir, WatchMs]));

      Tasks := ScanTasks(WorkDir);

      if OutFormat = 'json' then
        OutputJSON(Tasks)
      else
        OutputTable(Tasks);

      if not DoWatch then
        Break;

      Sleep(LongInt(WatchMs));
    end;

    ExitCode := EXIT_SUCCESS;

  except
    on E: Exception do
    begin
      Writeln(ErrOutput, 'EXCEPTION: ', E.ClassName, ': ', E.Message);
      ExitCode := EXIT_USAGE;
    end;
  end;
end.
