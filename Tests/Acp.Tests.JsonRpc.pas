unit Acp.Tests.JsonRpc;

{ JSON-RPC 2.0 edge cases of TAcpJsonRpcPeer (BUG-41), driven over the
  in-process byte-stream double. No child process, no network, no model.

  RPC-xx: one test per malformed or unusual message shape.

  All tests are in the default suite: they describe the behaviour of the
  fixed peer.

  Logging: the rig logs to an in-memory sink instead of a recording logger,
  because several tests provoke llError lines on purpose and inspect them.
  Every test still fails when the reader, writer or dispatch loop logs an
  exception (CheckNoThreadErrors). }

interface

implementation

uses
  System.SysUtils, System.Classes, System.JSON, System.SyncObjs,
  Acp.TestFramework, Acp.Errors, Acp.JsonUtils, Acp.Logging, Acp.Transport,
  Acp.JsonRpc, Acp.ByteStreamTransport;

const
  { Short request timeout: a response that the peer mishandles shows up as a
    timeout instead of hanging the test run. }
  RIG_TIMEOUT_MS = 3000;

type
  { Collected log lines. Owned by the test; outlives the logger. }
  TLogSink = class
  private
    FLock: TCriticalSection;
    FLines: TStringList;
  public
    constructor Create;
    destructor Destroy; override;
    procedure Add(const S: string);
    function Contains(const Fragment: string): Boolean;
    function AllText: string;
  end;

  TSinkLogger = class(TInterfacedObject, IAcpLogger)
  private
    FSink: TLogSink;
    FLogPayloads: Boolean;
  public
    constructor Create(Sink: TLogSink);
    procedure Log(Level: TAcpLogLevel; const Msg: string);
    procedure SetLogPayloads(Value: Boolean);
    function GetLogPayloads: Boolean;
  end;

  { A peer on a byte stream. Every request the client writes is answered by
    the lines of Replies, with %ID% replaced by the request id (as JSON). }
  TPeerRig = class
  private
    FReplies: TArray<string>;
    procedure HandleSent(const ALine: UTF8String);
    procedure StartPeer;
  public
    Transport: IAcpByteStreamTransport;
    Sink: TLogSink;
    Peer: TAcpJsonRpcPeer;
    { No scripted replies (the test injects lines itself). }
    constructor Create; overload;
    constructor Create(const Replies: array of string); overload;
    destructor Destroy; override;
    { Index of the first written line whose text contains every fragment,
      -1 if none. }
    function FindWritten(const Fragments: array of string): Integer;
  end;

{ TLogSink }

constructor TLogSink.Create;
begin
  inherited Create;
  FLock := TCriticalSection.Create;
  FLines := TStringList.Create;
end;

destructor TLogSink.Destroy;
begin
  FLines.Free;
  FLock.Free;
  inherited;
end;

procedure TLogSink.Add(const S: string);
begin
  FLock.Enter;
  try
    FLines.Add(S);
  finally
    FLock.Leave;
  end;
end;

function TLogSink.Contains(const Fragment: string): Boolean;
var
  I: Integer;
begin
  Result := False;
  FLock.Enter;
  try
    for I := 0 to FLines.Count - 1 do
      if Pos(Fragment, FLines[I]) > 0 then
        Exit(True);
  finally
    FLock.Leave;
  end;
end;

function TLogSink.AllText: string;
begin
  FLock.Enter;
  try
    Result := FLines.Text;
  finally
    FLock.Leave;
  end;
end;

{ TSinkLogger }

constructor TSinkLogger.Create(Sink: TLogSink);
begin
  inherited Create;
  FSink := Sink;
end;

procedure TSinkLogger.Log(Level: TAcpLogLevel; const Msg: string);
begin
  FSink.Add('[' + LogLevelToString(Level) + '] ' + Msg);
end;

procedure TSinkLogger.SetLogPayloads(Value: Boolean);
begin
  FLogPayloads := Value;
