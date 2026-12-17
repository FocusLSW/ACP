unit Acp.Logging;

interface

uses
  System.SysUtils, System.Classes, System.SyncObjs, System.JSON;

type
  TAcpLogLevel = (llTrace, llDebug, llInfo, llWarn, llError);

  IAcpLogger = interface
    ['{A4F2C1E0-3B5D-4A7E-9C1F-2D8E7B3A6F90}']
    procedure Log(Level: TAcpLogLevel; const Msg: string);
    procedure SetLogPayloads(Value: Boolean);
    function GetLogPayloads: Boolean;
    property LogPayloads: Boolean read GetLogPayloads write SetLogPayloads;
  end;

  TAcpConsoleLogger = class(TInterfacedObject, IAcpLogger)
  private
    FLogPayloads: Boolean;
    FLock: TCriticalSection;
    procedure WriteToStdErr(const S: string);
  public
    constructor Create;
    destructor Destroy; override;
    procedure Log(Level: TAcpLogLevel; const Msg: string);
    procedure SetLogPayloads(Value: Boolean);
    function GetLogPayloads: Boolean;
  end;

function LogLevelToString(Level: TAcpLogLevel): string;
function SanitizeForLog(const S: string): string;

implementation

uses
  Winapi.Windows;

{ Declared here with a typed buffer pointer so the call does not depend on
  how a given RTL version declares the buffer parameter. }
function AcpWriteConsoleW(hConsoleOutput: THandle; lpBuffer: PWideChar;
  nNumberOfCharsToWrite: DWORD; var lpNumberOfCharsWritten: DWORD;
  lpReserved: Pointer): BOOL; stdcall; external kernel32 name 'WriteConsoleW';

function LogLevelToString(Level: TAcpLogLevel): string;
begin
  case Level of
    llTrace: Result := 'TRACE';
    llDebug: Result := 'DEBUG';
    llInfo:  Result := 'INFO';
    llWarn:  Result := 'WARN';
    llError: Result := 'ERROR';
  else
    Result := '???';
  end;
end;

function SanitizeForLog(const S: string): string;
const
  Secrets: array[0..5] of string = ('Authorization', 'Bearer', 'api_key', 'password', 'secret', 'token');
var
  Result2: string;
  i: Integer;
begin
  Result2 := S;
  for i := Low(Secrets) to High(Secrets) do
  begin
    Result2 := StringReplace(Result2, Secrets[i] + '=', Secrets[i] + '=[REDACTED]',
      [rfReplaceAll, rfIgnoreCase]);
    Result2 := StringReplace(Result2, '"' + Secrets[i] + '"', '"' + Secrets[i] + '":"[REDACTED]"',
      [rfReplaceAll, rfIgnoreCase]);
  end;
  Result := Result2;
end;

{ TAcpConsoleLogger }

constructor TAcpConsoleLogger.Create;
begin
  inherited;
  FLock := TCriticalSection.Create;
end;

destructor TAcpConsoleLogger.Destroy;
begin
  FLock.Free;
  inherited;
end;

{ Console window: write UTF-16 so the text is right whatever the console
  code page is. Chunked because very large WriteConsoleW calls can fail on
  older Windows versions; a surrogate pair is never split. }
procedure WriteTextToConsole(H: THandle; const Text: string);
const
  CHUNK_CHARS = 8192;
var
  P: PChar;
  Remaining, ToWrite: Integer;
  Written: DWORD;
begin
  P := PChar(Text);
  Remaining := Length(Text);
  while Remaining > 0 do
  begin
    ToWrite := Remaining;
    if ToWrite > CHUNK_CHARS then
    begin
      ToWrite := CHUNK_CHARS;
      if (P[ToWrite - 1] >= #$D800) and (P[ToWrite - 1] <= #$DBFF) then
        Dec(ToWrite);
    end;
    Written := 0;
    if not AcpWriteConsoleW(H, P, DWORD(ToWrite), Written, nil) then
      Exit;
    if Written = 0 then
      Exit;
    Inc(P, Integer(Written));
    Dec(Remaining, Integer(Written));
  end;
end;

{ File or pipe (redirected stderr): write UTF-8 bytes, no BOM. }
procedure WriteTextAsUtf8(H: THandle; const Text: string);
var
  Bytes: TBytes;
  Offset: Integer;
  Written: DWORD;
begin
  Bytes := TEncoding.UTF8.GetBytes(Text);
  Offset := 0;
  while Offset < Length(Bytes) do
  begin
    Written := 0;
    if not WriteFile(H, Bytes[Offset], DWORD(Length(Bytes) - Offset), Written, nil) then
      Exit;
    if Written = 0 then
      Exit;
    Inc(Offset, Integer(Written));
  end;
end;

procedure TAcpConsoleLogger.WriteToStdErr(const S: string);
var
  H: THandle;
  Mode: DWORD;
begin
  { The handle is looked up on every call so that a redirection made with
    SetStdHandle after the logger was created is honoured. Never write to
    stdout: for an ACP agent process stdout is the protocol channel. }
  H := GetStdHandle(STD_ERROR_HANDLE);
  if (H = 0) or (H = INVALID_HANDLE_VALUE) then
    Exit;  { no stderr (GUI process) }
  try
    if GetConsoleMode(H, Mode) then
      WriteTextToConsole(H, S + #13#10)
    else
      WriteTextAsUtf8(H, S + #13#10);
  except
    { Ignore write errors }
  end;
end;

procedure TAcpConsoleLogger.Log(Level: TAcpLogLevel; const Msg: string);
begin
  FLock.Enter;
  try
    WriteToStdErr(FormatDateTime('yyyy-mm-dd hh:nn:ss.zzz', Now) + ' [' +
      LogLevelToString(Level) + '] ' + Msg);
  finally
    FLock.Leave;
  end;
end;

procedure TAcpConsoleLogger.SetLogPayloads(Value: Boolean);
begin
  FLogPayloads := Value;
end;

function TAcpConsoleLogger.GetLogPayloads: Boolean;
begin
  Result := FLogPayloads;
end;

end.
