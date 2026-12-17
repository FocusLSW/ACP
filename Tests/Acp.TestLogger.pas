unit Acp.TestLogger;

{ Recording IAcpLogger for tests (test code only).

  The product's reader, writer and dispatch threads catch exceptions and
  report them only through the agent's IAcpLogger (for example 'Dispatch
  error', 'Notification handler error', 'Event callback error'). An agent
  created with a nil logger therefore loses every such exception, including
  EAccessViolation and EInvalidPointer. Every TAcpAgent created by a test
  must use this logger instead.

  Behaviour:
    - every line is recorded (level and text) for diagnosis;
    - a line at llError (or above) is an ERROR line;
    - an ERROR line whose text contains a substring declared with
      ExpectError is "expected"; any other ERROR line is "unexpected";
    - each unexpected ERROR line is reported at once to the test framework
      as a failure recorded from a background thread (documented behaviour
      of Acp.TestFramework.Check), so the running test is reported FAIL even
      though the product swallowed the exception. Log never raises into the
      product code that called it;
    - CheckNoUnexpectedErrors is an explicit assertion for the end of a
      test (all agent threads must have been joined before, i.e. call it
      after the agent has been stopped or freed).

  Declare expected errors BEFORE the action that produces them.
  Hold the logger only through interface references. }

interface

uses
  System.SysUtils, System.Classes, System.SyncObjs, Acp.Logging;

