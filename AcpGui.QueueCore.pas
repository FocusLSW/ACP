unit AcpGui.QueueCore;

{ Pure-logic unit for ACP task-queue visualization. Extracted verbatim
  (adapted to library form) from AcpTaskQueueViz.dpr, which was verified
  under task QUEUE01 (PASS, with one rework). Absolutely read-only: never
  modifies or deletes any file.

  Usage: call ScanTasks(WorkDir) to get an array of TTaskInfo rows + a
  TQueueSummary struct that the GUI can bind directly to a TListView. }

interface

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
  { Chinese keyword constants (UTF-16 code points to avoid source encoding
    issues) — same values as in AcpTaskQueueViz.dpr. }
  S_ROLE     = #$89D2#$8272;       { 角色 }
  S_CONCL    = #$7ED3#$8BBA;       { 结论 }
  S_PASS_CN  = #$901A#$8FC7;       { 通过 }
  S_FAIL_CN  = #$5931#$8D25;       { 失败 }
  S_COLON_CN = #$FF1A;             { ： full-width colon }

type
  TTaskStatus = (tsPending, tsDispatched, tsDonePass, tsDoneFail, tsDone, tsDoneUnknown);

const
  STATUS_STR: array[TTaskStatus] of string = (
    'PENDING', 'DISPATCHED', 'DONE_PASS', 'DONE_FAIL', 'DONE', 'DONE_UNKNOWN'
  );

type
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

  TQueueSummary = record
    TotalTasks: Integer;
    Pending: Integer;
    Dispatched: Integer;
    DonePass: Integer;
    DoneFail: Integer;
    Done: Integer;
    DoneUnknown: Integer;
    FailRate: string;     { 'N/A' if no PASS+FAIL samples }
    AvgRetry: string;
    MaxRetry: Integer;
  end;

{ Main entry: scan tasks & reports and build the row array + summary. }
function ScanTasks(const WorkDir: string; out Summary: TQueueSummary): TArray<TTaskInfo>;

{ Exposed helper kept for cross-reference: same conclusion extraction used
  by the CLI tool. Returns 'PASS'/'FAIL'/'DONE' or '' (ambiguous). }
function ExtractConclusion(const ReportFile: string; IsVerify: Boolean): string;

{ Read a text file with fmShareDenyNone (tolerates concurrent writes).
  Returns the full content, or a truncated version + notice if the file
  exceeds MaxBytes. Returns '' on error. Sets OutTruncated to True if
  content was cut. Never raises. }
function LoadTextFileSafe(const FileName: string; out OutTruncated: Boolean;
  MaxBytes: Int64 = 5242880): string;

implementation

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
      P := Pos(S_ROLE, S);
      if P > 0 then
      begin
        P2 := P + 2; { LengthOf('角色') = 2 in Delphi (2 WideChars) }
        while (P2 <= Length(S)) and ((S[P2] = ' ') or (S[P2] = #9)) do
          Inc(P2);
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

{ ---------- Helper: word-boundary PASS check ---------- }
function ContainsWordPass(const S: string): Boolean;
begin
  Result := TRegEx.IsMatch(S, '\bpass\b', [roIgnoreCase]);
end;

{ ---------- Helper: word-boundary FAIL check ---------- }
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
      if (TotalFail > 0) and (TotalPass = 0) then Exit('FAIL');
      Exit('DONE');
    end;
  finally
    Lines.Free;
  end;
end;

{ ---------- Parse optional YAML frontmatter at the very top of a report.

  Returns True (HasFrontmatter) iff the file's first non-empty-trimmed line is
  exactly '---' and a matching closing '---' is found on a subsequent line.
  OutVerdict is set to 'PASS'/'FAIL'/'DONE' only when a valid verdict line is
  found inside the block; otherwise '' (caller must fall back to
  ExtractConclusion). OutRetryOf is set to the declared retry_of value when
  that field is present and not null/~/empty; otherwise ''.

  This is intentionally a flat key:value scanner — no nested YAML, no library.
  Per STATUS01 design: a present & valid verdict is authoritative; anything
  missing/invalid yields '' so callers transparently fall back to the
  existing ExtractConclusion/GroupKeyOf heuristic path. The existing
  ExtractConclusion / GroupKeyOf / IsConclusionLine / Contains* helpers are
  NOT modified — this is a pure pre-check layer. }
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
function ScanTasks(const WorkDir: string; out Summary: TQueueSummary): TArray<TTaskInfo>;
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
  Counts: array[TTaskStatus] of Integer;
  TotalRetries, MaxRetries, HasReports: Integer;
  St: TTaskStatus;
  TotalTasks, TotalPass, TotalFail: Integer;
begin
  for St := Low(TTaskStatus) to High(TTaskStatus) do
    Counts[St] := 0;
  TotalRetries := 0;
  MaxRetries := 0;
  HasReports := 0;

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
    begin
      Results[Idx] := TempList[Idx];
      Inc(Counts[Results[Idx].Status]);
      if Results[Idx].ReportVersionCount > 0 then
      begin
        Inc(HasReports);
        TotalRetries := TotalRetries + Results[Idx].RetryCount;
        if Results[Idx].RetryCount > MaxRetries then
          MaxRetries := Results[Idx].RetryCount;
      end;
    end;

    { Build summary }
    TotalTasks := Length(Results);
    TotalPass := Counts[tsDonePass];
    TotalFail := Counts[tsDoneFail];

    Summary.TotalTasks := TotalTasks;
    Summary.Pending := Counts[tsPending];
    Summary.Dispatched := Counts[tsDispatched];
    Summary.DonePass := Counts[tsDonePass];
    Summary.DoneFail := Counts[tsDoneFail];
    Summary.Done := Counts[tsDone];
    Summary.DoneUnknown := Counts[tsDoneUnknown];
    Summary.MaxRetry := MaxRetries;

    if (TotalPass + TotalFail) > 0 then
      Summary.FailRate := FormatFloat('0.0%', TotalFail / (TotalPass + TotalFail) * 100)
    else
      Summary.FailRate := 'N/A';

    if HasReports > 0 then
      Summary.AvgRetry := FormatFloat('0.0', TotalRetries / HasReports)
    else
      Summary.AvgRetry := '0';
  finally
    TempList.Free;
    TaskDict.Free;
    ReportCount.Free;
    ReportLatest.Free;
    ReportLatestTime.Free;
  end;

  Result := Results;
end;

{ ---------- Safe file reader with size cap and share-deny-none ---------- }
function LoadTextFileSafe(const FileName: string; out OutTruncated: Boolean;
  MaxBytes: Int64 = 5242880): string;
var
  Fs: TFileStream;
  ReadSize: Int64;
  Bytes: TBytes;
  Str: string;
begin
  OutTruncated := False;
  Result := '';
  if FileName = '' then Exit;
  if not FileExists(FileName) then Exit;
  try
    Fs := TFileStream.Create(FileName, fmOpenRead or fmShareDenyNone);
    try
      if Fs.Size > MaxBytes then
      begin
        OutTruncated := True;
        ReadSize := MaxBytes;
      end
      else
        ReadSize := Fs.Size;
      SetLength(Bytes, ReadSize);
      if ReadSize > 0 then
        Fs.ReadBuffer(Bytes[0], ReadSize);
    finally
      Fs.Free;
    end;
    Str := TEncoding.UTF8.GetString(Bytes);
    if OutTruncated then
      Str := Str + #13#10#13#10 +
        Format('--- 文件过大，仅显示前 %d 字节 ---', [MaxBytes]);
    Result := Str;
  except
    Result := '';
  end;
end;

end.