end;

function TSinkLogger.GetLogPayloads: Boolean;
begin
  Result := FLogPayloads;
end;

{ TPeerRig }

constructor TPeerRig.Create;
begin
  inherited Create;
  FReplies := nil;
  StartPeer;
end;

constructor TPeerRig.Create(const Replies: array of string);
var
  I: Integer;
begin
  inherited Create;
  SetLength(FReplies, Length(Replies));
  for I := 0 to High(Replies) do
    FReplies[I] := Replies[I];
  StartPeer;
end;

procedure TPeerRig.StartPeer;
var
  Logger: IAcpLogger;
begin
  Sink := TLogSink.Create;
  Transport := NewByteStreamTransport;
  Transport.SetOnLineSent(
    procedure(const ALine: UTF8String)
    begin
      HandleSent(ALine);
    end);
  Transport.Start;
  Logger := TSinkLogger.Create(Sink);
  Peer := TAcpJsonRpcPeer.Create(Transport, Logger);
  Peer.Start;
end;

destructor TPeerRig.Destroy;
begin
  try
    { Joins the reader and writer threads and releases the logger. }
    FreeAndNil(Peer);
  finally
    if Assigned(Transport) then
      Transport.SetOnLineSent(nil);
    Transport := nil;
    FreeAndNil(Sink);
  end;
  inherited;
end;

procedure TPeerRig.HandleSent(const ALine: UTF8String);
var
  V, IdVal: TJSONValue;
  Method, IdJson: string;
  I: Integer;
begin
  V := TJSONObject.ParseJSONValue(string(ALine));
  try
    if not (V is TJSONObject) then
      Exit;
    { Only requests written by the client get the scripted replies. }
    if not TryGetString(TJSONObject(V), 'method', Method) then
      Exit;
    IdVal := TJSONObject(V).FindValue('id');
    if (IdVal = nil) or (IdVal is TJSONNull) then
      Exit;
    IdJson := IdVal.ToJSON;
  finally
    V.Free;
  end;
  for I := 0 to High(FReplies) do
    Transport.InjectLine(UTF8String(StringReplace(FReplies[I], '%ID%', IdJson,
      [rfReplaceAll])));
end;

function TPeerRig.FindWritten(const Fragments: array of string): Integer;
var
  I, J: Integer;
  S: string;
  All: Boolean;
begin
  Result := -1;
  for I := 0 to Transport.WrittenCount - 1 do
  begin
    S := string(Transport.WrittenLine(I));
    All := True;
    for J := 0 to High(Fragments) do
      if Pos(Fragments[J], S) = 0 then
      begin
        All := False;
        Break;
      end;
    if All then
      Exit(I);
  end;
end;

{ The peer's reader, writer and dispatch loops catch every exception and
  only log it. These tests provoke other llError lines on purpose (malformed
  responses, a failing handler), so instead of failing on any error line they
  fail on the lines that mean one of those loops hit an exception. }
procedure CheckNoThreadErrors(const LogText: string);
begin
  Check(Pos('Reader error: ', LogText) = 0,
    'the reader thread hit an exception; log was: ' + LogText);
  Check(Pos('Writer error: ', LogText) = 0,
    'the writer thread hit an exception; log was: ' + LogText);
  Check(Pos('Dispatch error: ', LogText) = 0,
    'the dispatch loop hit an exception; log was: ' + LogText);
end;

{ Sends one request through a rig whose agent answers with Replies.
  Returns the exception class name ('' when the call succeeded); Code and
  Msg describe the exception, ResultJson the successful result. }
function CallRig(const Replies: array of string; out Code: Integer;
  out Msg, ResultJson: string; out LogText: string): string;
var
  Rig: TPeerRig;
  R: TJSONObject;