type
  ITestLogRecorder = interface(IAcpLogger)
    ['{E9410700-B48B-4E4E-8648-5E2160CD7268}']
    { ERROR lines containing Substring (case-sensitive) are expected. }
    procedure ExpectError(const Substring: string);
    { All ERROR lines (expected and unexpected). }
    function ErrorCount: Integer;
    function ExpectedErrorCount: Integer;
    function UnexpectedErrorCount: Integer;
    { Unexpected ERROR lines joined with ' | ' ('' if none). }
    function UnexpectedErrorText: string;
    { Number of recorded lines (any level) whose text contains Substring. }
    function CountContaining(const Substring: string): Integer;
    { Report each unexpected ERROR line to the framework as it is logged
      (default True). Only the logger's own self-test turns this off. }
    procedure SetReportImmediately(Value: Boolean);
    { Check (on the calling thread) that no unexpected ERROR line was
      logged. Context is prefixed to the failure message. }
    procedure CheckNoUnexpectedErrors(const Context: string);
  end;

function NewTestLogRecorder: ITestLogRecorder;

implementation

uses
  Acp.TestFramework;

const
  MAX_RECORDED_LINES = 2000;

type
  TTestLogRecorder = class(TInterfacedObject, IAcpLogger, ITestLogRecorder)
  private
    FLock: TCriticalSection;
    FLines: TStringList;
    FExpected: TStringList;
    FUnexpected: TStringList;
    FErrorCount: Integer;
    FExpectedCount: Integer;
    FDroppedLines: Integer;
    FLogPayloads: Boolean;
    FReportImmediately: Boolean;
    function IsExpectedLocked(const Msg: string): Boolean;
  public
    constructor Create;
    destructor Destroy; override;
    { IAcpLogger }
    procedure Log(Level: TAcpLogLevel; const Msg: string);
    procedure SetLogPayloads(Value: Boolean);
    function GetLogPayloads: Boolean;
    { ITestLogRecorder }
    procedure ExpectError(const Substring: string);
    function ErrorCount: Integer;
    function ExpectedErrorCount: Integer;
    function UnexpectedErrorCount: Integer;
    function UnexpectedErrorText: string;
    function CountContaining(const Substring: string): Integer;
    procedure SetReportImmediately(Value: Boolean);
    procedure CheckNoUnexpectedErrors(const Context: string);
  end;

  { Runs one failing Check on its own thread. Acp.TestFramework records a
    failed Check made on a thread other than the test thread as the test's
    background failure, so this marks the running test FAIL without raising
    into the caller (which may be a product thread inside an except block). }
  TBackgroundFailureThread = class(TThread)
  private
    FMessage: string;
  protected
    procedure Execute; override;
  public
    constructor Create(const Msg: string);
  end;

function NewTestLogRecorder: ITestLogRecorder;
begin
  Result := TTestLogRecorder.Create;
end;

procedure ReportBackgroundFailure(const Msg: string);
var
  T: TBackgroundFailureThread;
begin
  T := TBackgroundFailureThread.Create(Msg);
  try
    T.Start;
    T.WaitFor;
  finally
    T.Free;
  end;
end;

{ TBackgroundFailureThread }

constructor TBackgroundFailureThread.Create(const Msg: string);
begin
  inherited Create(True);
  FreeOnTerminate := False;
  FMessage := Msg;
end;

procedure TBackgroundFailureThread.Execute;
begin
  try
    Check(False, FMessage);
  except
    on ETestFailure do
      ; { recorded by the framework as the test's background failure }
  end;
end;

{ TTestLogRecorder }

constructor TTestLogRecorder.Create;
begin
  inherited Create;
  FLock := TCriticalSection.Create;
  FLines := TStringList.Create;
  FExpected := TStringList.Create;
  FUnexpected := TStringList.Create;
  FReportImmediately := True;
end;

destructor TTestLogRecorder.Destroy;
begin
  FUnexpected.Free;
  FExpected.Free;
  FLines.Free;
  FLock.Free;
  inherited;
end;

function TTestLogRecorder.IsExpectedLocked(const Msg: string): Boolean;
var
  I: Integer;
begin
  Result := False;
  for I := 0 to FExpected.Count - 1 do
    if Pos(FExpected[I], Msg) > 0 then
      Exit(True);
end;

procedure TTestLogRecorder.Log(Level: TAcpLogLevel; const Msg: string);
var
  Report: Boolean;
  Line: string;
begin
  Report := False;
  Line := '[' + LogLevelToString(Level) + '] ' + Msg;
  FLock.Enter;
  try
    if FLines.Count < MAX_RECORDED_LINES then
      FLines.Add(Line)
    else
      Inc(FDroppedLines);
    if Level >= llError then
    begin
      Inc(FErrorCount);
      if IsExpectedLocked(Msg) then
        Inc(FExpectedCount)
      else
      begin
        FUnexpected.Add(Msg);
        Report := FReportImmediately;
      end;
    end;
  finally
    FLock.Leave;
  end;
  { Outside the lock: the report waits for a helper thread. If even that
    fails (no thread could be created), the line is still in FUnexpected
    and CheckNoUnexpectedErrors reports it; Log itself must not raise into
    the product code that called it. }
  if Report then
    try
      ReportBackgroundFailure('unexpected agent error log: ' + Msg);
    except
    end;
end;

procedure TTestLogRecorder.SetLogPayloads(Value: Boolean);
begin
  FLock.Enter;
  try
    FLogPayloads := Value;
  finally
    FLock.Leave;
  end;
end;

function TTestLogRecorder.GetLogPayloads: Boolean;
begin
  FLock.Enter;
  try
    Result := FLogPayloads;
  finally
    FLock.Leave;
  end;
end;

procedure TTestLogRecorder.ExpectError(const Substring: string);
begin
  if Substring = '' then
    raise EArgumentException.Create('ExpectError needs a non-empty substring');
  FLock.Enter;
  try
    FExpected.Add(Substring);
  finally
    FLock.Leave;
  end;
end;

function TTestLogRecorder.ErrorCount: Integer;
begin
  FLock.Enter;
  try
    Result := FErrorCount;
  finally
    FLock.Leave;
  end;
end;

function TTestLogRecorder.ExpectedErrorCount: Integer;
begin
  FLock.Enter;
  try
    Result := FExpectedCount;
  finally
    FLock.Leave;
  end;
end;

function TTestLogRecorder.UnexpectedErrorCount: Integer;
begin
  FLock.Enter;
  try
    Result := FUnexpected.Count;
  finally
    FLock.Leave;
  end;
end;

function TTestLogRecorder.UnexpectedErrorText: string;
var
  I: Integer;
begin
  Result := '';
  FLock.Enter;
  try
    for I := 0 to FUnexpected.Count - 1 do
    begin
      if I > 0 then
        Result := Result + ' | ';
      Result := Result + FUnexpected[I];
    end;
  finally
    FLock.Leave;
  end;
end;

function TTestLogRecorder.CountContaining(const Substring: string): Integer;
var
  I: Integer;
begin
  Result := 0;
  FLock.Enter;
  try
    for I := 0 to FLines.Count - 1 do
      if Pos(Substring, FLines[I]) > 0 then
        Inc(Result);
  finally
    FLock.Leave;
  end;
end;

procedure TTestLogRecorder.SetReportImmediately(Value: Boolean);
begin
  FLock.Enter;
  try
    FReportImmediately := Value;
  finally
    FLock.Leave;
  end;
end;

procedure TTestLogRecorder.CheckNoUnexpectedErrors(const Context: string);
var
  N: Integer;
begin
  N := UnexpectedErrorCount;
  Check(N = 0, Context + ': ' + IntToStr(N) +
    ' unexpected agent error log line(s): ' + UnexpectedErrorText);
end;

end.
