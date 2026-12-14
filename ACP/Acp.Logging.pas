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

procedure TAcpConsoleLogger.WriteToStdErr(const S: string);
var
  Line: UTF8String;
begin
  Line := UTF8String(S + #13#10);
  try
    System.Write(Line[1], Length(Line));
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
