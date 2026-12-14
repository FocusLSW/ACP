unit Acp.Permissions;

interface

uses
  System.SysUtils, System.Classes, System.JSON, System.SyncObjs,
  Acp.Types, Acp.Errors, Acp.JsonUtils, Acp.JsonRpc, Acp.Logging,
  Acp.PathFence;

type
  TAcpPermissionOption = record
    OptionId: string;
    Name: string;
    Kind: TPermissionOptionKind;
  end;

  { Full description of a tool that wants to run. The agent sends a subset of
    these fields in the session/request_permission params.toolCall object; any
    missing field is left empty/unknown so the policy can still make a decision
    based on what is available. }
  TAcpPermissionRequest = class
  private
    FSessionId: string;
    FToolCallId: string;
    FOptions: TArray<TAcpPermissionOption>;
    FToolName: string;
    FToolKind: TToolCallKind;
    FToolTitle: string;
    FToolArgumentsJson: string;
    FWorkingDirectory: string;
  public
    property SessionId: string read FSessionId write FSessionId;
    property ToolCallId: string read FToolCallId write FToolCallId;
    property Options: TArray<TAcpPermissionOption> read FOptions write FOptions;
    property ToolName: string read FToolName write FToolName;
    property ToolKind: TToolCallKind read FToolKind write FToolKind;
    property ToolTitle: string read FToolTitle write FToolTitle;
    property ToolArgumentsJson: string read FToolArgumentsJson write FToolArgumentsJson;
    property WorkingDirectory: string read FWorkingDirectory write FWorkingDirectory;
  end;

  { A policy decision. Allowed indicates whether the tool may run; OptionId is
    the option that should be selected (when Allowed) or rejected (when not);
    Reason is always populated so callers can record WHY a decision was made.
    DenyCategory is a machine-readable reason for path-based denials. }
  TAcpPermissionDecision = record
    Outcome: TPermissionOutcome;
    OptionId: string;
    Allowed: Boolean;
    Reason: string;
    DenyCategory: TPathDenyCategory;
    FenceResult: TPathFenceResult;
    class function CreateAllowed(const OptionId, Reason: string): TAcpPermissionDecision; static;
    class function CreateDenied(const OptionId, Reason: string): TAcpPermissionDecision; static;
    class function CreateDeniedWithCategory(const OptionId, Reason: string;
      Cat: TPathDenyCategory; const FenceRes: TPathFenceResult): TAcpPermissionDecision; static;
    class function CreateCancelled(const Reason: string): TAcpPermissionDecision; static;
  end;

  IAcpPermissionPolicy = interface
    ['{B3C4D5E6-7F8A-9B0C-1D2E-3F4A5B6C7D80}']
    function Decide(const Request: TAcpPermissionRequest): TAcpPermissionDecision;
  end;

  TAcpInteractivePermissionPolicy = class(TInterfacedObject, IAcpPermissionPolicy)
  public
    function Decide(const Request: TAcpPermissionRequest): TAcpPermissionDecision;
  end;

  { Preserves the historical "auto-allow everything" behaviour. Equivalent to
    pmFullAccess. Kept for backward compatibility. }
  TAcpAutoAllowPolicy = class(TInterfacedObject, IAcpPermissionPolicy)
  public
    function Decide(const Request: TAcpPermissionRequest): TAcpPermissionDecision;
  end;

  TAcpDenyAllPolicy = class(TInterfacedObject, IAcpPermissionPolicy)
  public
    function Decide(const Request: TAcpPermissionRequest): TAcpPermissionDecision;
  end;

  { Mode-based policy. Enforces ReadOnly / WorkspaceWrite / FullAccess.
    WorkspaceWrite uses TAcpPathFence to validate every extracted path and
    working directory against the workspace root. Every decision includes a
    human-readable reason and a machine-readable deny category.
    WorkspaceWrite defaults to denying arbitrary shell commands. }
  TAcpModeBasedPermissionPolicy = class(TInterfacedObject, IAcpPermissionPolicy)
  private
    FMode: TAcpPermissionMode;
    FWorkspaceRoot: string;
    FFence: TAcpPathFence;
    FExecPolicy: TAcpExecPolicy;
    FProtectedPaths: TAcpProtectedPaths;
    FAllowUnsafeShell: Boolean;
    function FindOption(const Req: TAcpPermissionRequest; WantAllow: Boolean): TAcpPermissionOption;
    function BuildReason(const Req: TAcpPermissionRequest; const Verdict: string): string;
    function DecideWorkspaceWrite(const Request: TAcpPermissionRequest): TAcpPermissionDecision;
    function ExtractToolPaths(const Request: TAcpPermissionRequest;
      out Paths: TArray<string>; out WorkDir: string; out Command: string;
      out ExePath: string; out Args: TArray<string>;
      out IsExecute: Boolean): Boolean;
    function MakeDeny(const Request: TAcpPermissionRequest;
      const FenceRes: TPathFenceResult): TAcpPermissionDecision;
  public
    constructor Create(Mode: TAcpPermissionMode; const WorkspaceRoot: string = '');
    destructor Destroy; override;
    function Decide(const Request: TAcpPermissionRequest): TAcpPermissionDecision;
    property Mode: TAcpPermissionMode read FMode;
    property WorkspaceRoot: string read FWorkspaceRoot;
    property Fence: TAcpPathFence read FFence;
    property ExecPolicy: TAcpExecPolicy read FExecPolicy write FExecPolicy;
    property ProtectedPaths: TAcpProtectedPaths read FProtectedPaths write FProtectedPaths;
    property AllowUnsafeShell: Boolean read FAllowUnsafeShell write FAllowUnsafeShell;
  end;

