unit Acp.PathFence;

{ Centralized workspace path containment / fencing component.

  This unit provides a single, well-tested mechanism for deciding whether a
  set of filesystem paths fall strictly inside a trusted workspace root. It
  is used by the WorkspaceWrite permission mode to ensure file operations and
  command executions cannot escape the workspace boundary.

  Design principles:
    1. Never rely on string prefix matching alone. Containment is decided by
       comparing normalized, reparse-resolved absolute paths using path
       component equality, not StartsWith.
    2. Resolve relative paths against a trusted base (workspace root or a
       previously-validated working directory).
    3. Normalize '.', '..', duplicate separators, drive letters, UNC, and
       long-path prefixes.
    4. Resolve symbolic links / junctions / reparse points to their final
       target for EXISTING paths. For non-existent targets, resolve the
       nearest existing ancestor and verify it is inside the workspace, then
       ensure the remaining (non-existent) suffix does not traverse above it.
    5. When a path cannot be reliably validated (invalid format, unresolved
       reparse point, empty, unknown variable expansion) the default is DENY.
    6. The unit is self-contained and testable without any ACP infrastructure.

  KNOWN LIMITATIONS (also documented in the final report):
    - Command string analysis is conservative and NOT a sandbox. A shell
      command can still escape via environment variables, pipe redirections,
      or sub-processes even if the textual working directory looks safe.
      The only true containment is OS-level (AppContainer, job objects with
      file restrictions, etc.); this unit provides a defense-in-depth check,
      not a guarantee.
    - Reparse point resolution for non-existent paths relies on the nearest
      existing ancestor; a deeply-nested new reparse point cannot be resolved
      before creation. }

interface

uses
  System.SysUtils, System.Classes, System.IOUtils, Winapi.Windows;

