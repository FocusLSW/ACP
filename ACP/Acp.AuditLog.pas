unit Acp.AuditLog;

{ Structured JSONL audit logger for ACP runs.

  Every line written to the log file is a self-contained, RFC-8259 JSON object
  so it can be parsed line-by-line by any standard JSON parser (jq, Python
  json.loads, Get-Content | ConvertFrom-Json, etc.).

  Design rules:
    - Writing to disk MUST NEVER raise into the caller. All failures are
      swallowed and optionally reported via an error counter.
    - Sensitive values (API keys, bearer tokens, auth headers, password env
      vars) are redacted before serialization.
    - The logger is thread-safe (one critical section).
    - Each RunId is generated once per agent process; every entry carries it
      so multiple concurrent sessions can be told apart. }

interface

uses
  System.SysUtils, System.Classes, System.JSON, System.SyncObjs,
  System.Hash, System.IOUtils, Winapi.Windows;

type
  { Outcome of the agent process for the run summary. aesNotApplicable is
    written as null (no process: injected transport, or none was started). }
  TAcpExitStatus = (aesNotApplicable, aesOk, aesFailed);

  TAcpAuditLog = class
  private
    FLock: TCriticalSection;
    FFilePath: string;
    FStream: TStreamWriter;
    FRunId: string;
    FProtocolVersion: string;
    FOpenOk: Boolean;
    FWriteErrors: Integer;
    FEntryCount: Int64;
    FSequence: Int64;
    FPreviousHash: string;
    FWriteErrorReported: Boolean;
    procedure OpenIfNeeded;
    procedure WriteJsonLine(const Json: TJSONObject);
    procedure WriteJson(const Json: TJSONObject);
  public
    constructor Create(const FilePath, RunId: string);
    destructor Destroy; override;
    procedure SetProtocolVersion(const Version: string);

    { Generic structured entry. EventType is a short stable string such as
      'session_state', 'tool_call', 'permission_decision', 'prompt'. Payload
      is an arbitrary JSON object owned by the caller (will be cloned). }
    procedure WriteEntry(const EventType: string; const Payload: TJSONObject);

    { Write a run summary at shutdown. }
    procedure WriteRunSummary(const SessionCount, AllowCount, DenyCount,
      TimeoutCount, CancelCount, ErrorCount: Integer; ProcessExitOk: Boolean;
      ForceKilled: Boolean = False); overload;
    procedure WriteRunSummary(const SessionCount, AllowCount, DenyCount,
      TimeoutCount, CancelCount, ErrorCount: Integer; ProcessExit: TAcpExitStatus;
      ForceKilled: Boolean); overload;

    { Retention: delete old audit files in the specified directory that match
      the 'acp_audit_*.jsonl' pattern, keeping only the most recent MaxFiles.
      Never deletes the current log file. Returns count of files deleted. }
    class function RetentOldLogs(const LogDir: string; MaxFiles: Integer; const CurrentFile: string): Integer;

    { Convenience helpers }
    procedure RecordSessionState(const AcpSessionId: string; const State: string);
    procedure RecordPrompt(const AcpSessionId: string; const PromptSha1: string;
      const PromptSummaryText: string; DurationMs: Int64; const StopReason: string;
      InputTokens, OutputTokens: Int64);
    procedure RecordPermissionDecision(const AcpSessionId, ToolCallId, ToolName: string;
      ToolKind: Integer; Allowed: Boolean; const OptionId, Reason: string);
    procedure RecordPathDecision(const AcpSessionId, ToolCallId, ToolName: string;
      ToolKind: Integer; const PermissionMode: string; Allowed: Boolean;
      const OptionId, Reason, DenyCategory, NormalizedWorkspace: string;
      const CheckedPaths, NormalizedPaths: TArray<string>;
      const SanitizedArgs: string);
    procedure RecordToolCall(const AcpSessionId, ToolCallId, ToolName: string;
      ToolKind: Integer; const SanitizedArgs: string; StartIso: string;
      DurationMs: Int64; const Status: string; const ResultSummary: string);
    procedure RecordTimeout(const AcpSessionId: string; const Operation: string);
    procedure RecordCancel(const AcpSessionId: string);
    procedure RecordError(const AcpSessionId: string; const ErrorClass, Message_: string);
    procedure RecordExit(const Reason: string; ProcessPid: DWORD; ExitCode: DWORD;
      ForceKilled: Boolean = False);
    procedure RecordInitialize(const AgentName, AgentVersion: string; ProtocolVersion: Integer);
    procedure RecordSessionNew(const AcpSessionId, Cwd: string);
    procedure RecordSessionNewWait(ElapsedMs: Int64; const RequestId: string);

    property FilePath: string read FFilePath;
    property RunId: string read FRunId;
    property OpenOk: Boolean read FOpenOk;
    property WriteErrors: Integer read FWriteErrors;
    property EntryCount: Int64 read FEntryCount;
  end;