function ParsePermissionOptions(const Arr: TJSONArray): TArray<TAcpPermissionOption>;
function PermissionOptionKindFromString(const S: string): TPermissionOptionKind;
function IsWriteLikeKind(Kind: TToolCallKind): Boolean;

{ Extract path-like values from a tool's arguments JSON. Returns all string
  values found under known path-field names. Also extracts working directory
  and command fields. Used by the policy and by tests. }
procedure ExtractPathsFromArguments(const ArgsJson: string;
  out Paths: TArray<string>; out WorkDir: string; out Command: string);

implementation

const
  { Field names (case-insensitive) that carry single file paths in toolCall.arguments. }
  SinglePathFields: array[0..8] of string = (
    'path', 'file', 'filePath', 'filepath', 'filename',
    'source', 'destination', 'target', 'dest'
  );

  { Field names that carry arrays of paths. }
  ArrayPathFields: array[0..2] of string = (
    'paths', 'files', 'sources'
  );

  { Field names that carry a working directory. }
  WorkDirFields: array[0..3] of string = (
    'cwd', 'workingDir', 'workdir', 'workingDirectory'
  );

  { Field names that carry a command string for execute-type tools. }
  CommandFields: array[0..3] of string = (
    'command', 'cmd', 'shell', 'script'
  );

  { Tool names (lowercase) that are recognized as file-edit tools. }
  EditToolNames: array[0..7] of string = (
    'edit', 'write', 'create', 'mkdir', 'touch',
    'apply_patch', 'applypatch', 'patch'
  );

  { Tool names that are recognized as read-only tools. }
  ReadToolNames: array[0..5] of string = (
    'read', 'cat', 'list', 'ls', 'glob', 'grep'
  );

  { Tool names that are recognized as move/copy/rename tools. }
  MoveToolNames: array[0..4] of string = (
    'move', 'rename', 'copy', 'cp', 'mv'
  );

  { Tool names that are recognized as delete tools. }
  DeleteToolNames: array[0..2] of string = (
    'delete', 'rm', 'remove'
  );

  { Tool names that are recognized as execute/shell tools. }
  ExecuteToolNames: array[0..5] of string = (
    'execute', 'bash', 'shell', 'powershell', 'pwsh', 'cmd'
  );

function MatchesName(const Value: string; const Names: array of string): Boolean;
var
  LVal: string;
  i: Integer;
begin
  LVal := LowerCase(Trim(Value));
  for i := Low(Names) to High(Names) do
    if LVal = Names[i] then Exit(True);
  Result := False;
end;

function ContainsName(const Value: string; const Names: array of string): Boolean;
var
  LVal: string;
  i: Integer;
begin
  LVal := LowerCase(Trim(Value));
  for i := Low(Names) to High(Names) do
    if Pos(Names[i], LVal) > 0 then Exit(True);
  Result := False;
end;