begin
  Result := '';
  Code := 0;
  Msg := '';
  ResultJson := '';
  LogText := '';
  Rig := TPeerRig.Create(Replies);
  try
    try
      R := Rig.Peer.SendRequest('test/call', nil, RIG_TIMEOUT_MS);
      try
        if Assigned(R) then
          ResultJson := R.ToJSON
        else
          ResultJson := '<nil>';
      finally
        R.Free;
      end;
    except
      on E: EAcpError do
      begin
        Result := E.ClassName;
        Code := E.Code;
        Msg := E.Message;
      end;
    end;
    { Join the peer threads first, so that anything they log while stopping
      is in the sink too. }
    FreeAndNil(Rig.Peer);
    LogText := Rig.Sink.AllText;
  finally
    Rig.Free;
  end;
  CheckNoThreadErrors(LogText);
end;

procedure CheckMalformedResponse(const Reply, What: string);
var
  Cls, Msg, Res, LogText: string;
  Code: Integer;
begin
  Cls := CallRig([Reply], Code, Msg, Res, LogText);
  CheckEquals('EAcpJsonRpcError', Cls, What + ': exception class (result was ' +
    Res + ')');
  CheckEquals(JSONRPC_INTERNAL_ERROR, Code, What + ': error code');
end;

{ ---------------------------------------------------------------------------
  Malformed or unusual responses to a client request
  --------------------------------------------------------------------------- }

procedure Test_Rpc01_ErrorWithoutCode;
var
  Cls, Msg, Res, LogText: string;
  Code: Integer;
begin
  Cls := CallRig(['{"jsonrpc":"2.0","id":%ID%,"error":{"message":"boom"}}'],
    Code, Msg, Res, LogText);
  CheckEquals('EAcpJsonRpcError', Cls, 'exception class');
  CheckEquals(JSONRPC_INTERNAL_ERROR, Code,
    'a missing error code must map to a fixed default');
  CheckEquals('boom', Msg, 'error message is kept');
end;

procedure Test_Rpc02_ErrorCodeNotNumber;
var
  Cls, Msg, Res, LogText: string;
  Code: Integer;
begin
  Cls := CallRig(['{"jsonrpc":"2.0","id":%ID%,"error":{"code":"x","message":"boom"}}'],
    Code, Msg, Res, LogText);
  CheckEquals('EAcpJsonRpcError', Cls, 'exception class');
  CheckEquals(JSONRPC_INTERNAL_ERROR, Code,
    'a non-numeric error code must map to a fixed default');
end;

procedure Test_Rpc03_ErrorCodeNotInteger;
var
  Cls, Msg, Res, LogText: string;
  Code: Integer;
begin
  { Whatever the RTL does with 1.5, the waiting request must complete with a
    JSON-RPC error, not hang until its timeout. }
  Cls := CallRig(['{"jsonrpc":"2.0","id":%ID%,"error":{"code":1.5,"message":"boom"}}'],
    Code, Msg, Res, LogText);
  CheckEquals('EAcpJsonRpcError', Cls, 'exception class');
end;

procedure Test_Rpc04_ErrorIsString;
begin
  CheckMalformedResponse('{"jsonrpc":"2.0","id":%ID%,"error":"boom"}',
    'error member is a string');
end;

procedure Test_Rpc05_ErrorIsArray;
begin
  CheckMalformedResponse('{"jsonrpc":"2.0","id":%ID%,"error":[1,2]}',
    'error member is an array');
end;

procedure Test_Rpc06_ResultIsArray;
begin
  CheckMalformedResponse('{"jsonrpc":"2.0","id":%ID%,"result":[1,2]}',
    'result member is an array');
end;

procedure Test_Rpc07_ResultIsString;
begin
  CheckMalformedResponse('{"jsonrpc":"2.0","id":%ID%,"result":"ok"}',
    'result member is a string');
end;

procedure Test_Rpc08_ErrorNullOnly;
begin
  { "error": null and no result: neither a success nor an error. }
  CheckMalformedResponse('{"jsonrpc":"2.0","id":%ID%,"error":null}',
    'error is null and result is absent');
end;