{ Redact secrets inside a JSON value string. Returns a new string; does not
  mutate the input. Redaction is conservative: it blanks values whose key
  name looks sensitive AND whose value looks like a secret, and also redacts
  well-known secret substrings inside any string value. }
function SanitizeJsonForAudit(const JsonStr: string): string;

{ SHA-1 hex of a UTF-8 string (used for prompt hashing). }
function Sha1Hex(const S: string): string;

{ Build a short, single-line, sanitized summary of a prompt text. }
function PromptSummary(const Text: string): string;

{ Generate a new run id (timestamp + random suffix). }
function NewRunId: string;

implementation

const
  { Key names (case-insensitive) whose values should be redacted entirely. }
  SensitiveKeyPatterns: array[0..11] of string = (
    'password', 'passwd', 'pwd',
    'token', 'apikey', 'api_key',
    'authorization', 'auth',
    'secret',
    'bearer',
    'cookie',
    'privatekey'
  );

function SanitizeJsonForAudit(const JsonStr: string): string;
{ Redact sensitive values from a JSON string. Uses a conservative key-based
  scan rather than mutating the parsed tree, so it never throws and never
  breaks the JSON structure for downstream parsers. }
  procedure RedactKey(var S: string; const Key: string);
  var
    Search: string;
    Idx, ValueStart, ValueEnd, i: Integer;
    InStr: Boolean;
    Esc: Boolean;
  begin
    Search := '"' + Key + '"';
    Idx := Pos(LowerCase(Search), LowerCase(S));
    while Idx > 0 do
    begin
      ValueEnd := 0;
      { Find the colon after the key }
      i := Idx + Length(Search);
      while (i <= Length(S)) and CharInSet(S[i], [' ', #9, #10, #13]) do Inc(i);
      if (i <= Length(S)) and (S[i] = ':') then
      begin
        Inc(i);
        while (i <= Length(S)) and CharInSet(S[i], [' ', #9, #10, #13]) do Inc(i);
        ValueStart := i;
        if (ValueStart <= Length(S)) and (S[ValueStart] = '"') then
        begin
          { String value: find closing unescaped quote }
          InStr := True;
          Esc := False;
          i := ValueStart + 1;
          while i <= Length(S) do
          begin
            if Esc then
              Esc := False
            else if S[i] = '\' then
              Esc := True
            else if S[i] = '"' then
            begin
              ValueEnd := i;
              Break;
            end;
            Inc(i);
          end;
          if ValueEnd > ValueStart then
          begin
            S := Copy(S, 1, ValueStart) + '[REDACTED]' + Copy(S, ValueEnd, MaxInt);
            Idx := Pos(LowerCase(Search), LowerCase(S), ValueStart + Length('[REDACTED]'));
            Continue;
          end;
        end;
      end;
      Idx := Pos(LowerCase(Search), LowerCase(S), Idx + Length(Search));
    end;
  end;
  { Redact a "Bearer <token>" sequence wherever it appears, including the
    following non-whitespace token (covers raw Authorization header strings
    that may end up in logs). }
  procedure RedactBearerTokens(var S: string);
  var
    L: string;
    Idx, TokStart, TokEnd, i: Integer;
  begin
    L := LowerCase(S);
    Idx := Pos('bearer', L);
    while Idx > 0 do
    begin
      { Only match a whole word "bearer" (not e.g. "bearerman") }
      if (Idx > 1) and CharInSet(S[Idx - 1], ['a'..'z', 'A'..'Z', '_']) then
      begin
        Idx := Pos('bearer', L, Idx + 1);
        Continue;
      end;
      i := Idx + 6;
      { Skip whitespace after "Bearer" }
      while (i <= Length(S)) and CharInSet(S[i], [' ', #9]) do Inc(i);
      TokStart := i;
      { Consume the token (non-whitespace run) }
      while (i <= Length(S)) and not CharInSet(S[i], [' ', #9, #10, #13, ',', '"', ']', '}', ';']) do
        Inc(i);
      TokEnd := i;
      if TokEnd > TokStart then
      begin
        S := Copy(S, 1, Idx - 1) + '[REDACTED]' + Copy(S, TokEnd, MaxInt);
        L := LowerCase(S);
        Idx := Pos('bearer', L, Idx + Length('[REDACTED]'));
      end
      else
        Idx := Pos('bearer', L, Idx + 1);
    end;
  end;
var
  i: Integer;
begin
  Result := JsonStr;
  for i := Low(SensitiveKeyPatterns) to High(SensitiveKeyPatterns) do
    RedactKey(Result, SensitiveKeyPatterns[i]);
  RedactBearerTokens(Result);
end;

function Sha1Hex(const S: string): string;
begin
  Result := THashSHA1.GetHashString(S);
end;

function PromptSummary(const Text: string): string;
const
  MaxLen = 120;
var
  OneLine: string;
begin
  OneLine := StringReplace(Text, #13#10, ' ', [rfReplaceAll]);
  OneLine := StringReplace(OneLine, #10, ' ', [rfReplaceAll]);
  OneLine := StringReplace(OneLine, #13, ' ', [rfReplaceAll]);
  if Length(OneLine) > MaxLen then
    OneLine := Copy(OneLine, 1, MaxLen) + '...';
  Result := OneLine;
end;

function NewRunId: string;
begin
  Result := FormatDateTime('yyyymmddhhnnss', Now) + '-' +
    IntToHex(Random(MaxInt), 4) + IntToHex(Random(MaxInt), 4);
end;

{ TAcpAuditLog }

constructor TAcpAuditLog.Create(const FilePath, RunId: string);
begin
  inherited Create;
  FLock := TCriticalSection.Create;
  FFilePath := FilePath;
  if RunId <> '' then
    FRunId := RunId
  else
    FRunId := NewRunId;
  FStream := nil;
  FOpenOk := False;
  FWriteErrors := 0;
  FEntryCount := 0;
  FSequence := 0;
  FPreviousHash := '';
  FWriteErrorReported := False;
end;

destructor TAcpAuditLog.Destroy;
begin
  FLock.Enter;
  try
    try
      if Assigned(FStream) then
      begin
        FStream.Flush;
        FreeAndNil(FStream);
      end;
    except
    end;
  finally
    FLock.Leave;
  end;
  FLock.Free;
  inherited;
end;

procedure TAcpAuditLog.OpenIfNeeded;
var
  Dir: string;
begin
  if FOpenOk or Assigned(FStream) then Exit;
  try
    Dir := ExtractFilePath(FFilePath);
    if (Dir <> '') and not DirectoryExists(Dir) then
      ForceDirectories(Dir);
    FStream := TStreamWriter.Create(FFilePath, True, TEncoding.UTF8);
    FStream.NewLine := #10;
    FStream.AutoFlush := True;
    FOpenOk := True;
  except
    FOpenOk := False;
    FreeAndNil(FStream);
    Inc(FWriteErrors);
  end;
end;

procedure TAcpAuditLog.SetProtocolVersion(const Version: string);
begin
  FProtocolVersion := Version;
end;

procedure TAcpAuditLog.WriteJsonLine(const Json: TJSONObject);
var
  Line: string;
begin
  FLock.Enter;
  try
    OpenIfNeeded;
    if not FOpenOk or not Assigned(FStream) then Exit;
    try
      Line := Json.ToJSON;
      FStream.WriteLine(Line);
      Inc(FEntryCount);
    except
      Inc(FWriteErrors);
      if not FWriteErrorReported then
      begin
        try
          Writeln(ErrOutput, 'ACP audit log: write failed (subsequent errors suppressed)');
        except
        end;
        FWriteErrorReported := True;
      end;
    end;
  finally
    FLock.Leave;
  end;
end;

procedure TAcpAuditLog.WriteJson(const Json: TJSONObject);
begin
  WriteJsonLine(Json);
end;

procedure TAcpAuditLog.WriteEntry(const EventType: string; const Payload: TJSONObject);
var
  Entry, OwnedPayload: TJSONObject;
  LineStr, RecordHash: string;
begin
  Entry := TJSONObject.Create;
  try
    Inc(FSequence);
    Entry.AddPair('ts', FormatDateTime('yyyy-mm-dd"T"hh:nn:ss.zzz', Now));
    Entry.AddPair('sequence', TJSONNumber.Create(FSequence));
    Entry.AddPair('run_id', FRunId);
    Entry.AddPair('event', EventType);
    if FProtocolVersion <> '' then
      Entry.AddPair('protocol_version', FProtocolVersion);
    if FPreviousHash <> '' then
      Entry.AddPair('previous_hash', FPreviousHash);
    if Assigned(Payload) then
    begin
      OwnedPayload := (Payload.Clone as TJSONObject);
      Entry.AddPair('payload', OwnedPayload);
    end
    else
      Entry.AddPair('payload', TJSONObject.Create);

    { Compute record_hash = SHA-1 of the complete entry (without record_hash field) }
    LineStr := Entry.ToJSON;
    RecordHash := THashSHA1.GetHashString(LineStr);
    Entry.AddPair('record_hash', RecordHash);

    { Update previous_hash for next entry }
    FPreviousHash := RecordHash;

    WriteJsonLine(Entry);
  finally
    Entry.Free;
  end;
end;

procedure TAcpAuditLog.RecordSessionState(const AcpSessionId: string; const State: string);
var
  P: TJSONObject;
begin
  P := TJSONObject.Create;
  P.AddPair('acp_session_id', AcpSessionId);
  P.AddPair('state', State);
  WriteEntry('session_state', P);
  P.Free;
end;

procedure TAcpAuditLog.RecordPrompt(const AcpSessionId: string; const PromptSha1: string;
  const PromptSummaryText: string; DurationMs: Int64; const StopReason: string;
  InputTokens, OutputTokens: Int64);
var
  P: TJSONObject;
begin
  P := TJSONObject.Create;
  P.AddPair('acp_session_id', AcpSessionId);
  P.AddPair('prompt_sha1', PromptSha1);
  P.AddPair('prompt_summary', PromptSummaryText);
  P.AddPair('duration_ms', TJSONNumber.Create(DurationMs));
  P.AddPair('stop_reason', StopReason);
  P.AddPair('input_tokens', TJSONNumber.Create(InputTokens));
  P.AddPair('output_tokens', TJSONNumber.Create(OutputTokens));
  WriteEntry('prompt', P);
  P.Free;
end;

procedure TAcpAuditLog.RecordPermissionDecision(const AcpSessionId, ToolCallId, ToolName: string;
  ToolKind: Integer; Allowed: Boolean; const OptionId, Reason: string);
var
  P: TJSONObject;
begin
  P := TJSONObject.Create;
  P.AddPair('acp_session_id', AcpSessionId);
  P.AddPair('tool_call_id', ToolCallId);
  P.AddPair('tool_name', ToolName);
  P.AddPair('tool_kind', TJSONNumber.Create(ToolKind));
  P.AddPair('allowed', TJSONBool.Create(Allowed));
  P.AddPair('option_id', OptionId);
  P.AddPair('reason', Reason);
  WriteEntry('permission_decision', P);
  P.Free;
end;

procedure TAcpAuditLog.RecordPathDecision(const AcpSessionId, ToolCallId, ToolName: string;
  ToolKind: Integer; const PermissionMode: string; Allowed: Boolean;
  const OptionId, Reason, DenyCategory, NormalizedWorkspace: string;
  const CheckedPaths, NormalizedPaths: TArray<string>;
  const SanitizedArgs: string);
var
  P: TJSONObject;
  CheckedArr, NormalizedArr: TJSONArray;
  i: Integer;
  ArgsSanitized: string;
begin
  P := TJSONObject.Create;
  P.AddPair('acp_session_id', AcpSessionId);
  P.AddPair('tool_call_id', ToolCallId);
  P.AddPair('tool_name', ToolName);
  P.AddPair('tool_kind', TJSONNumber.Create(ToolKind));
  P.AddPair('permission_mode', PermissionMode);
  P.AddPair('allowed', TJSONBool.Create(Allowed));
  P.AddPair('option_id', OptionId);
  P.AddPair('reason', Reason);
  P.AddPair('deny_category', DenyCategory);
  P.AddPair('workspace_root', NormalizedWorkspace);

  { Original paths - sanitized to remove any embedded secrets (rare but possible) }
  CheckedArr := TJSONArray.Create;
  for i := 0 to High(CheckedPaths) do
    CheckedArr.Add(SanitizeJsonForAudit('"' + CheckedPaths[i] + '"'));
  P.AddPair('checked_paths', CheckedArr);

  { Normalized paths - these are canonical forms, safe to log in full }
  NormalizedArr := TJSONArray.Create;
  for i := 0 to High(NormalizedPaths) do
    NormalizedArr.Add(NormalizedPaths[i]);
  P.AddPair('normalized_paths', NormalizedArr);

  { Arguments - already sanitized by caller, but double-check }
  ArgsSanitized := SanitizeJsonForAudit(SanitizedArgs);
  if ArgsSanitized = '' then ArgsSanitized := '{}';
  P.AddPair('args_sanitized', ArgsSanitized);

  WriteEntry('path_decision', P);
  P.Free;
end;

procedure TAcpAuditLog.RecordToolCall(const AcpSessionId, ToolCallId, ToolName: string;
  ToolKind: Integer; const SanitizedArgs: string; StartIso: string;
  DurationMs: Int64; const Status: string; const ResultSummary: string);
var
  P: TJSONObject;
begin
  P := TJSONObject.Create;
  P.AddPair('acp_session_id', AcpSessionId);
  P.AddPair('tool_call_id', ToolCallId);
  P.AddPair('tool_name', ToolName);
  P.AddPair('tool_kind', TJSONNumber.Create(ToolKind));
  P.AddPair('args', SanitizedArgs);
  P.AddPair('start_iso', StartIso);
  P.AddPair('duration_ms', TJSONNumber.Create(DurationMs));
  P.AddPair('status', Status);
  P.AddPair('result', ResultSummary);
  WriteEntry('tool_call', P);
  P.Free;
end;

procedure TAcpAuditLog.RecordTimeout(const AcpSessionId: string; const Operation: string);
var
  P: TJSONObject;
begin
  P := TJSONObject.Create;
  P.AddPair('acp_session_id', AcpSessionId);
  P.AddPair('operation', Operation);
  WriteEntry('timeout', P);
  P.Free;
end;

procedure TAcpAuditLog.RecordCancel(const AcpSessionId: string);
var
  P: TJSONObject;
begin
  P := TJSONObject.Create;
  P.AddPair('acp_session_id', AcpSessionId);
  WriteEntry('cancel', P);
  P.Free;
end;

procedure TAcpAuditLog.RecordError(const AcpSessionId: string; const ErrorClass, Message_: string);
var
  P: TJSONObject;
begin
  P := TJSONObject.Create;
  P.AddPair('acp_session_id', AcpSessionId);
  P.AddPair('error_class', ErrorClass);
  P.AddPair('message', Message_);
  WriteEntry('error', P);
  P.Free;
end;

procedure TAcpAuditLog.RecordExit(const Reason: string; ProcessPid: DWORD; ExitCode: DWORD;
  ForceKilled: Boolean);
var
  P: TJSONObject;
begin
  P := TJSONObject.Create;
  P.AddPair('reason', Reason);
  P.AddPair('pid', TJSONNumber.Create(ProcessPid));
  P.AddPair('exit_code', TJSONNumber.Create(ExitCode));
  P.AddPair('force_killed', TJSONBool.Create(ForceKilled));
  WriteEntry('exit', P);
  P.Free;
end;

procedure TAcpAuditLog.RecordInitialize(const AgentName, AgentVersion: string; ProtocolVersion: Integer);
var
  P: TJSONObject;
begin
  P := TJSONObject.Create;
  P.AddPair('agent_name', AgentName);
  P.AddPair('agent_version', AgentVersion);
  P.AddPair('protocol_version', TJSONNumber.Create(ProtocolVersion));
  WriteEntry('initialize', P);
  P.Free;
end;

procedure TAcpAuditLog.RecordSessionNew(const AcpSessionId, Cwd: string);
var
  P: TJSONObject;
begin
  P := TJSONObject.Create;
  P.AddPair('acp_session_id', AcpSessionId);
  P.AddPair('cwd', Cwd);
  WriteEntry('session_new', P);
  P.Free;
end;

procedure TAcpAuditLog.RecordSessionNewWait(ElapsedMs: Int64; const RequestId: string);
var
  P: TJSONObject;
begin
  P := TJSONObject.Create;
  P.AddPair('method', 'session/new');
  P.AddPair('request_id', RequestId);
  P.AddPair('elapsed_ms', TJSONNumber.Create(ElapsedMs));
  WriteEntry('session_new_wait', P);
  P.Free;
end;

procedure TAcpAuditLog.WriteRunSummary(const SessionCount, AllowCount, DenyCount,
  TimeoutCount, CancelCount, ErrorCount: Integer; ProcessExitOk: Boolean;
  ForceKilled: Boolean);
var
  Status: TAcpExitStatus;
begin
  if ProcessExitOk then
    Status := aesOk
  else
    Status := aesFailed;
  WriteRunSummary(SessionCount, AllowCount, DenyCount, TimeoutCount,
    CancelCount, ErrorCount, Status, ForceKilled);
end;

procedure TAcpAuditLog.WriteRunSummary(const SessionCount, AllowCount, DenyCount,
  TimeoutCount, CancelCount, ErrorCount: Integer; ProcessExit: TAcpExitStatus;
  ForceKilled: Boolean);
var
  P: TJSONObject;
begin
  P := TJSONObject.Create;
  P.AddPair('session_count', TJSONNumber.Create(SessionCount));
  P.AddPair('allow_count', TJSONNumber.Create(AllowCount));
  P.AddPair('deny_count', TJSONNumber.Create(DenyCount));
  P.AddPair('timeout_count', TJSONNumber.Create(TimeoutCount));
  P.AddPair('cancel_count', TJSONNumber.Create(CancelCount));
  P.AddPair('error_count', TJSONNumber.Create(ErrorCount));
  if ProcessExit = aesNotApplicable then
    P.AddPair('process_exit_ok', TJSONNull.Create)
  else
    P.AddPair('process_exit_ok', TJSONBool.Create(ProcessExit = aesOk));
  P.AddPair('force_killed', TJSONBool.Create(ForceKilled));
  P.AddPair('total_entries', TJSONNumber.Create(FEntryCount));
  P.AddPair('write_errors', TJSONNumber.Create(FWriteErrors));
  P.AddPair('clean_shutdown', TJSONBool.Create(FWriteErrors = 0));
  WriteEntry('run_summary', P);
  P.Free;
end;

class function TAcpAuditLog.RetentOldLogs(const LogDir: string; MaxFiles: Integer; const CurrentFile: string): Integer;
var
  Files: TArray<string>;
  Sorted: TStringList;
  i, ToDelete: Integer;
  FullPath: string;
  CurrentInList: Integer;
begin
  Result := 0;
  if (LogDir = '') or (MaxFiles <= 0) then Exit;
  if not DirectoryExists(LogDir) then Exit;

  { Only match files matching 'acp_audit_*.jsonl' to prevent accidental deletion }
  Files := TDirectory.GetFiles(LogDir, 'acp_audit_*.jsonl');
  if Length(Files) <= MaxFiles then Exit;

  Sorted := TStringList.Create;
  try
    for i := Low(Files) to High(Files) do
      Sorted.Add(Files[i]);
    Sorted.Sort;

    { We want to keep the newest MaxFiles files (last in sorted order) plus
      the current file if it's in the list. Delete the oldest ones. }
    CurrentInList := -1;
    for i := 0 to Sorted.Count - 1 do
      if SameText(Sorted[i], CurrentFile) then
      begin
        CurrentInList := i;
        Break;
      end;

    ToDelete := Length(Files) - MaxFiles;
    for i := 0 to ToDelete - 1 do
    begin
      FullPath := Sorted[i];
      { Never delete the current log file }
      if SameText(FullPath, CurrentFile) then Continue;
      try
        TFile.Delete(FullPath);
        Inc(Result);
      except
        { ignore deletion errors }
      end;
    end;
  finally
    Sorted.Free;
  end;
end;

end.