function PermissionOptionKindFromString(const S: string): TPermissionOptionKind;
begin
  if S = 'allow_once' then Result := pokAllowOnce
  else if S = 'allow_always' then Result := pokAllowAlways
  else if S = 'reject_once' then Result := pokRejectOnce
  else if S = 'reject_always' then Result := pokRejectAlways
  else Result := pokAllowOnce;
end;

function ParsePermissionOptions(const Arr: TJSONArray): TArray<TAcpPermissionOption>;
var
  i: Integer;
  Obj: TJSONObject;
  IdVal, NameVal, KindVal: string;
begin
  SetLength(Result, Arr.Count);
  for i := 0 to Arr.Count - 1 do
  begin
    if Arr.Items[i] is TJSONObject then
    begin
      Obj := Arr.Items[i] as TJSONObject;
      TryGetString(Obj, 'optionId', IdVal);
      TryGetString(Obj, 'name', NameVal);
      TryGetString(Obj, 'kind', KindVal);
      Result[i].OptionId := IdVal;
      Result[i].Name := NameVal;
      Result[i].Kind := PermissionOptionKindFromString(KindVal);
    end;
  end;
end;

function IsWriteLikeKind(Kind: TToolCallKind): Boolean;
begin
  Result := Kind in [tckEdit, tckDelete, tckMove, tckExecute, tckFetch, tckOther];
end;

procedure ExtractPathsFromArguments(const ArgsJson: string;
  out Paths: TArray<string>; out WorkDir: string; out Command: string);
var
  Obj: TJSONObject;
  i: Integer;
  FieldName, StrVal: string;
  Arr: TJSONArray;
  Val: TJSONValue;
  PathList: TStringList;