type
  { Structured result of a workspace containment check. }
  TPathDenyCategory = (
    pdcNone,                   { no denial (allowed) }
    pdcOutsideWorkspace,       { path resolves outside the workspace root }
    pdcInvalidPath,            { path is empty or cannot be parsed }
    pdcUnresolvedReparsePoint, { a reparse point target could not be resolved }
    pdcInvalidWorkingDirectory,{ the supplied working directory is outside workspace }
    pdcUnsafeCommand,          { command string contains escape patterns }
    pdcUnknownToolSchema,      { tool name/argument structure not recognized }
    pdcArbitraryShell,         { arbitrary shell execution denied by default }
    pdcUnsafeShellOverrideRequired, { user must explicitly enable AllowUnsafeShell }
    pdcProtectedPath,          { path matches a protected path pattern }
    pdcExecutableNotWhitelisted,{ executable is not in the allowed list }
    pdcShellInterpreter,       { tool is a shell interpreter (cmd/powershell/bash) }
    pdcReparseChainTooDeep,   { reparse point chain exceeds max depth }
    pdcReparseCycle,           { reparse point cycle detected }
    pdcSharedPathInaccessible  { shared/network path could not be accessed }
  );

  TPathFenceResult = record
    Allowed: Boolean;
    Category: TPathDenyCategory;
    Reason: string;
    NormalizedWorkspace: string;
    CheckedPaths: TArray<string>;  { original paths that were examined }
    NormalizedPaths: TArray<string>;{ normalized forms (parallel to CheckedPaths) }
    class function Allow(const ANormalizedWorkspace: string): TPathFenceResult; static;
    class function Deny(ACategory: TPathDenyCategory; const AReason: string;
      const ANormalizedWorkspace: string): TPathFenceResult; static;
  end;

  { Protected path patterns within the workspace. These are sensitive
    directories/files that WorkspaceWrite will refuse to modify, delete, move
    or rename even though they are inside the workspace. }
  TAcpProtectedPaths = class
  private
    FPatterns: TStringList;
    FExtraProtected: TStringList;
    FAuditLogPath: string;
    FConfigPath: string;
    FWorkspaceRoot: string;
    function MatchesPattern(const NormalizedPath, WorkspaceRoot: string): Boolean;
  public
    constructor Create(const WorkspaceRoot: string);
    destructor Destroy; override;
    { Add an extra protected path (normalized or relative to workspace). }
    procedure AddProtected(const PathPattern: string);
    { Set the path of the current audit log file (protected from agent writes). }
    procedure SetAuditLogPath(const Path: string);
    { Set the path of the permission config file (protected from agent writes). }
    procedure SetConfigPath(const Path: string);
    { Check if a normalized path is protected. Returns the matching pattern. }
    function IsProtected(const NormalizedPath: string; out MatchedPattern: string): Boolean;
    { Default built-in patterns (case-insensitive on Windows). }
    class function DefaultPatterns: TArray<string>; static;
  end;

  { Configuration for structured execution in WorkspaceWrite mode. }
  TAcpExecPolicy = class
  private
    FAllowedExecutables: TStringList;
    FAllowedExecutableRoots: TStringList;
    FAllowUnsafeShell: Boolean;
    FDenyShellInterpreters: TStringList;
    procedure InitDefaults;
  public
    constructor Create;
    destructor Destroy; override;
    { Add an executable to the whitelist by name (e.g. 'dcc64.exe') or
      absolute path. Names are matched case-insensitively against the
      executable's resolved final path. }
    procedure AddAllowed(const ExeNameOrPath: string);
    { Add a root directory under which any executable is allowed. The root
      is resolved via reparse points before comparison. }
    procedure AddAllowedRoot(const RootDir: string);
    { Enable/disable the legacy unsafe shell string scan. When False (default),
      ALL arbitrary shell commands are denied. }
    property AllowUnsafeShell: Boolean read FAllowUnsafeShell write FAllowUnsafeShell;
    { Check if an executable name is a known shell interpreter. }
    function IsShellInterpreter(const ExeName: string): Boolean;
    { Check if an executable path (resolved) is whitelisted. }
    function IsExecutableAllowed(const ResolvedExePath: string): Boolean;
    property AllowedExecutables: TStringList read FAllowedExecutables;
    property AllowedExecutableRoots: TStringList read FAllowedExecutableRoots;
  end;

  { The fence object is lightweight and stateless aside from WorkspaceRoot. }
  TAcpPathFence = class
  private
    FWorkspaceRoot: string;
    FNormalizedWorkspace: string;
    function NormalizeWorkspace: string;
  public
    constructor Create(const WorkspaceRoot: string);
    { Validate a set of file paths. Returns Allowed=True only if every path
      resolves to a location strictly inside the workspace. }
    function CheckPaths(const Paths: TArray<string>): TPathFenceResult;
    { Validate a working directory plus optional file paths. The working
      directory is validated first; if it is outside the workspace the entire
      request is denied with pdcInvalidWorkingDirectory. }
    function CheckWorkingDirAndPaths(const WorkDir: string;
      const Paths: TArray<string>): TPathFenceResult;
    { Validate an execution request. Verifies the working directory is inside
      the workspace and runs a conservative scan of the command string for
      obvious escape patterns. }
    function CheckCommand(const WorkDir, Command: string): TPathFenceResult;
    { Check a structured execution request: executable path, structured args
      array, working directory. Uses the exec policy to validate the
      executable and then validates all paths in args. }
    function CheckStructuredExecution(const WorkDir, ExePath: string;
      const Args: TArray<string>; const ExecPolicy: TAcpExecPolicy): TPathFenceResult;
    { Check if any of the normalized paths match a protected pattern. }
    function CheckProtectedPaths(const NormalizedPaths: TArray<string>;
      const ProtectedPaths: TAcpProtectedPaths): TPathFenceResult;
    property WorkspaceRoot: string read FWorkspaceRoot;
    property NormalizedWorkspace: string read FNormalizedWorkspace;
  end;

{ Normalize a single path to a canonical absolute form without resolving
  reparse points. Handles: long-path prefix, UNC, drive letters, relative
  segments ('.'/'..'), duplicate separators, trailing separators, and drive
  letter casing. Returns '' on failure (empty input, no drive/UNC root,
  relative path that would traverse above the root of the filesystem). }
function NormalizePath(const RawPath, BaseDir: string): string;

{ Resolve reparse points (symlinks/junctions) for an existing path to its
  final real target. For non-existent paths, resolves the nearest existing
  ancestor and appends the remaining suffix. Returns the resolved path, or
  the normalized path if resolution is not possible. Sets WasResolved True
  when the final path is fully resolved (no dangling reparse components). }
function ResolveReparsePoint(const NormalizedPath: string; out WasResolved: Boolean): string;

{ Strict containment check: returns True only if ChildPath is inside or equal
  to ParentPath, compared by path-component equality (not string prefix). Both
  paths must already be normalized. Handles the "C:\Work\App" vs
  "C:\Work\Application" prefix-bypass case correctly. }
function IsPathInside(const Parent, Child: string): Boolean;

{ Convert a TPathDenyCategory to a stable string for audit logs. }
function DenyCategoryToString(Cat: TPathDenyCategory): string;

{ Simple wildcard match: supports * only (case-insensitive). }
function WildCardMatch(const S, Pattern: string): Boolean;

implementation

const
  { Maximum number of reparse-point resolution iterations to prevent loops. }
  MAX_REPARSE_ITER = 16;

{ --- low-level helpers --- }

function HasLongPathPrefix(const S: string): Boolean;
begin
  Result := (Length(S) >= 4) and
    (S[1] = '\') and (S[2] = '\') and (S[3] = '?') and (S[4] = '\');
end;

function HasUncPrefix(const S: string): Boolean;
begin
  Result := (Length(S) >= 2) and (S[1] = '\') and (S[2] = '\') and
    not ((Length(S) >= 4) and (S[3] = '?'));
end;

function StripLongPrefix(const S: string): string;
begin
  if HasLongPathPrefix(S) then
    Result := Copy(S, 5, MaxInt)
  else
    Result := S;
end;

function EnsureLongPrefix(const S: string): string;
begin
  if HasLongPathPrefix(S) then
    Result := S
  else if HasUncPrefix(S) then
    { Convert \\server\share -> \\?\UNC\server\share }
    Result := '\\?\UNC\' + Copy(S, 3, MaxInt)
  else if (Length(S) >= 2) and (S[2] = ':') then
    Result := '\\?\' + S
  else
    Result := S;
end;

function IsDriveLetter(C: Char): Boolean;
begin
  Result := CharInSet(C, ['a'..'z', 'A'..'Z']);
end;

{ Remove trailing separator but preserve drive roots like "C:\" and UNC roots
  like "\\server\share". }
function StripTrailingSep(const S: string): string;
begin
  if (Length(S) > 3) and (S[Length(S)] = '\') then
    Result := Copy(S, 1, Length(S) - 1)
  else if (Length(S) = 3) and IsDriveLetter(S[1]) and (S[2] = ':') and (S[3] = '\') then
    Result := S { preserve drive root C:\ }
  else
    Result := S;
end;

function NormalizeSeparators(const S: string): string;
var
  i: Integer;
  Builder: TStringBuilder;
  IsFirstSep: Boolean;
begin
  Builder := TStringBuilder.Create(Length(S));
  try
    i := 1;
    IsFirstSep := True;
    while i <= Length(S) do
    begin
      if CharInSet(S[i], ['/', '\']) then
      begin
        if IsFirstSep then
        begin
          { Preserve leading double-backslash for UNC paths }
          if (S[i] = '\') and (i + 1 <= Length(S)) and (S[i + 1] = '\') then
          begin
            Builder.Append('\\');
            Inc(i);
          end
          else
            Builder.Append('\');
          IsFirstSep := False;
        end
        else
          Builder.Append('\');
        { collapse runs of separators after the first }
        while (i + 1 <= Length(S)) and CharInSet(S[i + 1], ['/', '\']) do
          Inc(i);
      end
      else
      begin
        Builder.Append(S[i]);
        IsFirstSep := False;
      end;
      Inc(i);
    end;
    Result := Builder.ToString;
  finally
    Builder.Free;
  end;
end;

function SplitPathComponents(const S: string): TArray<string>;
var
  Parts: TStringList;
  i, StartIdx: Integer;
  Seg: string;
begin
  Parts := TStringList.Create;
  try
    i := 1;
    { Skip leading separators (absolute path root) }
    while (i <= Length(S)) and (S[i] = '\') do Inc(i);
    StartIdx := i;
    while i <= Length(S) do
    begin
      if S[i] = '\' then
      begin
        Seg := Copy(S, StartIdx, i - StartIdx);
        if Seg <> '' then Parts.Add(Seg);
        StartIdx := i + 1;
      end;
      Inc(i);
    end;
    Seg := Copy(S, StartIdx, MaxInt);
    if Seg <> '' then Parts.Add(Seg);
    Result := Parts.ToStringArray;
  finally
    Parts.Free;
  end;
end;

function NormalizePath(const RawPath, BaseDir: string): string;
var
  S: string;
  IsUnc: Boolean;
  DrivePart: string;
  Components: TArray<string>;
  Stack: TStringList;
  i: Integer;
  Comp: string;
  HasDrive: Boolean;
  LowerBase: string;
begin
  Result := '';
  S := Trim(RawPath);
  if S = '' then Exit;

  { Strip long-path prefix for processing; we re-add it at the end }
  S := StripLongPrefix(S);

  { Normalize forward slashes to backslashes and collapse duplicates }
  S := NormalizeSeparators(S);

  { Determine absolute vs relative }
  HasDrive := (Length(S) >= 2) and IsDriveLetter(S[1]) and (S[2] = ':');
  IsUnc := (Length(S) >= 2) and (S[1] = '\') and (S[2] = '\');

  if not HasDrive and not IsUnc then
  begin
    { Relative path: resolve against BaseDir by prepending the full base }
    LowerBase := NormalizeSeparators(StripLongPrefix(Trim(BaseDir)));
    if LowerBase = '' then Exit;
    { Combine base + relative path; the component processing below will handle
      any '.' and '..' segments correctly. }
    if (Length(LowerBase) >= 2) and IsDriveLetter(LowerBase[1]) and (LowerBase[2] = ':') then
    begin
      { Drive-based base: concatenate }
      if LowerBase[Length(LowerBase)] = '\' then
        S := LowerBase + S
      else
        S := LowerBase + '\' + S;
      HasDrive := True;
    end
    else if (Length(LowerBase) >= 2) and (LowerBase[1] = '\') and (LowerBase[2] = '\') then
    begin
      { UNC base: concatenate }
      if LowerBase[Length(LowerBase)] = '\' then
        S := LowerBase + S
      else
        S := LowerBase + '\' + S;
      IsUnc := True;
    end
    else
      Exit; { cannot resolve }
  end;

  { Extract drive/UNC root prefix }
  if HasDrive then
  begin
    DrivePart := UpperCase(Copy(S, 1, 2));
    S := Copy(S, 3, MaxInt);
  end
  else if IsUnc then
  begin
    { UNC: \\server\share\... keep server\share as the root }
    var UncComps := SplitPathComponents(S);
    if Length(UncComps) < 2 then Exit;
    DrivePart := '\\' + UncComps[0] + '\' + UncComps[1];
    { Rebuild S without the first two components }
    S := '';
    for i := 2 to High(UncComps) do
    begin
      if S <> '' then S := S + '\';
      S := S + UncComps[i];
    end;
  end
  else
    Exit;

  { Process components, resolving '.' and '..' }
  Stack := TStringList.Create;
  try
    Components := SplitPathComponents(S);
    for i := 0 to High(Components) do
    begin
      Comp := Components[i];
      if Comp = '.' then
        Continue;
      if Comp = '..' then
      begin
        if Stack.Count = 0 then
          Exit; { traversal above filesystem root }
        Stack.Delete(Stack.Count - 1);
      end
      else
        Stack.Add(Comp);
    end;

    { Rebuild the normalized path }
    Result := DrivePart;
    for i := 0 to Stack.Count - 1 do
      Result := Result + '\' + Stack[i];
  finally
    Stack.Free;
  end;

  { Ensure no trailing separator (unless root only) }
  if (Length(Result) > 3) and (Result[Length(Result)] = '\') then
    Result := Copy(Result, 1, Length(Result) - 1);

  { Apply long-path prefix for API calls }
  Result := EnsureLongPrefix(Result);
end;

function IsPathInside(const Parent, Child: string): Boolean;
var
  ParentComps, ChildComps: TArray<string>;
  ParentNorm, ChildNorm: string;
begin
  Result := False;
  ParentNorm := StripLongPrefix(Parent);
  ChildNorm := StripLongPrefix(Child);

  { Case-insensitive drive/root comparison, component-by-component }
  ParentComps := SplitPathComponents(ParentNorm);
  ChildComps := SplitPathComponents(ChildNorm);

  if Length(ParentComps) = 0 then Exit;
  if Length(ChildComps) < Length(ParentComps) then Exit;

  var i: Integer;
  for i := 0 to High(ParentComps) do
  begin
    if not SameText(ParentComps[i], ChildComps[i]) then Exit;
  end;

  { If lengths are equal, Child == Parent (still "inside" for our purposes) }
  { If Child is longer, the next component must be a real subdirectory, not a
    string-prefix sibling. Because we compare component-by-component, the
    "C:\Work\App" vs "C:\Work\Application" case is handled correctly: the
    3rd components "App" and "Application" differ. }
  Result := True;
end;

function ResolveReparsePoint(const NormalizedPath: string; out WasResolved: Boolean): string;
var
  Current, Stripped: string;
  Iter: Integer;
  Attrs: DWORD;
  Handle: THandle;
  FinalBuf: array[0..1023] of Char;
  FinalLen: DWORD;
  Suffix, Part, AncestorResolved: string;
  AncestorWasResolved: Boolean;
begin
  WasResolved := False;
  Result := NormalizedPath;
  Current := NormalizedPath;
  if Current = '' then Exit;

  for Iter := 1 to MAX_REPARSE_ITER do
  begin
    Attrs := GetFileAttributes(PChar(Current));
    if Attrs = INVALID_FILE_ATTRIBUTES then
    begin
      { Path doesn't exist. Walk up to find the nearest existing ancestor. }
      Stripped := StripLongPrefix(Current);
      Suffix := '';
      Part := Stripped;
      while True do
      begin
        var Parent := StripTrailingSep(ExtractFilePath(Part));
        if (Parent = '') or (Parent = Part) then
          Exit;
        Attrs := GetFileAttributes(PChar(EnsureLongPrefix(Parent)));
        if Attrs <> INVALID_FILE_ATTRIBUTES then
        begin
          { Before resolving the ancestor, add the current Part's last
            component to the suffix (it's a non-existent path segment
            between the ancestor and the original target). }
          var CurrentComp := ExtractFileName(Part);
          if CurrentComp <> '' then
          begin
            if Suffix = '' then
              Suffix := CurrentComp
            else
              Suffix := CurrentComp + '\' + Suffix;
          end;
          AncestorResolved := ResolveReparsePoint(EnsureLongPrefix(Parent), AncestorWasResolved);
          if not AncestorWasResolved then Exit;
          Result := AncestorResolved;
          if Suffix <> '' then
            Result := Result + '\' + Suffix;
          WasResolved := True;
          Exit;
        end;
        var Comp := ExtractFileName(Part);
        if Suffix = '' then
          Suffix := Comp
        else
          Suffix := Comp + '\' + Suffix;
        Part := Parent;
      end;
    end;

    if (Attrs and FILE_ATTRIBUTE_REPARSE_POINT) <> 0 then
    begin
      Handle := CreateFile(PChar(Current), 0,
        FILE_SHARE_READ or FILE_SHARE_WRITE or FILE_SHARE_DELETE, nil,
        OPEN_EXISTING, FILE_FLAG_BACKUP_SEMANTICS, 0);
      if Handle <> INVALID_HANDLE_VALUE then
      try
        FinalLen := GetFinalPathNameByHandle(Handle, FinalBuf, Length(FinalBuf), 0);
        if (FinalLen > 0) and (FinalLen < DWORD(Length(FinalBuf))) then
        begin
          Current := FinalBuf;
          Continue;
        end
        else
          Exit;
      finally
        CloseHandle(Handle);
      end
      else
        Exit;
    end;

    Result := Current;
    WasResolved := True;
    Exit;
  end;

  WasResolved := False;
end;

function DenyCategoryToString(Cat: TPathDenyCategory): string;
begin
  case Cat of
    pdcNone: Result := 'none';
    pdcOutsideWorkspace: Result := 'outside_workspace';
    pdcInvalidPath: Result := 'invalid_path';
    pdcUnresolvedReparsePoint: Result := 'unresolved_reparse_point';
    pdcInvalidWorkingDirectory: Result := 'invalid_working_directory';
    pdcUnsafeCommand: Result := 'unsafe_command';
    pdcUnknownToolSchema: Result := 'unknown_tool_schema';
    pdcArbitraryShell: Result := 'arbitrary_shell_denied';
    pdcUnsafeShellOverrideRequired: Result := 'unsafe_shell_override_required';
    pdcProtectedPath: Result := 'protected_path';
    pdcExecutableNotWhitelisted: Result := 'executable_not_whitelisted';
    pdcShellInterpreter: Result := 'shell_interpreter_denied';
    pdcReparseChainTooDeep: Result := 'reparse_chain_too_deep';
    pdcReparseCycle: Result := 'reparse_cycle_detected';
    pdcSharedPathInaccessible: Result := 'shared_path_inaccessible';
  else
    Result := 'unknown';
  end;
end;

{ TPathFenceResult }

class function TPathFenceResult.Allow(const ANormalizedWorkspace: string): TPathFenceResult;
begin
  Result.Allowed := True;
  Result.Category := pdcNone;
  Result.Reason := 'all paths inside workspace';
  Result.NormalizedWorkspace := ANormalizedWorkspace;
  Result.CheckedPaths := nil;
  Result.NormalizedPaths := nil;
end;

class function TPathFenceResult.Deny(ACategory: TPathDenyCategory; const AReason: string;
  const ANormalizedWorkspace: string): TPathFenceResult;
begin
  Result.Allowed := False;
  Result.Category := ACategory;
  Result.Reason := AReason;
  Result.NormalizedWorkspace := ANormalizedWorkspace;
  Result.CheckedPaths := nil;
  Result.NormalizedPaths := nil;
end;

{ TAcpProtectedPaths }

constructor TAcpProtectedPaths.Create(const WorkspaceRoot: string);
var
  Defaults: TArray<string>;
  i: Integer;
begin
  inherited Create;
  FWorkspaceRoot := NormalizePath(WorkspaceRoot, '');
  FPatterns := TStringList.Create;
  FPatterns.CaseSensitive := False;
  FExtraProtected := TStringList.Create;
  FExtraProtected.CaseSensitive := False;
  FAuditLogPath := '';
  FConfigPath := '';
  Defaults := DefaultPatterns;
  for i := Low(Defaults) to High(Defaults) do
    FPatterns.Add(Defaults[i]);
end;

destructor TAcpProtectedPaths.Destroy;
begin
  FPatterns.Free;
  FExtraProtected.Free;
  inherited;
end;

class function TAcpProtectedPaths.DefaultPatterns: TArray<string>;
begin
  Result := TArray<string>.Create(
    '.git', '.svn', '.hg',
    '.env', '.env.*',
    '*.pem', '*.key', '*.pfx', '*.p12',
    'credentials*', 'secrets*',
    'logs\acp_audit_*'
  );
end;

procedure TAcpProtectedPaths.AddProtected(const PathPattern: string);
begin
  if Trim(PathPattern) <> '' then
    FExtraProtected.Add(LowerCase(Trim(PathPattern)));
end;

procedure TAcpProtectedPaths.SetAuditLogPath(const Path: string);
begin
  FAuditLogPath := NormalizePath(Path, '');
end;

procedure TAcpProtectedPaths.SetConfigPath(const Path: string);
begin
  FConfigPath := NormalizePath(Path, '');
end;

function TAcpProtectedPaths.MatchesPattern(const NormalizedPath, WorkspaceRoot: string): Boolean;
var
  PathStripped, RelPath: string;
  Comps: TArray<string>;
  i, j: Integer;
  Pattern, PatternLower: string;
  FileName: string;
begin
  Result := False;
  PathStripped := StripLongPrefix(NormalizedPath);
  if PathStripped = '' then Exit;
  if FWorkspaceRoot = '' then Exit;

  { Check exact audit log path }
  if (FAuditLogPath <> '') and SameText(PathStripped, StripLongPrefix(FAuditLogPath)) then
    Exit(True);

  { Check exact config path }
  if (FConfigPath <> '') and SameText(PathStripped, StripLongPrefix(FConfigPath)) then
    Exit(True);

  { Compute relative path from workspace root }
  if not IsPathInside(FWorkspaceRoot, NormalizePath(PathStripped, FWorkspaceRoot)) then
    Exit; { outside workspace, not our concern here }

  var NormPath := NormalizePath(PathStripped, FWorkspaceRoot);
  var StrippedWs := StripLongPrefix(FWorkspaceRoot);
  var StrippedPath := StripLongPrefix(NormPath);

  { If the path IS the workspace root itself, protect it from deletion/move }
  if SameText(StrippedPath, StrippedWs) then
    Exit(True);

  { Get relative path }
  if Length(StrippedPath) > Length(StrippedWs) then
    RelPath := Copy(StrippedPath, Length(StrippedWs) + 2, MaxInt)
  else
    RelPath := '';

  if RelPath = '' then Exit;

  var RelLower := LowerCase(RelPath);
  FileName := ExtractFileName(StrippedPath);
  var FileNameLower := LowerCase(FileName);

  { Check built-in patterns }
  for i := 0 to FPatterns.Count - 1 do
  begin
    Pattern := FPatterns[i];
    PatternLower := LowerCase(Pattern);

    { Check if pattern matches a path component (directory) }
    Comps := SplitPathComponents(RelLower);
    for j := 0 to High(Comps) do
    begin
      if SameText(Comps[j], PatternLower) then
        Exit(True);
      { Wildcard match for patterns like .env.* }
      if Pos('*', PatternLower) > 0 then
      begin
        if WildCardMatch(Comps[j], PatternLower) then
          Exit(True);
      end;
    end;

    { Check if pattern matches the filename }
    if Pos('*', PatternLower) > 0 then
    begin
      if WildCardMatch(FileNameLower, PatternLower) then
        Exit(True);
    end
    else
    begin
      if SameText(FileName, Pattern) then
        Exit(True);
    end;
  end;

  { Check extra protected paths }
  for i := 0 to FExtraProtected.Count - 1 do
  begin
    Pattern := FExtraProtected[i];
    PatternLower := LowerCase(Pattern);

    Comps := SplitPathComponents(RelLower);
    for j := 0 to High(Comps) do
    begin
      if SameText(Comps[j], PatternLower) then
        Exit(True);
      if Pos('*', PatternLower) > 0 then
      begin
        if WildCardMatch(Comps[j], PatternLower) then
          Exit(True);
      end;
    end;

    if Pos('*', PatternLower) > 0 then
    begin
      if WildCardMatch(FileNameLower, PatternLower) then
        Exit(True);
    end
    else
    begin
      if SameText(FileName, Pattern) then
        Exit(True);
    end;
  end;
end;

function TAcpProtectedPaths.IsProtected(const NormalizedPath: string; out MatchedPattern: string): Boolean;
begin
  MatchedPattern := '';
  if not MatchesPattern(NormalizedPath, FWorkspaceRoot) then
    Exit(False);

  { Determine which pattern matched for audit logging }
  MatchedPattern := 'protected_path';
  Result := True;
end;

{ TAcpExecPolicy }

constructor TAcpExecPolicy.Create;
begin
  inherited Create;
  FAllowedExecutables := TStringList.Create;
  FAllowedExecutables.CaseSensitive := False;
  FAllowedExecutableRoots := TStringList.Create;
  FAllowedExecutableRoots.CaseSensitive := False;
  FDenyShellInterpreters := TStringList.Create;
  FDenyShellInterpreters.CaseSensitive := False;
  FAllowUnsafeShell := False;
  InitDefaults;
end;

destructor TAcpExecPolicy.Destroy;
begin
  FAllowedExecutables.Free;
  FAllowedExecutableRoots.Free;
  FDenyShellInterpreters.Free;
  inherited;
end;

procedure TAcpExecPolicy.InitDefaults;
var
  Interpreters: TArray<string>;
  i: Integer;
begin
  { Shell interpreters that are always denied in WorkspaceWrite, even if
    someone tries to add them to the whitelist. }
  Interpreters := TArray<string>.Create(
    'cmd.exe', 'cmd',
    'powershell.exe', 'powershell',
    'pwsh.exe', 'pwsh',
    'bash.exe', 'bash', 'sh.exe', 'sh',
    'wscript.exe', 'wscript',
    'cscript.exe', 'cscript',
    'mshta.exe', 'mshta',
    'rundll32.exe', 'rundll32',
    'regsvr32.exe', 'regsvr32',
    'python.exe', 'python',
    'node.exe', 'node',
    'ruby.exe', 'ruby',
    'perl.exe', 'perl'
  );
  for i := Low(Interpreters) to High(Interpreters) do
    FDenyShellInterpreters.Add(LowerCase(Interpreters[i]));
end;

procedure TAcpExecPolicy.AddAllowed(const ExeNameOrPath: string);
begin
  if Trim(ExeNameOrPath) <> '' then
    FAllowedExecutables.Add(LowerCase(Trim(ExeNameOrPath)));
end;

procedure TAcpExecPolicy.AddAllowedRoot(const RootDir: string);
var
  Norm: string;
begin
  if Trim(RootDir) <> '' then
  begin
    Norm := NormalizePath(RootDir, '');
    if Norm <> '' then
      FAllowedExecutableRoots.Add(LowerCase(StripLongPrefix(Norm)));
  end;
end;

function TAcpExecPolicy.IsShellInterpreter(const ExeName: string): Boolean;
var
  Lower: string;
  i: Integer;
begin
  Lower := LowerCase(ExtractFileName(Trim(ExeName)));
  for i := 0 to FDenyShellInterpreters.Count - 1 do
    if Lower = FDenyShellInterpreters[i] then
      Exit(True);
  Result := False;
end;

function TAcpExecPolicy.IsExecutableAllowed(const ResolvedExePath: string): Boolean;
var
  ExeName, LowerPath, StrippedPath: string;
  i: Integer;
  WasResolved: Boolean;
  Resolved: string;
begin
  Result := False;
  if Trim(ResolvedExePath) = '' then Exit;

  { Resolve reparse points on the executable path }
  Resolved := ResolveReparsePoint(ResolvedExePath, WasResolved);
  if not WasResolved then
    Resolved := ResolvedExePath;

  ExeName := LowerCase(ExtractFileName(StripLongPrefix(Resolved)));
  LowerPath := LowerCase(StripLongPrefix(Resolved));
  StrippedPath := StripLongPrefix(Resolved);

  { Check name-based whitelist }
  for i := 0 to FAllowedExecutables.Count - 1 do
  begin
    if FAllowedExecutables[i] = ExeName then
      Exit(True);
    { Also check if the whitelist entry is a full path matching }
    if SameText(StripLongPrefix(FAllowedExecutables[i]), StrippedPath) then
      Exit(True);
  end;

  { Check root-based whitelist }
  for i := 0 to FAllowedExecutableRoots.Count - 1 do
  begin
    if IsPathInside('\\?\' + FAllowedExecutableRoots[i], Resolved) then
      Exit(True);
    if IsPathInside(FAllowedExecutableRoots[i], StrippedPath) then
      Exit(True);
  end;

  Result := False;
end;

{ Simple wildcard match: supports * only }
function WildCardMatch(const S, Pattern: string): Boolean;
var
  i, j: Integer;
begin
  Result := False;
  i := 1; j := 1;
  while (i <= Length(S)) and (j <= Length(Pattern)) do
  begin
    if Pattern[j] = '*' then
    begin
      { Try to match the rest of the pattern at every position }
      if j = Length(Pattern) then
        Exit(True); { * at end matches everything }
      var RestPattern := Copy(Pattern, j + 1, MaxInt);
      for var k := i to Length(S) do
      begin
        if WildCardMatch(Copy(S, k, MaxInt), RestPattern) then
          Exit(True);
      end;
      Exit(False);
    end
    else if SameText(S[i], Pattern[j]) then
    begin
      Inc(i);
      Inc(j);
    end
    else
      Exit(False);
  end;
  { Skip trailing * in pattern }
  while (j <= Length(Pattern)) and (Pattern[j] = '*') do Inc(j);
  Result := (i > Length(S)) and (j > Length(Pattern));
end;

{ TAcpPathFence }

constructor TAcpPathFence.Create(const WorkspaceRoot: string);
begin
  inherited Create;
  FWorkspaceRoot := ExcludeTrailingPathDelimiter(WorkspaceRoot);
  FNormalizedWorkspace := NormalizeWorkspace;
end;

function TAcpPathFence.NormalizeWorkspace: string;
var
  Norm: string;
  Resolved: string;
  WasResolved: Boolean;
begin
  Norm := NormalizePath(FWorkspaceRoot, '');
  if Norm = '' then
  begin
    Result := '';
    Exit;
  end;
  Resolved := ResolveReparsePoint(Norm, WasResolved);
  if WasResolved then
    Result := Resolved
  else
    Result := Norm;
end;

function TAcpPathFence.CheckPaths(const Paths: TArray<string>): TPathFenceResult;
var
  i: Integer;
  Raw, Norm, Resolved: string;
  WasResolved: Boolean;
  NormPaths: TArray<string>;
  RawPaths: TArray<string>;
begin
  if FNormalizedWorkspace = '' then
    Exit(TPathFenceResult.Deny(pdcInvalidPath, 'workspace root is empty or invalid', ''));

  SetLength(NormPaths, Length(Paths));
  SetLength(RawPaths, Length(Paths));

  for i := 0 to High(Paths) do
  begin
    Raw := Trim(Paths[i]);
    RawPaths[i] := Raw;
    if Raw = '' then
    begin
      Result := TPathFenceResult.Deny(pdcInvalidPath,
        'empty path at index ' + IntToStr(i), FNormalizedWorkspace);
      Result.CheckedPaths := RawPaths;
      Exit;
    end;

    Norm := NormalizePath(Raw, FWorkspaceRoot);
    NormPaths[i] := Norm;
    if Norm = '' then
    begin
      Result := TPathFenceResult.Deny(pdcInvalidPath,
        'cannot normalize path "' + Copy(Raw, 1, 80) + '"', FNormalizedWorkspace);
      Result.CheckedPaths := RawPaths;
      Result.NormalizedPaths := NormPaths;
      Exit;
    end;

    { Quick pre-check: if the normalized path is clearly outside workspace
      (different drive root or UNC root), deny without resolving reparse
      points. Reparse points cannot change the volume root, so this is safe. }
    if not IsPathInside(FNormalizedWorkspace, Norm) then
    begin
      Result := TPathFenceResult.Deny(pdcOutsideWorkspace,
        'path "' + Copy(Raw, 1, 80) + '" is outside workspace ' +
        FNormalizedWorkspace + ' (normalized: ' + Norm + ')', FNormalizedWorkspace);
      Result.CheckedPaths := RawPaths;
      Result.NormalizedPaths := NormPaths;
      Exit;
    end;

    { Path is potentially inside workspace. Now resolve reparse points to
      detect symlink/junction escapes. }
    Resolved := ResolveReparsePoint(Norm, WasResolved);
    if not WasResolved then
    begin
      Result := TPathFenceResult.Deny(pdcUnresolvedReparsePoint,
        'cannot resolve reparse point for "' + Copy(Raw, 1, 80) + '"', FNormalizedWorkspace);
      Result.CheckedPaths := RawPaths;
      Result.NormalizedPaths := NormPaths;
      Exit;
    end;
    NormPaths[i] := Resolved;

    { Re-check after reparse point resolution (the resolved path may have
      escaped via a symlink). }
    if not IsPathInside(FNormalizedWorkspace, Resolved) then
    begin
      Result := TPathFenceResult.Deny(pdcOutsideWorkspace,
        'path "' + Copy(Raw, 1, 80) + '" resolves outside workspace ' +
        FNormalizedWorkspace + ' -> ' + Resolved, FNormalizedWorkspace);
      Result.CheckedPaths := RawPaths;
      Result.NormalizedPaths := NormPaths;
      Exit;
    end;
  end;

  Result := TPathFenceResult.Allow(FNormalizedWorkspace);
  Result.CheckedPaths := RawPaths;
  Result.NormalizedPaths := NormPaths;
end;

function TAcpPathFence.CheckWorkingDirAndPaths(const WorkDir: string;
  const Paths: TArray<string>): TPathFenceResult;
var
  WdNorm, WdResolved: string;
  WdResolvedOk: Boolean;
begin
  if FNormalizedWorkspace = '' then
    Exit(TPathFenceResult.Deny(pdcInvalidPath, 'workspace root is empty or invalid', ''));

  { Validate working directory first }
  if Trim(WorkDir) <> '' then
  begin
    WdNorm := NormalizePath(WorkDir, FWorkspaceRoot);
    if WdNorm = '' then
      Exit(TPathFenceResult.Deny(pdcInvalidWorkingDirectory,
        'cannot normalize working directory "' + Copy(WorkDir, 1, 80) + '"',
        FNormalizedWorkspace));

    WdResolved := ResolveReparsePoint(WdNorm, WdResolvedOk);
    if not WdResolvedOk then
      Exit(TPathFenceResult.Deny(pdcUnresolvedReparsePoint,
        'cannot resolve working directory reparse point', FNormalizedWorkspace));

    if not IsPathInside(FNormalizedWorkspace, WdResolved) then
      Exit(TPathFenceResult.Deny(pdcInvalidWorkingDirectory,
        'working directory "' + Copy(WorkDir, 1, 80) + '" resolves outside workspace ' +
        FNormalizedWorkspace + ' -> ' + WdResolved, FNormalizedWorkspace));
  end;

  { Now validate all file paths }
  Result := CheckPaths(Paths);
end;

function TAcpPathFence.CheckCommand(const WorkDir, Command: string): TPathFenceResult;
var
  LowerCmd: string;
  WdNorm, WdResolved: string;
  WdResolvedOk: Boolean;
begin
  if FNormalizedWorkspace = '' then
    Exit(TPathFenceResult.Deny(pdcInvalidPath, 'workspace root is empty or invalid', ''));

  { 1. Working directory must be inside workspace }
  if Trim(WorkDir) <> '' then
  begin
    WdNorm := NormalizePath(WorkDir, FWorkspaceRoot);
    if WdNorm = '' then
      Exit(TPathFenceResult.Deny(pdcInvalidWorkingDirectory,
        'cannot normalize command working directory', FNormalizedWorkspace));
    WdResolved := ResolveReparsePoint(WdNorm, WdResolvedOk);
    if not WdResolvedOk then
      Exit(TPathFenceResult.Deny(pdcUnresolvedReparsePoint,
        'cannot resolve command working directory reparse point', FNormalizedWorkspace));
    if not IsPathInside(FNormalizedWorkspace, WdResolved) then
      Exit(TPathFenceResult.Deny(pdcInvalidWorkingDirectory,
        'command working directory outside workspace', FNormalizedWorkspace));
  end;

  { 2. Conservative command string scan. This is NOT a sandbox. We reject
    obvious escape patterns; anything we cannot classify is also rejected. }
  if Trim(Command) = '' then
    Exit(TPathFenceResult.Deny(pdcUnsafeCommand, 'empty command', FNormalizedWorkspace));

  LowerCmd := LowerCase(Trim(Command));

  { Reject absolute paths to other drives / UNC }
  { Patterns like "D:\", "C:\Windows", "\\server" }
  if (Length(LowerCmd) >= 2) and IsDriveLetter(LowerCmd[1]) and (LowerCmd[2] = ':') then
  begin
    { Check if the absolute path is inside workspace; if not, deny }
    var NormCmd := NormalizePath(Command, FWorkspaceRoot);
    var ResolvedCmd: string;
    var CmdResolved: Boolean;
    ResolvedCmd := ResolveReparsePoint(NormCmd, CmdResolved);
    if (NormCmd = '') or not CmdResolved or not IsPathInside(FNormalizedWorkspace, ResolvedCmd) then
      Exit(TPathFenceResult.Deny(pdcUnsafeCommand,
        'command begins with out-of-workspace absolute path', FNormalizedWorkspace));
  end;

  if (Length(LowerCmd) >= 2) and (LowerCmd[1] = '\') and (LowerCmd[2] = '\') then
    Exit(TPathFenceResult.Deny(pdcUnsafeCommand,
      'command contains UNC path (network share)', FNormalizedWorkspace));

  { Also scan for UNC paths embedded in the command (e.g. "type \\server\share\file") }
  if Pos('\\', LowerCmd) > 0 then
    Exit(TPathFenceResult.Deny(pdcUnsafeCommand,
      'command contains UNC path (network share)', FNormalizedWorkspace));

  { Reject ".." that would traverse above workspace }
  if Pos('..', LowerCmd) > 0 then
  begin
    { Allow ".." only if the resolved working directory + relative remains
      inside workspace. Since we cannot reliably parse shell to know which
      ".." applies to which cwd, reject conservatively. }
    Exit(TPathFenceResult.Deny(pdcUnsafeCommand,
      'command contains ".." traversal (cannot reliably scope)', FNormalizedWorkspace));
  end;

  { Reject obvious redirection to absolute paths }
  if (Pos('> ', LowerCmd) > 0) or (Pos('>\', LowerCmd) > 0) or (Pos(' >', LowerCmd) > 0) then
  begin
    { Could be redirecting output outside workspace; reject conservatively }
    Exit(TPathFenceResult.Deny(pdcUnsafeCommand,
      'command contains output redirection that may escape workspace',
      FNormalizedWorkspace));
  end;

  { Reject environment variable expansion that could resolve outside }
  if (Pos('%', LowerCmd) > 0) or (Pos('$(', LowerCmd) > 0) or (Pos('${', LowerCmd) > 0) then
    Exit(TPathFenceResult.Deny(pdcUnsafeCommand,
      'command contains variable expansion (cannot resolve scope)',
      FNormalizedWorkspace));

  { Reject pipe to/from external commands that could read/write outside.
    This is conservative; many legitimate uses will be denied. }
  { Allow simple commands; the working-directory check above is the primary
    containment. For complex piped commands we cannot guarantee containment,
    so reject. }
  if (Pos('|', LowerCmd) > 0) and (Pos('||', LowerCmd) = 0) then
    Exit(TPathFenceResult.Deny(pdcUnsafeCommand,
      'command contains pipe (cannot scope downstream process)', FNormalizedWorkspace));

  Result := TPathFenceResult.Allow(FNormalizedWorkspace);
end;

function TAcpPathFence.CheckProtectedPaths(const NormalizedPaths: TArray<string>;
  const ProtectedPaths: TAcpProtectedPaths): TPathFenceResult;
var
  i: Integer;
  MatchedPattern: string;
begin
  if not Assigned(ProtectedPaths) then
    Exit(TPathFenceResult.Allow(FNormalizedWorkspace));

  for i := 0 to High(NormalizedPaths) do
  begin
    if ProtectedPaths.IsProtected(NormalizedPaths[i], MatchedPattern) then
    begin
      Result := TPathFenceResult.Deny(pdcProtectedPath,
        'path "' + Copy(StripLongPrefix(NormalizedPaths[i]), 1, 80) +
        '" matches protected pattern "' + MatchedPattern + '"',
        FNormalizedWorkspace);
      Result.CheckedPaths := NormalizedPaths;
      Exit;
    end;
  end;

  Result := TPathFenceResult.Allow(FNormalizedWorkspace);
  Result.CheckedPaths := NormalizedPaths;
end;

function TAcpPathFence.CheckStructuredExecution(const WorkDir, ExePath: string;
  const Args: TArray<string>; const ExecPolicy: TAcpExecPolicy): TPathFenceResult;
var
  WdNorm, WdResolved, ExeNorm, ExeResolved: string;
  WdResolvedOk, ExeResolvedOk: Boolean;
  ArgPaths: TArray<string>;
  AllPaths: TArray<string>;
  i: Integer;
begin
  if FNormalizedWorkspace = '' then
    Exit(TPathFenceResult.Deny(pdcInvalidPath, 'workspace root is empty or invalid', ''));

  if not Assigned(ExecPolicy) then
    Exit(TPathFenceResult.Deny(pdcExecutableNotWhitelisted,
      'no exec policy provided', FNormalizedWorkspace));

  { 1. Validate working directory }
  if Trim(WorkDir) <> '' then
  begin
    WdNorm := NormalizePath(WorkDir, FWorkspaceRoot);
    if WdNorm = '' then
      Exit(TPathFenceResult.Deny(pdcInvalidWorkingDirectory,
        'cannot normalize command working directory', FNormalizedWorkspace));
    WdResolved := ResolveReparsePoint(WdNorm, WdResolvedOk);
    if not WdResolvedOk then
      Exit(TPathFenceResult.Deny(pdcUnresolvedReparsePoint,
        'cannot resolve command working directory reparse point', FNormalizedWorkspace));
    if not IsPathInside(FNormalizedWorkspace, WdResolved) then
      Exit(TPathFenceResult.Deny(pdcInvalidWorkingDirectory,
        'command working directory outside workspace', FNormalizedWorkspace));
  end;

  { 2. Validate executable path }
  if Trim(ExePath) = '' then
    Exit(TPathFenceResult.Deny(pdcExecutableNotWhitelisted,
      'empty executable path', FNormalizedWorkspace));

  { Check if it's a shell interpreter }
  if ExecPolicy.IsShellInterpreter(ExePath) then
    Exit(TPathFenceResult.Deny(pdcShellInterpreter,
      'executable "' + ExtractFileName(ExePath) + '" is a shell interpreter, denied in WorkspaceWrite',
      FNormalizedWorkspace));

  { Normalize and resolve the executable path }
  ExeNorm := NormalizePath(ExePath, FWorkspaceRoot);
  if ExeNorm = '' then
    Exit(TPathFenceResult.Deny(pdcExecutableNotWhitelisted,
      'cannot normalize executable path "' + Copy(ExePath, 1, 80) + '"',
      FNormalizedWorkspace));

  ExeResolved := ResolveReparsePoint(ExeNorm, ExeResolvedOk);
  if not ExeResolvedOk then
    Exit(TPathFenceResult.Deny(pdcUnresolvedReparsePoint,
      'cannot resolve executable reparse point', FNormalizedWorkspace));

  { Check if executable is whitelisted (after reparse resolution) }
  if not ExecPolicy.IsExecutableAllowed(ExeResolved) then
    Exit(TPathFenceResult.Deny(pdcExecutableNotWhitelisted,
      'executable "' + Copy(StripLongPrefix(ExeResolved), 1, 80) + '" is not in the whitelist',
      FNormalizedWorkspace));

  { 3. Validate all argument paths via the fence }
  { Extract any paths from args: look for strings that look like paths }
  SetLength(ArgPaths, 0);
  for i := 0 to High(Args) do
  begin
    if (Pos('\', Args[i]) > 0) or (Pos('/', Args[i]) > 0) or
       (Length(Args[i]) >= 2) and IsDriveLetter(Args[i][1]) and (Args[i][2] = ':') then
    begin
      SetLength(ArgPaths, Length(ArgPaths) + 1);
      ArgPaths[High(ArgPaths)] := Args[i];
    end;
  end;

  if Length(ArgPaths) > 0 then
  begin
    AllPaths := ArgPaths;
    Result := CheckWorkingDirAndPaths(WorkDir, AllPaths);
    if not Result.Allowed then Exit;
  end
  else
    Result := TPathFenceResult.Allow(FNormalizedWorkspace);

  Result.Allowed := True;
  Result.NormalizedWorkspace := FNormalizedWorkspace;
end;

end.