procedure Test_Rpc09_ResultNullIsEmptySuccess;
var
  Cls, Msg, Res, LogText: string;
  Code: Integer;
begin
  Cls := CallRig(['{"jsonrpc":"2.0","id":%ID%,"result":null}'],
    Code, Msg, Res, LogText);
  CheckEquals('', Cls, 'result null is a success (' + Msg + ')');
  CheckEquals('{}', Res, 'result null maps to an empty object');
end;

procedure Test_Rpc10_ErrorNullWithResultIsSuccess;
var
  Cls, Msg, Res, LogText: string;
  Code: Integer;
begin
  { Some JSON-RPC 1.0 style peers send both members, the unused one null. }
  Cls := CallRig(['{"jsonrpc":"2.0","id":%ID%,"error":null,"result":{"a":1}}'],
    Code, Msg, Res, LogText);
  CheckEquals('', Cls, 'error null with a result is a success (' + Msg + ')');
  CheckEquals('{"a":1}', Res, 'result object');
end;

procedure Test_Rpc11_NullIdErrorIsNotIgnored;
var
  Cls, Msg, Res, LogText: string;
  Code: Integer;
begin
  { The agent first answers with an error it could not correlate ("id":
    null), then with the real response. The null-id error must be reported
    as a protocol error (not dropped as an unknown message), and it must not
    be attributed to the waiting request. }
  Cls := CallRig([
    '{"jsonrpc":"2.0","id":null,"error":{"code":-32700,"message":"Parse error"}}',
    '{"jsonrpc":"2.0","id":%ID%,"result":{"ok":true}}'],
    Code, Msg, Res, LogText);
  CheckEquals('', Cls, 'the request completes with its own response (' + Msg + ')');
  CheckEquals('{"ok":true}', Res, 'result');
  Check(Pos('null id', LogText) > 0,
    'the null-id error response must be logged as such; log was: ' + LogText);
  Check(Pos('-32700', LogText) > 0,
    'the logged null-id error must carry its code; log was: ' + LogText);
end;

{ ---------------------------------------------------------------------------
  Requests from the agent
  --------------------------------------------------------------------------- }

procedure Test_Rpc12_NullIdRequestIsNotANotification;
var
  Rig: TPeerRig;
  RequestCalls, NotificationCalls: Integer;
  Written: Integer;
begin
  RequestCalls := 0;
  NotificationCalls := 0;
  Rig := TPeerRig.Create;
  try
    Rig.Peer.RegisterRequestHandler('test/ping',
      procedure(const Id: TAcpRpcId; const Params: TJSONObject; out Result: TJSONObject)
      begin
        TInterlocked.Increment(RequestCalls);
        Result := nil;
      end);
    Rig.Peer.RegisterNotificationHandler('test/ping',
      procedure(const Params: TJSONObject)
      begin
        TInterlocked.Increment(NotificationCalls);
      end);

    Rig.Transport.InjectLine('{"jsonrpc":"2.0","id":null,"method":"test/ping","params":{}}');

    Check(WaitUntil(
      function: Boolean
      begin
        Result := Rig.FindWritten(['"id":null', '-32600']) >= 0;
      end, 3000), 'a request with a null id must be answered with -32600 and id null');
    Written := Rig.FindWritten(['"id":null', '-32600']);
    Check(Pos('"error"', string(Rig.Transport.WrittenLine(Written))) > 0,
      'the answer is an error response');
    CheckEquals(0, TInterlocked.CompareExchange(NotificationCalls, 0, 0),
      'a request with a null id must not be dispatched as a notification');
    CheckEquals(0, TInterlocked.CompareExchange(RequestCalls, 0, 0),
      'a request with a null id is rejected, not executed');
    FreeAndNil(Rig.Peer);
    CheckNoThreadErrors(Rig.Sink.AllText);
  finally
    Rig.Free;
  end;
end;

