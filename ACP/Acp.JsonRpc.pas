unit Acp.JsonRpc;

interface

uses
  System.SysUtils, System.Classes, System.SyncObjs, System.Threading,
  System.JSON, System.Generics.Collections, Winapi.Windows,
  Acp.Types, Acp.Errors, Acp.JsonUtils, Acp.Logging, Acp.Transport;

type
  TAcpRpcId = record
  private
    FIsInteger: Boolean;
    FIntValue: Int64;
    FStrValue: string;
  public
    class function FromInt(Value: Int64): TAcpRpcId; static;
    class function FromStr(const Value: string): TAcpRpcId; static;
    function IsInteger: Boolean;
    function AsInt: Int64;
    function AsStr: string;
    function ToJsonValue: TJSONValue;
    function ToString: string;
    function Equals(const Other: TAcpRpcId): Boolean;
  end;

  TAcpRpcMessageKind = (
    mkRequest,
    mkResponse,
    mkNotification,
    mkErrorResponse
  );

  TAcpPendingRequest = class
  private
    FId: TAcpRpcId;
    FEvent: TEvent;
    FResult: TJSONObject;
    FError: EAcpJsonRpcError;
    FCompleted: Boolean;
    FCreatedAt: TDateTime;
    FTimeoutMs: Cardinal;
    FMethod: string;
  public
    constructor Create(const Id: TAcpRpcId; const Method: string; TimeoutMs: Cardinal);
    destructor Destroy; override;
    procedure SetResult(Result: TJSONObject);
    procedure SetError(Error: EAcpJsonRpcError);
    function Wait(TimeoutMs: Cardinal = INFINITE): Boolean;
    property Id: TAcpRpcId read FId;
    property Method: string read FMethod;
    property Result: TJSONObject read FResult;
    property Error: EAcpJsonRpcError read FError;
    property Completed: Boolean read FCompleted;
    property CreatedAt: TDateTime read FCreatedAt;
  end;

  TAcpRequestHandler = reference to procedure(const Id: TAcpRpcId; const Params: TJSONObject; out Result: TJSONObject);
  TAcpNotificationHandler = reference to procedure(const Params: TJSONObject);

  TAcpJsonRpcPeer = class
  private
    FTransport: IAcpTransport;
    FLogger: IAcpLogger;
    FNextId: Int64;
    FPendingLock: TCriticalSection;
    FPendingRequests: TDictionary<string, TAcpPendingRequest>;
    FHandlerLock: TCriticalSection;
    FRequestHandlers: TDictionary<string, TAcpRequestHandler>;
    FNotificationHandlers: TDictionary<string, TAcpNotificationHandler>;
    FReaderThread: TThread;
    FWriterQueue: TThreadedQueue<string>;
    FWriterThread: TThread;
    FStopping: Boolean;
    FStopDone: Boolean;   { Stop ran to its end }
    FLastActivityTick: Int64;
    FOnRawMessage: TAcpRawMessageEvent;
    FOnDisconnected: TThreadProcedure;
    function GenerateId: TAcpRpcId;
    function IdKey(const Id: TAcpRpcId): string;
    procedure DispatchMessage(const Msg: TJSONObject);
    procedure DispatchResponse(const Id: TAcpRpcId; const Msg: TJSONObject);
    procedure DispatchRequest(const Id: TAcpRpcId; const Method: string; const Params: TJSONObject);
    procedure DispatchNotification(const Method: string; const Params: TJSONObject);
    procedure DispatchNullIdMessage(const Msg: TJSONObject; HasMethod, HasError: Boolean);
    procedure SendNullIdErrorResponse(Code: Integer; const Msg: string);
    procedure SendJson(const Json: TJSONObject);
    procedure DoWriterLoop;
    procedure DoReaderLoop;
    procedure HandleDisconnect;
  public
    constructor Create(Transport: IAcpTransport; Logger: IAcpLogger = nil);
    destructor Destroy; override;
    procedure Start;
    { Joins the reader and writer threads, each for a bounded time. A thread
      that has not ended by then is left running and IOThreadsExited stays
      False: the peer, and everything its handlers use, must then be kept. }
    procedure Stop;
    { True on this peer's reader or writer thread, where Stop cannot join. }
    function IsCurrentThreadIOThread: Boolean;
    { True when no reader or writer thread of this peer is running. }
    function IOThreadsExited: Boolean;
    function SendRequest(const Method: string; Params: TJSONObject; TimeoutMs: Cardinal = 30000; HardTimeoutMs: Cardinal = 0): TJSONObject;
    procedure SendNotification(const Method: string; Params: TJSONObject);
    procedure SendResponse(const Id: TAcpRpcId; Result: TJSONObject);
    procedure SendErrorResponse(const Id: TAcpRpcId; Code: Integer; const Msg: string);
    procedure RegisterRequestHandler(const Method: string; Handler: TAcpRequestHandler);
    procedure RegisterNotificationHandler(const Method: string; Handler: TAcpNotificationHandler);
    procedure UnregisterRequestHandler(const Method: string);
    procedure UnregisterNotificationHandler(const Method: string);
    procedure FailAllPending(const Reason: string);
    property OnRawMessage: TAcpRawMessageEvent read FOnRawMessage write FOnRawMessage;
    property OnDisconnected: TThreadProcedure read FOnDisconnected write FOnDisconnected;
  end;

implementation

const
  { Messages the writer queue holds before a send is rejected. }
  WRITER_QUEUE_DEPTH = 1024;
  MALFORMED_RESPONSE_PREFIX = 'Malformed JSON-RPC response from agent: ';

{ Error code of a JSON-RPC error object. A missing, non-numeric,
  non-integer or out-of-range code maps to JSONRPC_INTERNAL_ERROR, so the
  value is always deterministic. }
function JsonRpcErrorCodeOf(const ErrorObj: TJSONObject): Integer;
var
  CodeVal: TJSONValue;
  Code64: Int64;
begin
  Result := JSONRPC_INTERNAL_ERROR;
  Code64 := 0;
  if not Assigned(ErrorObj) then
    Exit;
  CodeVal := ErrorObj.FindValue('code');
  if not (CodeVal is TJSONNumber) then
    Exit;
  try
    Code64 := TJSONNumber(CodeVal).AsInt64;
  except
    Exit;
  end;
  if (Code64 >= Low(Integer)) and (Code64 <= High(Integer)) then
    Result := Integer(Code64);
end;

function NewMalformedResponseError(const Detail: string): EAcpJsonRpcError;
begin
  Result := EAcpJsonRpcError.Create(MALFORMED_RESPONSE_PREFIX + Detail,
    JSONRPC_INTERNAL_ERROR, nil);
end;

{ TAcpRpcId }

class function TAcpRpcId.FromInt(Value: Int64): TAcpRpcId;
begin
  Result.FIsInteger := True;
  Result.FIntValue := Value;
  Result.FStrValue := '';
end;

class function TAcpRpcId.FromStr(const Value: string): TAcpRpcId;
begin
  Result.FIsInteger := False;
  Result.FIntValue := 0;
  Result.FStrValue := Value;
end;

function TAcpRpcId.IsInteger: Boolean;
begin
  Result := FIsInteger;
end;

function TAcpRpcId.AsInt: Int64;
begin
  Result := FIntValue;
end;

function TAcpRpcId.AsStr: string;
begin
  if FIsInteger then
    Result := IntToStr(FIntValue)
  else
    Result := FStrValue;
end;

function TAcpRpcId.ToJsonValue: TJSONValue;
begin
  if FIsInteger then
    Result := TJSONNumber.Create(FIntValue)
  else
    Result := TJSONString.Create(FStrValue);
end;

function TAcpRpcId.ToString: string;
begin
  Result := AsStr;
end;

function TAcpRpcId.Equals(const Other: TAcpRpcId): Boolean;
begin
  if FIsInteger and Other.FIsInteger then
    Result := FIntValue = Other.FIntValue
  else if (not FIsInteger) and (not Other.FIsInteger) then
    Result := FStrValue = Other.FStrValue
  else
    Result := AsStr = Other.AsStr;
end;

{ TAcpPendingRequest }

constructor TAcpPendingRequest.Create(const Id: TAcpRpcId; const Method: string; TimeoutMs: Cardinal);
begin
  inherited Create;
  FId := Id;
  FMethod := Method;
  FTimeoutMs := TimeoutMs;
  FEvent := TEvent.Create(nil, True, False, '');
  FResult := nil;
  FError := nil;
  FCompleted := False;
  FCreatedAt := Now;
end;

destructor TAcpPendingRequest.Destroy;
begin
  FResult.Free;
  FError.Free;
  FEvent.Free;
  inherited;
end;

procedure TAcpPendingRequest.SetResult(Result: TJSONObject);
begin
  { Takes ownership of Result }
  FResult := Result;
  FCompleted := True;
  FEvent.SetEvent;
end;

procedure TAcpPendingRequest.SetError(Error: EAcpJsonRpcError);
begin
  { Takes ownership of Error }
  FError := Error;
  FCompleted := True;
  FEvent.SetEvent;
end;

function TAcpPendingRequest.Wait(TimeoutMs: Cardinal): Boolean;
begin
  Result := FEvent.WaitFor(TimeoutMs) = wrSignaled;
end;

{ TAcpJsonRpcPeer }

constructor TAcpJsonRpcPeer.Create(Transport: IAcpTransport; Logger: IAcpLogger);
begin
  inherited Create;
  FTransport := Transport;
  FLogger := Logger;
  FNextId := 0;
  FPendingLock := TCriticalSection.Create;
  FPendingRequests := TDictionary<string, TAcpPendingRequest>.Create;
  FHandlerLock := TCriticalSection.Create;
  FRequestHandlers := TDictionary<string, TAcpRequestHandler>.Create;
  FNotificationHandlers := TDictionary<string, TAcpNotificationHandler>.Create;
    FWriterQueue := TThreadedQueue<string>.Create(WRITER_QUEUE_DEPTH, 1, INFINITE);
    FStopping := True;
    FStopDone := True;
  FLastActivityTick := Int64(GetTickCount64);
end;

destructor TAcpJsonRpcPeer.Destroy;
begin
  Stop;
  { TAcpAgent frees a peer only once IOThreadsExited. A direct user of this
    class that frees it earlier gets no protection: the thread is detached
    rather than waited for. }
  if Assigned(FReaderThread) then
    if WaitForSingleObject(FReaderThread.Handle, 0) = WAIT_OBJECT_0 then
      FreeAndNil(FReaderThread)
    else
      FReaderThread.FreeOnTerminate := True;
  if Assigned(FWriterThread) then
    if WaitForSingleObject(FWriterThread.Handle, 0) = WAIT_OBJECT_0 then
      FreeAndNil(FWriterThread)
    else
      FWriterThread.FreeOnTerminate := True;
  FWriterQueue.Free;
  FRequestHandlers.Free;
  FNotificationHandlers.Free;
  FHandlerLock.Free;
  FailAllPending('Peer destroyed');
  FPendingRequests.Free;
  FPendingLock.Free;
  inherited;
end;

function TAcpJsonRpcPeer.GenerateId: TAcpRpcId;
begin
  Result := TAcpRpcId.FromInt(TInterlocked.Increment(FNextId));
end;

function TAcpJsonRpcPeer.IdKey(const Id: TAcpRpcId): string;
begin
  if Id.IsInteger then
    Result := 'i:' + IntToStr(Id.AsInt)
  else
    Result := 's:' + Id.AsStr;
end;

procedure TAcpJsonRpcPeer.Start;
begin
  FStopping := False;
  FStopDone := False;

  { Start writer thread }
  FWriterThread := TThread.CreateAnonymousThread(
    procedure
    begin
      DoWriterLoop;
    end);
  FWriterThread.FreeOnTerminate := False;
  FWriterThread.Start;

  { Start reader thread }
  FReaderThread := TThread.CreateAnonymousThread(
    procedure
    begin
      DoReaderLoop;
    end);
  FReaderThread.FreeOnTerminate := False;
  FReaderThread.Start;

  if Assigned(FLogger) then
    FLogger.Log(llInfo, 'JSON-RPC peer started');
end;

procedure TAcpJsonRpcPeer.Stop;
const
  { Bounded thread-join timeout. Under normal conditions the reader/writer
    threads exit within milliseconds of transport close (the reader's ReadLine
    returns False when the transport enters atsError; the writer's PopItem
    returns wrAbandoned after DoShutDown). This 10-second cap is pure
    defense-in-depth so a UI caller waiting synchronously on Stop can never
    hang indefinitely on a stuck thread. If the timeout fires the thread
    object is kept: IOThreadsExited reports it, and the owner keeps the peer
    until the thread has ended. }
  THREAD_JOIN_TIMEOUT_MS = 10000;
begin
  { Every step may be repeated: a Stop that a logger's exception cut short is
    run again from the top. }
  if FStopDone then Exit;
  FStopping := True;

  { Close transport to unblock reader }
  if Assigned(FTransport) then
    FTransport.Close;

  { Signal writer queue }
  FWriterQueue.DoShutDown;

  { Wait for reader thread (bounded) — TThread.WaitFor has no timeout
    overload in this RTL version, so use WaitForSingleObject on the thread
    handle directly. }
  if Assigned(FReaderThread) then
  begin
    if WaitForSingleObject(FReaderThread.Handle, THREAD_JOIN_TIMEOUT_MS) = WAIT_OBJECT_0 then
      FreeAndNil(FReaderThread)
    else
    begin
      if Assigned(FLogger) then
        FLogger.Log(llWarn,
          'Reader thread did not exit within ' +
          IntToStr(THREAD_JOIN_TIMEOUT_MS) + 'ms, left running');
    end;
  end;

  { Wait for writer thread (bounded) }
  if Assigned(FWriterThread) then
  begin
    if WaitForSingleObject(FWriterThread.Handle, THREAD_JOIN_TIMEOUT_MS) = WAIT_OBJECT_0 then
      FreeAndNil(FWriterThread)
    else
    begin
      if Assigned(FLogger) then
        FLogger.Log(llWarn,
          'Writer thread did not exit within ' +
          IntToStr(THREAD_JOIN_TIMEOUT_MS) + 'ms, left running');
    end;
  end;

  FailAllPending('Peer stopped');
  FStopDone := True;

  if Assigned(FLogger) then
    FLogger.Log(llInfo, 'JSON-RPC peer stopped');
end;

function TAcpJsonRpcPeer.IsCurrentThreadIOThread: Boolean;
var
  Current: TThreadID;
begin
  Current := TThread.CurrentThread.ThreadID;
  Result := (Assigned(FReaderThread) and (FReaderThread.ThreadID = Current)) or
    (Assigned(FWriterThread) and (FWriterThread.ThreadID = Current));
end;

function TAcpJsonRpcPeer.IOThreadsExited: Boolean;
begin
  Result :=
    ((FReaderThread = nil) or
     (WaitForSingleObject(FReaderThread.Handle, 0) = WAIT_OBJECT_0)) and
    ((FWriterThread = nil) or
     (WaitForSingleObject(FWriterThread.Handle, 0) = WAIT_OBJECT_0));
end;

procedure TAcpJsonRpcPeer.DoReaderLoop;
var
  Line: UTF8String;
  Msg: TJSONObject;
begin
  while not FStopping do
  begin

    try
      if not FTransport.ReadLine(Line, 5000) then
      begin
        if FTransport.GetState = atsError then
        begin
          HandleDisconnect;
          Break;
        end;
        Continue;
      end;
    except
      on E: Exception do
      begin
        if Assigned(FLogger) then
          FLogger.Log(llError, 'Reader error: ' + E.ClassName + ': ' + E.Message);
        HandleDisconnect;
        Break;
      end;
    end;

      if Length(Line) = 0 then Continue;

    { Track last inbound activity: SendRequest enforces TimeoutMs as an
      idle deadline measured from this stamp. }
    TInterlocked.Exchange(FLastActivityTick, Int64(GetTickCount64));

    { Raw message hook }
    if Assigned(FOnRawMessage) then
    begin
      try
        FOnRawMessage(mdAgentToClient, Now, string(Line));
      except
      end;
    end;

    { Parse JSON }
    try
      Msg := NewJson(string(Line));
    except
      on E: Exception do
      begin
        if Assigned(FLogger) then
          FLogger.Log(llError, 'JSON parse error: ' + E.Message + ' line: ' + Copy(string(Line), 1, 200));
        Continue;
      end;
    end;

    try
      DispatchMessage(Msg);
    except
      on E: Exception do
      begin
        if Assigned(FLogger) then
          FLogger.Log(llError, 'Dispatch error: ' + E.ClassName + ': ' + E.Message);
      end;
    end;

    Msg.Free;
  end;
end;

procedure TAcpJsonRpcPeer.DoWriterLoop;
var
  Line: string;
begin
  while not FStopping do
  begin
    case FWriterQueue.PopItem(Line) of
      wrSignaled:
        begin
          { After DoShutDown, PopItem on an empty queue still returns wrSignaled
            (with an empty line), and the transport is already closed. }
          if FStopping then Break;
          try
            FTransport.SendLine(UTF8String(Line));
          except
            on E: Exception do
            begin
              if Assigned(FLogger) then
                FLogger.Log(llError, 'Writer error: ' + E.ClassName + ': ' + E.Message);
            end;
          end;
        end;
      wrTimeout: Continue;
      wrAbandoned, wrError: Break;
    end;
  end;
end;

procedure TAcpJsonRpcPeer.DispatchMessage(const Msg: TJSONObject);
var
  IdVal: TJSONValue;
  RpcId: TAcpRpcId;
  Method: string;
  HasId: Boolean;
  HasMethod: Boolean;
  HasResult: Boolean;
  HasError: Boolean;
  ResultObj: TJSONObject;
  ErrorObj: TJSONObject;
  Params: TJSONObject;
  ErrorCode: Integer;
  ErrorMsg: string;
  ErrorData: TJSONValue;
  JErr: EAcpJsonRpcError;
begin
  { Determine message type }
  HasId := False;
  HasMethod := False;
  HasResult := False;
  HasError := False;

  IdVal := Msg.FindValue('id');
  HasId := Assigned(IdVal) and not (IdVal is TJSONNull);

  if TryGetString(Msg, 'method', Method) then
    HasMethod := True;

  if Assigned(Msg.FindValue('result')) then
    HasResult := True;

  if Assigned(Msg.FindValue('error')) then
    HasError := True;

  { JSON-RPC 2.0: a notification is a message WITHOUT an "id" member. A
    message whose id is null is a request or a response whose id could not
    be determined; it must never be dispatched as a notification. }
  if Assigned(IdVal) and (IdVal is TJSONNull) then
  begin
    DispatchNullIdMessage(Msg, HasMethod, HasError);
    Exit;
  end;

  { Parse ID }
  if HasId then
  begin
    if IdVal is TJSONNumber then
      RpcId := TAcpRpcId.FromInt((IdVal as TJSONNumber).AsInt64)
    else if IdVal is TJSONString then
      RpcId := TAcpRpcId.FromStr((IdVal as TJSONString).Value)
    else
    begin
      if Assigned(FLogger) then
        FLogger.Log(llError, 'Invalid id type in message');
      Exit;
    end;
  end;

  { Dispatch based on type }
  if HasId and HasMethod then
  begin
    { Request (Agent -> Client) }
    if TryGetObject(Msg, 'params', Params) then
      DispatchRequest(RpcId, Method, Params)
    else
      DispatchRequest(RpcId, Method, nil);
  end
  else if HasId and (HasResult or HasError) then
  begin
    { Response or Error Response }
    DispatchResponse(RpcId, Msg);
  end
  else if HasMethod and (not HasId) then
  begin
    { Notification }
    if TryGetObject(Msg, 'params', Params) then
      DispatchNotification(Method, Params)
    else
      DispatchNotification(Method, nil);
  end
  else
  begin
    if Assigned(FLogger) then
      FLogger.Log(llWarn, 'Unknown message type');
  end;
end;

procedure TAcpJsonRpcPeer.DispatchResponse(const Id: TAcpRpcId; const Msg: TJSONObject);
var
  Key: string;
  Pending: TAcpPendingRequest;
  ErrorVal: TJSONValue;
  ResultVal: TJSONValue;
  ErrorObj: TJSONObject;
  ErrorCode: Integer;
  ErrorMsg: string;
  ErrorData: TJSONValue;
  DataVal: TJSONValue;
  JErr: EAcpJsonRpcError;
  ResultObj: TJSONObject;
  Malformed: Boolean;
begin
  Key := IdKey(Id);

  FPendingLock.Enter;
  try
    if FPendingRequests.TryGetValue(Key, Pending) then
      FPendingRequests.Remove(Key)
    else
    begin
      if Assigned(FLogger) then
        FLogger.Log(llWarn, 'Response for unknown id: ' + Id.AsStr);
      Exit;
    end;
  finally
    FPendingLock.Leave;
  end;

  { Pending is no longer in the table, so nothing else will ever complete
    it: every path below must call SetError or SetResult exactly once, even
    when the message is malformed. }
  JErr := nil;
  ResultObj := nil;
  Malformed := False;
  try
    ErrorVal := Msg.FindValue('error');
    ResultVal := Msg.FindValue('result');
    if Assigned(ErrorVal) and not (ErrorVal is TJSONNull) then
    begin
      if ErrorVal is TJSONObject then
      begin
        ErrorObj := TJSONObject(ErrorVal);
        ErrorCode := JsonRpcErrorCodeOf(ErrorObj);
        if not TryGetString(ErrorObj, 'message', ErrorMsg) then
          ErrorMsg := 'JSON-RPC error ' + IntToStr(ErrorCode);
        ErrorData := nil;
        DataVal := ErrorObj.FindValue('data');
        if Assigned(DataVal) then
          ErrorData := DataVal.Clone as TJSONValue;
        JErr := EAcpJsonRpcError.Create(ErrorMsg, ErrorCode, ErrorData);
      end
      else
      begin
        Malformed := True;
        JErr := NewMalformedResponseError('"error" is not an object');
      end;
    end
    else if Assigned(ResultVal) then
    begin
      if ResultVal is TJSONNull then
        ResultObj := TJSONObject.Create  { "result": null = empty result }
      else if ResultVal is TJSONObject then
        { Re-parse into an independent object to avoid sharing internals. }
        ResultObj := NewJson(ResultVal.ToJSON)
      else
      begin
        Malformed := True;
        JErr := NewMalformedResponseError('"result" is not an object');
      end;
    end
    else
    begin
      { Only reachable with "error": null and no "result". }
      Malformed := True;
      JErr := NewMalformedResponseError('neither "result" nor "error"');
    end;
  except
    on E: Exception do
    begin
      FreeAndNil(ResultObj);
      FreeAndNil(JErr);
      if Assigned(FLogger) then
        FLogger.Log(llError, 'Malformed response for id ' + Id.AsStr + ': ' +
          E.ClassName + ': ' + E.Message);
      Malformed := True;
      JErr := NewMalformedResponseError('response could not be read');
    end;
  end;

  if Assigned(JErr) then
  begin
    if Malformed and Assigned(FLogger) then
      FLogger.Log(llError, JErr.Message + ' (id ' + Id.AsStr + ')');
    Pending.SetError(JErr);
  end
  else
    Pending.SetResult(ResultObj);
end;

procedure TAcpJsonRpcPeer.DispatchRequest(const Id: TAcpRpcId; const Method: string; const Params: TJSONObject);
var
  Handler: TAcpRequestHandler;
  Result: TJSONObject;
begin
  FHandlerLock.Enter;
  try
    if not FRequestHandlers.TryGetValue(Method, Handler) then
    begin
      { Method not found }
      SendErrorResponse(Id, JSONRPC_METHOD_NOT_FOUND, 'Method not found: ' + Method);
      Exit;
    end;
  finally
    FHandlerLock.Leave;
  end;

  try
    Result := nil;
    Handler(Id, Params, Result);
    if Assigned(Result) then
      SendResponse(Id, Result)
    else
      SendResponse(Id, TJSONObject.Create);
  except
    on E: Exception do
    begin
      { The details stay in the local log; the agent only gets a generic
        message (exception texts can carry local paths and other internals). }
      if Assigned(FLogger) then
        FLogger.Log(llError, 'Request handler error (' + Method + '): ' +
          E.ClassName + ': ' + E.Message);
      SendErrorResponse(Id, JSONRPC_INTERNAL_ERROR, 'Internal error');
    end;
  end;
end;

procedure TAcpJsonRpcPeer.DispatchNotification(const Method: string; const Params: TJSONObject);
var
  Handler: TAcpNotificationHandler;
begin
  FHandlerLock.Enter;
  try
    if not FNotificationHandlers.TryGetValue(Method, Handler) then
    begin
      if Assigned(FLogger) then
        FLogger.Log(llDebug, 'No handler for notification: ' + Method);
      Exit;
    end;
  finally
    FHandlerLock.Leave;
  end;

  try
    Handler(Params);
  except
    on E: Exception do
    begin
      if Assigned(FLogger) then
        FLogger.Log(llError, 'Notification handler error: ' + E.ClassName + ': ' + E.Message);
    end;
  end;
end;

procedure TAcpJsonRpcPeer.DispatchNullIdMessage(const Msg: TJSONObject;
  HasMethod, HasError: Boolean);
var
  ErrorObj: TJSONObject;
  ErrorMsg: string;
  Method: string;
begin
  if HasMethod then
  begin
    { A request with "id": null. Its answer could not be correlated by the
      agent either, so it is rejected instead of being executed. }
    TryGetString(Msg, 'method', Method);
    if Assigned(FLogger) then
      FLogger.Log(llWarn, 'Rejected request with null id: ' + Method);
    SendNullIdErrorResponse(JSONRPC_INVALID_REQUEST,
      'Invalid Request: null id is not supported');
  end
  else if HasError then
  begin
    { An error response the agent could not correlate with a request (for
      example a parse error). It is reported, but no pending request is
      failed: it cannot be told which message it refers to, and it may be
      about a notification (which has no pending entry). }
    if Assigned(FLogger) then
    begin
      if TryGetObject(Msg, 'error', ErrorObj) then
      begin
        if not TryGetString(ErrorObj, 'message', ErrorMsg) then
          ErrorMsg := '';
        FLogger.Log(llError, 'Agent sent an error response with null id: code ' +
          IntToStr(JsonRpcErrorCodeOf(ErrorObj)) + ', message: ' +
          Copy(ErrorMsg, 1, 200));
      end
      else
        FLogger.Log(llError,
          'Agent sent an error response with null id and a malformed "error" member');
    end;
  end
  else
  begin
    if Assigned(FLogger) then
      FLogger.Log(llWarn, 'Ignored response with null id and no error');
  end;
end;

procedure TAcpJsonRpcPeer.SendNullIdErrorResponse(Code: Integer; const Msg: string);
var
  JsonMsg: TJSONObject;
  ErrObj: TJSONObject;
begin
  JsonMsg := TJSONObject.Create;
  try
    JsonMsg.AddPair('jsonrpc', '2.0');
    JsonMsg.AddPair('id', TJSONNull.Create);
    ErrObj := TJSONObject.Create;
    JsonMsg.AddPair('error', ErrObj);
    ErrObj.AddPair('code', TJSONNumber.Create(Code));
    ErrObj.AddPair('message', Msg);
    SendJson(JsonMsg);
  finally
    JsonMsg.Free;
  end;
end;

procedure TAcpJsonRpcPeer.SendJson(const Json: TJSONObject);
var
  Line: string;
begin
  if FStopping then
    raise EAcpDisconnectedError.Create('Peer is stopping');

  Line := Json.ToJSON;

  { Raw message hook }
  if Assigned(FOnRawMessage) then
  begin
    try
      FOnRawMessage(mdClientToAgent, Now, Line);
    except
    end;
  end;

  { PushItem reports a full queue (wrTimeout after the 1 ms push timeout) or
    a shut-down queue (wrAbandoned) through its result, never by raising.
    Ignoring that result used to drop the line silently while the caller
    believed it was sent.

    What a send call reports, and no more:
      - attempted: every call that gets here; the raw-message hook above has
        already seen the line, so the hook also sees attempts that are then
        rejected (it runs first to keep its order against the agent's
        replies; a rejected line is logged here as not sent);
      - accepted (normal return): the line is in the bounded queue. That is
        NOT a delivery guarantee: the writer thread writes it later, unless
        Stop shuts the queue down first (accepted but unwritten lines are
        then discarded without a report) or the transport fails (the writer
        only logs that, the caller is not told);
      - rejected (raises): the line was not enqueued (or, rarely, see the
        wrSignaled branch below); EAcpTransportError when the queue is full,
        EAcpDisconnectedError when the peer is stopping or the queue has
        been shut down.
    Order: the writer writes in queue order, i.e. the order in which pushes
    completed. Lines of one calling thread keep that thread's call order;
    calls from different threads have no global call order. }
  case FWriterQueue.PushItem(Line) of
    wrSignaled:
      { On the RTL in use (Delphi 12, seen in the third Windows acceptance)
        PushItem on a queue that DoShutDown has shut down returns wrSignaled
        WITHOUT adding the item. ShutDown never becomes False again, so
        checking it after the push catches every such line. A line that was
        queued just before the shutdown is reported the same way; Stop
        would discard it anyway (the writer leaves on FStopping), except in
        the narrow case where the writer had already taken it before Stop
        set FStopping: then it is written and the caller still sees
        EAcpDisconnectedError. So a normal return always means "queued
        before the shutdown"; a refusal can, rarely, cover a line that went
        out. }
      if FWriterQueue.ShutDown then
      begin
        if Assigned(FLogger) then
          FLogger.Log(llDebug, 'Writer queue shut down: message not sent');
        raise EAcpDisconnectedError.Create('Peer is stopping: message not sent');
      end;
    wrTimeout:
      begin
        if Assigned(FLogger) then
          FLogger.Log(llWarn, 'Writer queue full: message not sent');
        raise EAcpTransportError.Create(
          'Writer queue is full (' + IntToStr(WRITER_QUEUE_DEPTH) +
          ' messages waiting): message not sent');
      end;
  else
    raise EAcpDisconnectedError.Create('Peer is stopping');
  end;
end;

function TAcpJsonRpcPeer.SendRequest(const Method: string; Params: TJSONObject; TimeoutMs: Cardinal; HardTimeoutMs: Cardinal): TJSONObject;
const
  WaitSliceMs = 250;
var
  Id: TAcpRpcId;
  Msg: TJSONObject;
  Pending: TAcpPendingRequest;
  Key: string;
  SendTick, LastActivity, IdleMs: Int64;
  SliceMs: Cardinal;
begin
  Result := nil;

  Id := GenerateId;
  Key := IdKey(Id);

  { Create pending request }
  Pending := TAcpPendingRequest.Create(Id, Method, TimeoutMs);

  FPendingLock.Enter;
  try
    FPendingRequests.Add(Key, Pending);
  finally
    FPendingLock.Leave;
  end;

  { Build and send request }
  Msg := TJSONObject.Create;
  Msg.AddPair('jsonrpc', '2.0');
  Msg.AddPair('id', Id.ToJsonValue);
  Msg.AddPair('method', Method);
  if Assigned(Params) then
    Msg.AddPair('params', Params)
  else
    Msg.AddPair('params', TJSONObject.Create);

  try
    SendJson(Msg);
  except
    on E: Exception do
    begin
      Msg.Free;
      FPendingLock.Enter;
      try
        FPendingRequests.Remove(Key);
      finally
        FPendingLock.Leave;
      end;
      Pending.Free;
      raise;
    end;
  end;
  Msg.Free;

  { Wait for response. TimeoutMs is enforced as an IDLE deadline: it is
    measured from the most recent inbound message from the agent (or from
    the moment this request was sent if nothing has arrived since). A
    request that is actively streaming events (session/prompt chunks,
    tool calls, permission requests) therefore never times out mid-work,
    while a silently hung agent still trips the timeout. }
  SendTick := Int64(GetTickCount64);
  while True do
  begin
    LastActivity := TInterlocked.CompareExchange(FLastActivityTick, 0, 0);
    if LastActivity < SendTick then
      LastActivity := SendTick;
    IdleMs := Int64(GetTickCount64) - LastActivity;
    if (TimeoutMs <> INFINITE) and (IdleMs >= TimeoutMs) then
    begin
      { Idle timeout }
      FPendingLock.Enter;
      try
        FPendingRequests.Remove(Key);
      finally
        FPendingLock.Leave;
      end;
      Pending.Free;
      raise EAcpTimeoutError.Create('Request timeout: ' + Method + ' (id=' + Id.AsStr + ')');
    end;
    { Hard timeout: fires regardless of idle activity. Measured from the
      moment the request was sent, not from last inbound activity. This
      prevents a hung agent that keeps emitting non-response lines (e.g.
      stderr noise, progress messages) from resetting the idle timer
      indefinitely. Only engaged when HardTimeoutMs > 0. }
    if (HardTimeoutMs > 0) and (Int64(GetTickCount64) - SendTick >= Int64(HardTimeoutMs)) then
    begin
      FPendingLock.Enter;
      try
        FPendingRequests.Remove(Key);
      finally
        FPendingLock.Leave;
      end;
      Pending.Free;
      raise EAcpTimeoutError.Create('Request hard timeout: ' + Method +
        ' (id=' + Id.AsStr + ', elapsed=' +
        IntToStr(Int64(GetTickCount64) - SendTick) + 'ms)');
    end;
    if TimeoutMs = INFINITE then
      SliceMs := WaitSliceMs
    else
    begin
      SliceMs := TimeoutMs - Cardinal(IdleMs);
      if SliceMs > WaitSliceMs then SliceMs := WaitSliceMs;
    end;
    { When hard timeout is active, cap the slice to the remaining hard deadline
      so we wake up in time to enforce it. }
    if HardTimeoutMs > 0 then
    begin
      var HardRemaining: Cardinal;
      var HardElapsed: Int64;
      HardElapsed := Int64(GetTickCount64) - SendTick;
      if HardElapsed >= Int64(HardTimeoutMs) then
        SliceMs := 0
      else
      begin
        HardRemaining := Cardinal(Int64(HardTimeoutMs) - HardElapsed);
        if HardRemaining < SliceMs then
          SliceMs := HardRemaining;
        if SliceMs = 0 then
          SliceMs := 1;
      end;
    end;
    if Pending.Wait(SliceMs) then Break;
  end;

  { Check for error }
  if Assigned(Pending.Error) then
  begin
    var Err := Pending.Error;
    Pending.FError := nil; { Prevent double free }
    Pending.Free;
    raise Err;
  end;

  { Return result (transfer ownership) }
  Result := Pending.Result;
  Pending.FResult := nil;
  Pending.Free;
end;

procedure TAcpJsonRpcPeer.SendNotification(const Method: string; Params: TJSONObject);
var
  Msg: TJSONObject;
begin
  Msg := TJSONObject.Create;
  Msg.AddPair('jsonrpc', '2.0');
  Msg.AddPair('method', Method);
  if Assigned(Params) then
    Msg.AddPair('params', Params)
  else
    Msg.AddPair('params', TJSONObject.Create);

  try
    SendJson(Msg);
  finally
    Msg.Free;
  end;
end;

procedure TAcpJsonRpcPeer.SendResponse(const Id: TAcpRpcId; Result: TJSONObject);
var
  Msg: TJSONObject;
begin
  Msg := TJSONObject.Create;
  Msg.AddPair('jsonrpc', '2.0');
  Msg.AddPair('id', Id.ToJsonValue);
  if Assigned(Result) then
    Msg.AddPair('result', Result)
  else
    Msg.AddPair('result', TJSONNull.Create);
  try
    SendJson(Msg);
  finally
    Msg.Free;
  end;
end;

procedure TAcpJsonRpcPeer.SendErrorResponse(const Id: TAcpRpcId; Code: Integer; const Msg: string);
var
  JsonMsg: TJSONObject;
  ErrObj: TJSONObject;
begin
  JsonMsg := TJSONObject.Create;
  JsonMsg.AddPair('jsonrpc', '2.0');
  JsonMsg.AddPair('id', Id.ToJsonValue);
  ErrObj := TJSONObject.Create;
  ErrObj.AddPair('code', TJSONNumber.Create(Code));
  ErrObj.AddPair('message', Msg);
  JsonMsg.AddPair('error', ErrObj);
  try
    SendJson(JsonMsg);
  finally
    JsonMsg.Free;
  end;
end;

procedure TAcpJsonRpcPeer.RegisterRequestHandler(const Method: string; Handler: TAcpRequestHandler);
begin
  FHandlerLock.Enter;
  try
    FRequestHandlers.AddOrSetValue(Method, Handler);
  finally
    FHandlerLock.Leave;
  end;
end;

procedure TAcpJsonRpcPeer.RegisterNotificationHandler(const Method: string; Handler: TAcpNotificationHandler);
begin
  FHandlerLock.Enter;
  try
    FNotificationHandlers.AddOrSetValue(Method, Handler);
  finally
    FHandlerLock.Leave;
  end;
end;

procedure TAcpJsonRpcPeer.UnregisterRequestHandler(const Method: string);
begin
  FHandlerLock.Enter;
  try
    FRequestHandlers.Remove(Method);
  finally
    FHandlerLock.Leave;
  end;
end;

procedure TAcpJsonRpcPeer.UnregisterNotificationHandler(const Method: string);
begin
  FHandlerLock.Enter;
  try
    FNotificationHandlers.Remove(Method);
  finally
    FHandlerLock.Leave;
  end;
end;

procedure TAcpJsonRpcPeer.FailAllPending(const Reason: string);
var
  Pair: TPair<string, TAcpPendingRequest>;
  JErr: EAcpJsonRpcError;
  PendingList: TList<TAcpPendingRequest>;
  i: Integer;
begin
  FPendingLock.Enter;
  try
    { Copy pending requests to a list, clear dictionary, then fail them outside the lock }
    PendingList := TList<TAcpPendingRequest>.Create;
    try
      for Pair in FPendingRequests do
        PendingList.Add(Pair.Value);
      FPendingRequests.Clear;

      for i := 0 to PendingList.Count - 1 do
      begin
        JErr := EAcpJsonRpcError.Create(Reason, -1, nil);
        PendingList[i].SetError(JErr);
      end;
    finally
      PendingList.Free;
    end;
  finally
    FPendingLock.Leave;
  end;
end;

procedure TAcpJsonRpcPeer.HandleDisconnect;
begin
  { Stop closes the transport to unblock the reader, which then sees the
    closed transport here. That is a normal shutdown, not a disconnect:
    Stop fails the pending requests itself and OnDisconnected is not fired. }
  if FStopping then
  begin
    if Assigned(FLogger) then
      FLogger.Log(llDebug, 'Transport closed by Stop');
    Exit;
  end;
  if Assigned(FLogger) then
    FLogger.Log(llInfo, 'Agent disconnected');
  FailAllPending('Agent disconnected');
  if Assigned(FOnDisconnected) then
  begin
    try
      FOnDisconnected;
    except
    end;
  end;
end;

end.