begin
  Paths := nil;
  WorkDir := '';
  Command := '';
  PathList := TStringList.Create;
  try
    if Trim(ArgsJson) = '' then Exit;
    Obj := ParseJsonLenient(ArgsJson);
    if not Assigned(Obj) then Exit;
    try
      { Working directory fields }
      for i := Low(WorkDirFields) to High(WorkDirFields) do
      begin
        if TryGetString(Obj, WorkDirFields[i], StrVal) and (StrVal <> '') then
        begin
          WorkDir := StrVal;
          Break;
        end;
      end;

      { Command fields }
      for i := Low(CommandFields) to High(CommandFields) do
      begin
        if TryGetString(Obj, CommandFields[i], StrVal) and (StrVal <> '') then
        begin
          Command := StrVal;
          Break;
        end;
      end;

      { Single-path fields }
      for i := Low(SinglePathFields) to High(SinglePathFields) do
      begin
        FieldName := SinglePathFields[i];
        if TryGetString(Obj, FieldName, StrVal) and (StrVal <> '') then
          PathList.Add(StrVal);
      end;

      { Array-path fields }
      for i := Low(ArrayPathFields) to High(ArrayPathFields) do
      begin
        FieldName := ArrayPathFields[i];
        if TryGetArray(Obj, FieldName, Arr) then
        begin
          for var j := 0 to Arr.Count - 1 do
          begin
            Val := Arr.Items[j];
            if Val is TJSONString then
            begin
              StrVal := (Val as TJSONString).Value;
              if StrVal <> '' then PathList.Add(StrVal);
            end;
          end;
        end;
      end;

      { apply_patch: the "content" or "patch" field may contain file paths as
        part of a unified diff. We cannot parse the full diff here, but if the
        arguments contain a "file" field we already captured it. If they only
        contain a "content" field, we try to extract "+++" / "---" headers. }
      if TryGetString(Obj, 'content', StrVal) and (StrVal <> '') then
      begin
        { Look for +++ b/path or --- a/path lines }
        var Lines := StrVal.Split([#10, #13]);
        for var L in Lines do
        begin
          var TL := Trim(L);
          if TL.StartsWith('+++ ') or TL.StartsWith('--- ') then
          begin
            var Fp := Copy(TL, 5, MaxInt);
            { Strip "b/" or "a/" prefix }
            if Fp.StartsWith('a/') or Fp.StartsWith('b/') then
              Fp := Copy(Fp, 3, MaxInt);
            if (Fp <> '') and (Fp <> '/dev/null') then
              PathList.Add(Fp);
          end;
        end;
      end;

    finally
      Obj.Free;
    end;

    Paths := PathList.ToStringArray;
  finally
    PathList.Free;
  end;
end;

{ TAcpPermissionDecision }

class function TAcpPermissionDecision.CreateAllowed(const OptionId, Reason: string): TAcpPermissionDecision;
begin
  Result.Outcome := poSelected;
  Result.OptionId := OptionId;
  Result.Allowed := True;
  Result.Reason := Reason;
  Result.DenyCategory := pdcNone;
  Result.FenceResult := TPathFenceResult.Allow('');
end;

class function TAcpPermissionDecision.CreateDenied(const OptionId, Reason: string): TAcpPermissionDecision;
begin
  Result.Outcome := poSelected;
  Result.OptionId := OptionId;
  Result.Allowed := False;
  Result.Reason := Reason;
  Result.DenyCategory := pdcUnknownToolSchema;
  Result.FenceResult := TPathFenceResult.Deny(pdcUnknownToolSchema, Reason, '');
end;

class function TAcpPermissionDecision.CreateDeniedWithCategory(const OptionId, Reason: string;
  Cat: TPathDenyCategory; const FenceRes: TPathFenceResult): TAcpPermissionDecision;
begin
  Result.Outcome := poSelected;
  Result.OptionId := OptionId;
  Result.Allowed := False;
  Result.Reason := Reason;
  Result.DenyCategory := Cat;
  Result.FenceResult := FenceRes;
end;

class function TAcpPermissionDecision.CreateCancelled(const Reason: string): TAcpPermissionDecision;
begin
  Result.Outcome := poCancelled;
  Result.OptionId := '';
  Result.Allowed := False;
  Result.Reason := Reason;
  Result.DenyCategory := pdcNone;
  Result.FenceResult := TPathFenceResult.Deny(pdcUnknownToolSchema, Reason, '');
end;

{ TAcpInteractivePermissionPolicy }

function TAcpInteractivePermissionPolicy.Decide(const Request: TAcpPermissionRequest): TAcpPermissionDecision;
var
  i, ChoiceIdx: Integer;
  Choice: string;
  Opt: TAcpPermissionOption;
begin
  Writeln;
  Writeln('Permission request for tool: ', Request.ToolCallId);
  if Request.ToolName <> '' then
    Writeln('  tool: ', Request.ToolName);
  if Request.ToolTitle <> '' then
    Writeln('  title: ', Request.ToolTitle);
  Writeln('Options:');
  for i := 0 to High(Request.Options) do
    Writeln('  [', i, '] ', Request.Options[i].Name, ' (', Request.Options[i].OptionId, ')');
  Write('Your choice (0-', High(Request.Options), '): ');
  Readln(Choice);

  if TryStrToInt(Choice, ChoiceIdx) and (ChoiceIdx >= 0) and (ChoiceIdx <= High(Request.Options)) then
  begin
    Opt := Request.Options[ChoiceIdx];
    Result.OptionId := Opt.OptionId;
    Result.Outcome := poSelected;
    Result.Allowed := (Opt.Kind in [pokAllowOnce, pokAllowAlways]);
    Result.Reason := 'Interactive user choice: ' + Opt.Name;
    Result.DenyCategory := pdcNone;
    Result.FenceResult := TPathFenceResult.Allow('');
  end
  else
  begin
    Result.Outcome := poCancelled;
    Result.OptionId := '';
    Result.Allowed := False;
    Result.Reason := 'Interactive: invalid/no choice';
    Result.DenyCategory := pdcNone;
    Result.FenceResult := TPathFenceResult.Deny(pdcNone, 'cancelled', '');
  end;
end;

{ TAcpAutoAllowPolicy }

function TAcpAutoAllowPolicy.Decide(const Request: TAcpPermissionRequest): TAcpPermissionDecision;
var
  i: Integer;
begin
  for i := 0 to High(Request.Options) do
    if Request.Options[i].Kind in [pokAllowOnce, pokAllowAlways] then
      Exit(TAcpPermissionDecision.CreateAllowed(Request.Options[i].OptionId,
        'Auto-allow (FullAccess, legacy)'));
  Result := TAcpPermissionDecision.CreateCancelled('Auto-allow: no allow option offered');
end;

{ TAcpDenyAllPolicy }

function TAcpDenyAllPolicy.Decide(const Request: TAcpPermissionRequest): TAcpPermissionDecision;
var
  i: Integer;
begin
  for i := 0 to High(Request.Options) do
    if Request.Options[i].Kind in [pokRejectOnce, pokRejectAlways] then
      Exit(TAcpPermissionDecision.CreateDenied(Request.Options[i].OptionId,
        'Deny-all policy'));
  Result := TAcpPermissionDecision.CreateCancelled('Deny-all: no reject option offered');
end;

{ TAcpModeBasedPermissionPolicy }

constructor TAcpModeBasedPermissionPolicy.Create(Mode: TAcpPermissionMode; const WorkspaceRoot: string);
begin
  inherited Create;
  FMode := Mode;
  FWorkspaceRoot := ExcludeTrailingPathDelimiter(WorkspaceRoot);
  FFence := TAcpPathFence.Create(FWorkspaceRoot);
  FExecPolicy := TAcpExecPolicy.Create;
  FProtectedPaths := TAcpProtectedPaths.Create(FWorkspaceRoot);
  FAllowUnsafeShell := False;
end;

destructor TAcpModeBasedPermissionPolicy.Destroy;
begin
  FFence.Free;
  FreeAndNil(FExecPolicy);
  FreeAndNil(FProtectedPaths);
  inherited;
end;

function TAcpModeBasedPermissionPolicy.FindOption(const Req: TAcpPermissionRequest; WantAllow: Boolean): TAcpPermissionOption;
var
  i: Integer;
  Opt: TAcpPermissionOption;
begin
  Result.OptionId := '';
  for i := 0 to High(Req.Options) do
  begin
    Opt := Req.Options[i];
    if WantAllow and (Opt.Kind in [pokAllowOnce, pokAllowAlways]) then
      Exit(Opt);
    if (not WantAllow) and (Opt.Kind in [pokRejectOnce, pokRejectAlways]) then
      Exit(Opt);
  end;
end;

function TAcpModeBasedPermissionPolicy.BuildReason(const Req: TAcpPermissionRequest; const Verdict: string): string;
var
  Parts: string;
begin
  Parts := PermissionModeToString(FMode) + ' ' + Verdict + ' tool ';
  if Req.ToolName <> '' then
    Parts := Parts + Req.ToolName
  else if Req.ToolTitle <> '' then
    Parts := Parts + '"' + Req.ToolTitle + '"'
  else
    Parts := Parts + '#' + Req.ToolCallId;
  Parts := Parts + ' (kind=' + IntToStr(Ord(Req.ToolKind)) + ')';
  Result := Parts;
end;

function TAcpModeBasedPermissionPolicy.MakeDeny(const Request: TAcpPermissionRequest;
  const FenceRes: TPathFenceResult): TAcpPermissionDecision;
var
  Opt: TAcpPermissionOption;
begin
  Opt := FindOption(Request, False);
  if Opt.OptionId = '' then
    Exit(TAcpPermissionDecision.CreateCancelled(
      BuildReason(Request, 'denying') + '; ' + DenyCategoryToString(FenceRes.Category) +
      ': ' + FenceRes.Reason + '; no reject option offered'));
  Result := TAcpPermissionDecision.CreateDeniedWithCategory(Opt.OptionId,
    BuildReason(Request, 'denying') + '; ' + DenyCategoryToString(FenceRes.Category) +
    ': ' + FenceRes.Reason,
    FenceRes.Category, FenceRes);
end;

function TAcpModeBasedPermissionPolicy.ExtractToolPaths(const Request: TAcpPermissionRequest;
  out Paths: TArray<string>; out WorkDir: string; out Command: string;
  out ExePath: string; out Args: TArray<string>;
  out IsExecute: Boolean): Boolean;
var
  Obj: TJSONObject;
  ArgsArr: TJSONArray;
  i: Integer;
  ArgVal: TJSONValue;
begin
  Paths := nil;
  WorkDir := Request.WorkingDirectory;
  Command := '';
  ExePath := '';
  Args := nil;
  IsExecute := False;

  { Determine tool category from name + kind }
  if MatchesName(Request.ToolName, ExecuteToolNames) or (Request.ToolKind = tckExecute) then
    IsExecute := True;

  { Parse arguments JSON for path/command/workdir fields }
  ExtractPathsFromArguments(Request.ToolArgumentsJson, Paths, WorkDir, Command);

  { If WorkDir was found in arguments, it overrides the request working dir;
    otherwise keep the request working dir (which defaults to workspace root). }
  if (WorkDir = '') and (Request.WorkingDirectory <> '') then
    WorkDir := Request.WorkingDirectory;

  { Extract structured executable and args if present }
  if Trim(Request.ToolArgumentsJson) <> '' then
  begin
    Obj := ParseJsonLenient(Request.ToolArgumentsJson);
    if Assigned(Obj) then
    try
      { Try structured fields: executable/exec + args array }
      TryGetString(Obj, 'executable', ExePath);
      if ExePath = '' then
        TryGetString(Obj, 'exec', ExePath);
      if ExePath = '' then
        TryGetString(Obj, 'program', ExePath);

      if TryGetArray(Obj, 'args', ArgsArr) then
      begin
        SetLength(Args, ArgsArr.Count);
        for i := 0 to ArgsArr.Count - 1 do
        begin
          ArgVal := ArgsArr.Items[i];
          if ArgVal is TJSONString then
            Args[i] := (ArgVal as TJSONString).Value
          else
            Args[i] := ArgVal.ToJSON;
        end;
      end;
    finally
      Obj.Free;
    end;
  end;

  Result := True;
end;

function TAcpModeBasedPermissionPolicy.DecideWorkspaceWrite(const Request: TAcpPermissionRequest): TAcpPermissionDecision;
var
  Paths: TArray<string>;
  WorkDir, Command, ExePath: string;
  Args: TArray<string>;
  IsExecute: Boolean;
  FenceRes, ProtRes: TPathFenceResult;
  Opt: TAcpPermissionOption;
  ToolName: string;
  AllNormPaths: TArray<string>;
  HasStructuredExec: Boolean;
begin
  { Step 1: Extract paths and command from tool arguments }
  ExtractToolPaths(Request, Paths, WorkDir, Command, ExePath, Args, IsExecute);

  ToolName := Request.ToolName;
  if ToolName = '' then
    ToolName := '(unknown)';

  HasStructuredExec := (ExePath <> '');

  { Step 2: For execute-type tools }
  if IsExecute then
  begin
    { If we have structured exec (executable + args array), use CheckStructuredExecution }
    if HasStructuredExec then
    begin
      FenceRes := FFence.CheckStructuredExecution(WorkDir, ExePath, Args, FExecPolicy);
      if not FenceRes.Allowed then
        Exit(MakeDeny(Request, FenceRes));
    end
    else
    begin
      { No structured exec: we only have a command string. In WorkspaceWrite,
        arbitrary shell is denied by default. }
      if not FAllowUnsafeShell then
      begin
        { Default: deny arbitrary shell }
        FenceRes := TPathFenceResult.Deny(pdcArbitraryShell,
          'arbitrary shell command denied in WorkspaceWrite (AllowUnsafeShell=False); ' +
          'tool "' + ToolName + '" provided free-text command, structured executable+args required',
          FFence.NormalizedWorkspace);
        Exit(MakeDeny(Request, FenceRes));
      end;

      { AllowUnsafeShell=True: fall back to conservative string scan, but mark
        as unsafe override. This is NOT safe; it exists for backward compat. }
      FenceRes := FFence.CheckCommand(WorkDir, Command);
      if not FenceRes.Allowed then
        Exit(MakeDeny(Request, FenceRes));

      { Mark as unsafe_shell_override in the reason }
      FenceRes.Reason := '[UNSAFE_SHELL_OVERRIDE] ' + FenceRes.Reason;
    end;
  end
  else
  begin
    { Step 3: For file-type tools, use CheckWorkingDirAndPaths }

    var IsReadTool := MatchesName(ToolName, ReadToolNames) or (Request.ToolKind = tckRead) or
      (Request.ToolKind = tckSearch) or (Request.ToolKind = tckThink);
    var IsWriteTool := MatchesName(ToolName, EditToolNames) or MatchesName(ToolName, DeleteToolNames) or
      MatchesName(ToolName, MoveToolNames) or
      (Request.ToolKind in [tckEdit, tckDelete, tckMove]);

    if (not IsReadTool) and (not IsWriteTool) and (not IsExecute) then
    begin
      if not (Request.ToolKind in [tckRead, tckSearch, tckThink]) then
      begin
        FenceRes := TPathFenceResult.Deny(pdcUnknownToolSchema,
          'unknown tool "' + ToolName + '" with write-like kind=' + IntToStr(Ord(Request.ToolKind)) +
          ' not allowed in WorkspaceWrite (deny by default)',
          FFence.NormalizedWorkspace);
        Exit(MakeDeny(Request, FenceRes));
      end;
    end;

    { If no paths were extracted and this is a write tool, deny }
    if (Length(Paths) = 0) and (not IsReadTool) then
    begin
      FenceRes := TPathFenceResult.Deny(pdcUnknownToolSchema,
        'no path fields found in arguments of write tool "' + ToolName + '"',
        FFence.NormalizedWorkspace);
      Exit(MakeDeny(Request, FenceRes));
    end;

    { For read tools with no paths, allow (only validate working dir) }
    if (Length(Paths) = 0) and IsReadTool then
    begin
      FenceRes := FFence.CheckWorkingDirAndPaths(WorkDir, nil);
    end
    else
    begin
      FenceRes := FFence.CheckWorkingDirAndPaths(WorkDir, Paths);
    end;

    if not FenceRes.Allowed then
      Exit(MakeDeny(Request, FenceRes));

    { Step 3b: Check protected paths for write operations }
    if (IsWriteTool or (Request.ToolKind in [tckEdit, tckDelete, tckMove])) and
       Assigned(FProtectedPaths) then
    begin
      AllNormPaths := FenceRes.NormalizedPaths;
      ProtRes := FFence.CheckProtectedPaths(AllNormPaths, FProtectedPaths);
      if not ProtRes.Allowed then
        Exit(MakeDeny(Request, ProtRes));
    end;
  end;

  { Step 4: All checks passed -> allow }
  Opt := FindOption(Request, True);
  if Opt.OptionId = '' then
    Exit(TAcpPermissionDecision.CreateCancelled(
      BuildReason(Request, 'allowing') + '; no allow option offered by agent'));

  Result := TAcpPermissionDecision.CreateAllowed(Opt.OptionId,
    BuildReason(Request, 'allowing') + '; paths inside workspace ' +
    FFence.NormalizedWorkspace + '; ' + FenceRes.Reason);
  Result.FenceResult := FenceRes;
end;

function TAcpModeBasedPermissionPolicy.Decide(const Request: TAcpPermissionRequest): TAcpPermissionDecision;
var
  WantAllow: Boolean;
  Opt: TAcpPermissionOption;
  Verdict: string;
begin
  case FMode of
    pmReadOnly:
      begin
        { Only observation tools are permitted. Everything that mutates the
          environment or reaches the network is rejected, including unknown
          tool kinds (defensive default). No path checking needed. }
        if Request.ToolKind in [tckRead, tckSearch, tckThink] then
          WantAllow := True
        else
          WantAllow := False;

        if WantAllow then Verdict := 'allowing' else Verdict := 'denying';
        Opt := FindOption(Request, WantAllow);
        if Opt.OptionId = '' then
          Exit(TAcpPermissionDecision.CreateCancelled(
            BuildReason(Request, Verdict) + '; no matching option offered by agent'));
        if WantAllow then
          Exit(TAcpPermissionDecision.CreateAllowed(Opt.OptionId,
            BuildReason(Request, Verdict)))
        else
          Exit(TAcpPermissionDecision.CreateDenied(Opt.OptionId,
            BuildReason(Request, Verdict)));
      end;

    pmWorkspaceWrite:
      Exit(DecideWorkspaceWrite(Request));

    pmFullAccess:
      begin
        WantAllow := True;
        Opt := FindOption(Request, True);
        if Opt.OptionId = '' then
          Exit(TAcpPermissionDecision.CreateCancelled(
            BuildReason(Request, 'allowing') + '; no allow option offered by agent'));
        Exit(TAcpPermissionDecision.CreateAllowed(Opt.OptionId,
          BuildReason(Request, 'allowing')));
      end;
  else
    begin
      WantAllow := True;
      Opt := FindOption(Request, True);
      if Opt.OptionId = '' then
        Exit(TAcpPermissionDecision.CreateCancelled(
          BuildReason(Request, 'allowing') + '; no allow option offered by agent'));
      Exit(TAcpPermissionDecision.CreateAllowed(Opt.OptionId,
        BuildReason(Request, 'allowing')));
    end;
  end;
end;

end.