procedure Test_Rpc13_HandlerExceptionNotEchoed;
const
  DETAIL = 'internal-detail-7f3a C:\Users\someone\secret.txt';
var
  Rig: TPeerRig;
  Idx: Integer;
  Line: string;
begin
  Rig := TPeerRig.Create;
  try
    Rig.Peer.RegisterRequestHandler('test/fail',
      procedure(const Id: TAcpRpcId; const Params: TJSONObject; out Result: TJSONObject)
      begin
        Result := nil;
        raise Exception.Create(DETAIL);
      end);

    Rig.Transport.InjectLine('{"jsonrpc":"2.0","id":7,"method":"test/fail","params":{}}');

    Check(WaitUntil(
      function: Boolean
      begin
        Result := Rig.FindWritten(['"id":7', '"error"']) >= 0;
      end, 3000), 'the failing request must be answered with an error response');
    Idx := Rig.FindWritten(['"id":7', '"error"']);
    Line := string(Rig.Transport.WrittenLine(Idx));
    Check(Pos('-32603', Line) > 0, 'error code is -32603: ' + Line);
    Check(Pos('internal-detail-7f3a', Line) = 0,
      'the exception text must not be sent to the agent: ' + Line);
    Check(Pos('secret.txt', Line) = 0,
      'the exception text must not be sent to the agent: ' + Line);
    Check(Rig.Sink.Contains('internal-detail-7f3a'),
      'the exception text must still be logged locally');
    FreeAndNil(Rig.Peer);
    CheckNoThreadErrors(Rig.Sink.AllText);
  finally
    Rig.Free;
  end;
end;

initialization
  RegisterTest('RPC-01', 'BUG-41 error object without code gets a fixed default code',
    SUITE_DEFAULT, Test_Rpc01_ErrorWithoutCode);
  RegisterTest('RPC-02', 'BUG-41 non-numeric error code gets a fixed default code',
    SUITE_DEFAULT, Test_Rpc02_ErrorCodeNotNumber);
  RegisterTest('RPC-03', 'BUG-41 non-integer error code still completes the request',
    SUITE_DEFAULT, Test_Rpc03_ErrorCodeNotInteger);
  RegisterTest('RPC-04', 'BUG-41 error member that is a string is a protocol error',
    SUITE_DEFAULT, Test_Rpc04_ErrorIsString);
  RegisterTest('RPC-05', 'BUG-41 error member that is an array is a protocol error',
    SUITE_DEFAULT, Test_Rpc05_ErrorIsArray);
  RegisterTest('RPC-06', 'BUG-41 result member that is an array is a protocol error',
    SUITE_DEFAULT, Test_Rpc06_ResultIsArray);
  RegisterTest('RPC-07', 'BUG-41 result member that is a string is a protocol error',
    SUITE_DEFAULT, Test_Rpc07_ResultIsString);
  RegisterTest('RPC-08', 'BUG-41 error null without result is a protocol error',
    SUITE_DEFAULT, Test_Rpc08_ErrorNullOnly);
  RegisterTest('RPC-09', 'BUG-41 result null is an empty successful result',
    SUITE_DEFAULT, Test_Rpc09_ResultNullIsEmptySuccess);
  RegisterTest('RPC-10', 'BUG-41 error null next to a result is a success',
    SUITE_DEFAULT, Test_Rpc10_ErrorNullWithResultIsSuccess);
  RegisterTest('RPC-11', 'BUG-41 error response with null id is logged, not dropped or misattributed',
    SUITE_DEFAULT, Test_Rpc11_NullIdErrorIsNotIgnored);
  RegisterTest('RPC-12', 'BUG-41 request with null id is rejected with -32600, not run as a notification',
    SUITE_DEFAULT, Test_Rpc12_NullIdRequestIsNotANotification);
  RegisterTest('RPC-13', 'BUG-41 handler exception text is logged locally, not sent to the agent',
    SUITE_DEFAULT, Test_Rpc13_HandlerExceptionNotEchoed);
end.
