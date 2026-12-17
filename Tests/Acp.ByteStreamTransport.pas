unit Acp.ByteStreamTransport;

{ In-process byte-stream test double for IAcpTransport (test code only).

  - The "agent" side injects raw bytes (optionally split into chunks by a
    split plan); the client side reads them through ReadLine, which frames
    lines with the same rules as the production TAcpStdioTransport.
  - ReadLine honours TimeoutMs by waiting on an event (no fixed Sleep).
  - InjectError moves the transport to atsError, which is what the JSON-RPC
    reader loop treats as a disconnect.
  - Close also moves the state to atsError, exactly like
    TAcpStdioTransport.Close; SendLine after Close raises EAcpTransportError.
  - Every line the client writes is recorded (with a tick stamp) and can be
    observed through an optional OnLineSent callback, which is how in-process
    scripted agents answer requests.

  Hold it ONLY through interface references (IAcpByteStreamTransport /
  IAcpTransport). Never keep a TAcpByteStreamTransport object reference and
  never call Free on it. }

interface

uses
  System.SysUtils, System.Classes, System.SyncObjs, System.Generics.Collections,
  Winapi.Windows, Acp.Transport, Acp.Errors;

type
  { Called on the thread that called SendLine (the JSON-RPC writer thread),
    outside the transport lock, after the line has been recorded. }
  TAcpLineSentProc = reference to procedure(const ALine: UTF8String);

  IAcpByteStreamTransport = interface(IAcpTransport)
    ['{3095540F-7875-425F-9756-E997CC124B73}']
    { Queue Bytes for the read side. SplitPlan lists chunk sizes; every chunk
      is handed to the reader as a separate "pipe read". Bytes not covered by
      the plan form one final chunk. nil / empty plan = one chunk. }
    procedure InjectBytes(const Bytes: TBytes; const SplitPlan: TArray<Integer>);
    { Queue the UTF-8 encoding of Text exactly as given (no line feed added). }
    procedure InjectUtf8(const Text: string; const SplitPlan: TArray<Integer>);
    { Queue one line (a LF is appended). }
    procedure InjectLine(const ALine: UTF8String);
    { Simulate a broken pipe / agent exit: state becomes atsError. }
    procedure InjectError(const Reason: string);
    function ErrorReason: string;
    { Lines written by the client, oldest first, without the trailing LF. }
    function WrittenCount: Integer;
    function WrittenLine(Index: Integer): UTF8String;
    function WrittenLines: TArray<UTF8String>;
    function WrittenTick(Index: Integer): UInt64;
    procedure SetOnLineSent(const Proc: TAcpLineSentProc);
    { First exception raised by the OnLineSent callback ('' if none). The
      callback runs on the peer's writer thread, which only logs exceptions,
      so tests must assert on this. }
    function CallbackFailure: string;
    function GetMaxMessageSize: Cardinal;
    procedure SetMaxMessageSize(Value: Cardinal);
    property MaxMessageSize: Cardinal read GetMaxMessageSize write SetMaxMessageSize;
  end;

  TAcpByteStreamTransport = class(TInterfacedObject, IAcpTransport,
    IAcpByteStreamTransport)
  private
    FLock: TCriticalSection;
    FDataEvent: TEvent;            { manual reset; set when chunks arrive or the state changes }
    FState: TAcpTransportState;
    FChunks: TQueue<TBytes>;
    FReadBuffer: TBytes;
    FReadBufferPos: Integer;
    FMaxMessageSize: Cardinal;
    FErrorReason: string;
    FClosed: Boolean;
    FWrittenLines: TList<UTF8String>;
    FWrittenTicks: TList<UInt64>;
    FOnLineSent: TAcpLineSentProc;
    FCallbackFailure: string;
    function ExtractLine(out Line: UTF8String): Boolean;
    procedure AppendChunk(const Data: TBytes);
  public
    constructor Create;
    destructor Destroy; override;
    { IAcpTransport }
    procedure Start;
    procedure SendLine(const ALine: UTF8String);
    function ReadLine(out ALine: UTF8String; TimeoutMs: Cardinal): Boolean;
    procedure Close;
    function GetState: TAcpTransportState;
    function IsConnected: Boolean;
    { IAcpByteStreamTransport }
    procedure InjectBytes(const Bytes: TBytes; const SplitPlan: TArray<Integer>);
    procedure InjectUtf8(const Text: string; const SplitPlan: TArray<Integer>);
    procedure InjectLine(const ALine: UTF8String);
    procedure InjectError(const Reason: string);
    function ErrorReason: string;
    function WrittenCount: Integer;
    function WrittenLine(Index: Integer): UTF8String;
    function WrittenLines: TArray<UTF8String>;
    function WrittenTick(Index: Integer): UInt64;
    procedure SetOnLineSent(const Proc: TAcpLineSentProc);
    function CallbackFailure: string;
    function GetMaxMessageSize: Cardinal;
    procedure SetMaxMessageSize(Value: Cardinal);
  end;

function NewByteStreamTransport: IAcpByteStreamTransport;

{ Split plan helpers. }
function SplitEvery(TotalBytes, ChunkSize: Integer): TArray<Integer>;
function Utf8Len(const Text: string): Integer;

implementation

const
  { Same limit as Acp.StdioTransport DEFAULT_MAX_MESSAGE. }
  DEFAULT_MAX_MESSAGE = 10 * 1024 * 1024;

function NewByteStreamTransport: IAcpByteStreamTransport;
begin
  Result := TAcpByteStreamTransport.Create;
end;

function SplitEvery(TotalBytes, ChunkSize: Integer): TArray<Integer>;
var
  Count, I: Integer;
begin
  Result := nil;
  if (TotalBytes <= 0) or (ChunkSize <= 0) then
    Exit;
  Count := (TotalBytes + ChunkSize - 1) div ChunkSize;
  SetLength(Result, Count);
  for I := 0 to Count - 1 do
    Result[I] := ChunkSize;
end;

function Utf8Len(const Text: string): Integer;
begin
  Result := TEncoding.UTF8.GetByteCount(Text);
end;

{ TAcpByteStreamTransport }

constructor TAcpByteStreamTransport.Create;
begin
  inherited Create;
  FLock := TCriticalSection.Create;
  FDataEvent := TEvent.Create(nil, True, False, '');
  FState := atsDisconnected;
  FChunks := TQueue<TBytes>.Create;
  FReadBuffer := nil;
  FReadBufferPos := 0;
  FMaxMessageSize := DEFAULT_MAX_MESSAGE;
  FWrittenLines := TList<UTF8String>.Create;
  FWrittenTicks := TList<UInt64>.Create;
end;

destructor TAcpByteStreamTransport.Destroy;
begin
  FOnLineSent := nil;
  FWrittenTicks.Free;
  FWrittenLines.Free;
  FChunks.Free;
  FDataEvent.Free;
  FLock.Free;
  inherited;
end;

procedure TAcpByteStreamTransport.Start;
begin
  FLock.Enter;
  try
    { TAcpStdioTransport.Start raises once Close has zeroed its handles. }
    if FClosed then
      raise EAcpTransportError.Create('Transport closed');
    { An error injected before Start is kept (the agent is already gone). }
    if FState = atsDisconnected then
      FState := atsConnected;
    FDataEvent.SetEvent;
  finally
    FLock.Leave;
  end;
end;

{ Framing. Faithful copy of TAcpStdioTransport.ExtractLine
  (ACP/Acp.StdioTransport.pas, lines 170-236 at commit f634568). The
  production method is private, so it cannot be called from here; keep this
  copy in sync with it (or replace both with one shared implementation when
  the unified framing change from BUG-32 is approved). Rules:
    - a line ends at LF ($0A);
    - a CR directly before that LF is dropped (the i > LineStart test is
      copied as is);
    - a lone CR elsewhere is kept;
    - an empty line is returned as '' (the peer skips it);
    - bytes are decoded with TEncoding.UTF8 (invalid sequences are replaced)
      and re-encoded to UTF8String. }
function TAcpByteStreamTransport.ExtractLine(out Line: UTF8String): Boolean;
var
  i, LineStart, LineEnd: Integer;
  LFPos: Integer;
  FoundCRLF: Boolean;
  Line2: TBytes;
begin
  Result := False;
  Line := '';

  if Length(FReadBuffer) = 0 then Exit;

  LineStart := FReadBufferPos;
  if LineStart >= Length(FReadBuffer) then Exit;

  LFPos := -1;
  FoundCRLF := False;
  for i := LineStart to Length(FReadBuffer) - 1 do
  begin
    if FReadBuffer[i] = $0A then { LF }
    begin
      LFPos := i;
      if (i > LineStart) and (FReadBuffer[i - 1] = $0D) then
        FoundCRLF := True;
      Break;
    end;
  end;

  if LFPos < 0 then
    Exit; { No complete line yet }

  if FoundCRLF then
    LineEnd := LFPos - 1
  else
    LineEnd := LFPos;

  SetLength(Line2, LineEnd - LineStart);
  if Length(Line2) > 0 then
    Move(FReadBuffer[LineStart], Line2[0], Length(Line2));

  Line := UTF8String(TEncoding.UTF8.GetString(Line2));

  FReadBufferPos := LFPos + 1;

  if FReadBufferPos > Length(FReadBuffer) div 2 then
  begin
    if FReadBufferPos < Length(FReadBuffer) then
    begin
      Move(FReadBuffer[FReadBufferPos], FReadBuffer[0],
        Length(FReadBuffer) - FReadBufferPos);
      SetLength(FReadBuffer, Length(FReadBuffer) - FReadBufferPos);
    end
    else
      SetLength(FReadBuffer, 0);
    FReadBufferPos := 0;
  end;

  Result := True;
end;

{ Append one "pipe read" to the read buffer. Faithful copy of the append and
  size-limit part of TAcpStdioTransport.ReadLine (Acp.StdioTransport.pas,
  lines 279-307 at commit f634568): the buffer is compacted, the chunk is
  appended, and when the unconsumed buffer exceeds MaxMessageSize an
  EAcpTransportError is raised WITHOUT changing the state (as production
  does). }
procedure TAcpByteStreamTransport.AppendChunk(const Data: TBytes);
var
  CurrentLen: Integer;
  Combined: TBytes;
begin
  CurrentLen := Length(FReadBuffer);
  if FReadBufferPos < CurrentLen then
  begin
    Move(FReadBuffer[FReadBufferPos], FReadBuffer[0], CurrentLen - FReadBufferPos);
    SetLength(FReadBuffer, CurrentLen - FReadBufferPos);
  end
  else
    SetLength(FReadBuffer, 0);
  FReadBufferPos := 0;

  SetLength(Combined, Length(FReadBuffer) + Length(Data));
  if Length(FReadBuffer) > 0 then
    Move(FReadBuffer[0], Combined[0], Length(FReadBuffer));
  if Length(Data) > 0 then
    Move(Data[0], Combined[Length(FReadBuffer)], Length(Data));
  FReadBuffer := Combined;

  if Cardinal(Length(FReadBuffer)) > FMaxMessageSize then
    raise EAcpTransportError.Create('Message exceeds maximum size');
end;

function TAcpByteStreamTransport.ReadLine(out ALine: UTF8String;
  TimeoutMs: Cardinal): Boolean;
var
  StartTick, Elapsed: UInt64;
  WaitMs: Cardinal;
  Chunk: TBytes;
begin
  Result := False;
  ALine := '';
  StartTick := GetTickCount64;

  while True do
  begin
    FLock.Enter;
    try
      { Same contract as production: nothing is returned once the state is
        not atsConnected, even if complete lines are still buffered. }
      if FState <> atsConnected then
        Exit;

      if ExtractLine(ALine) then
      begin
        Result := True;
        Exit;
      end;

      if FChunks.Count > 0 then
      begin
        Chunk := FChunks.Dequeue;
        AppendChunk(Chunk);
        Continue;
      end;

      { Nothing to do: arm the event while still holding the lock, so a
        producer that enqueues after we unlock will set it again. }
      FDataEvent.ResetEvent;
    finally
      FLock.Leave;
    end;

    { TimeoutMs = 0 means "no timeout", as in TAcpStdioTransport.ReadLine. }
    if TimeoutMs = 0 then
      WaitMs := INFINITE
    else
    begin
      Elapsed := GetTickCount64 - StartTick;
      if Elapsed >= TimeoutMs then
        Exit;
      WaitMs := Cardinal(UInt64(TimeoutMs) - Elapsed);
    end;
    FDataEvent.WaitFor(WaitMs);
  end;
end;

procedure TAcpByteStreamTransport.SendLine(const ALine: UTF8String);
var
  Logical: UTF8String;
  Callback: TAcpLineSentProc;
begin
  FLock.Enter;
  try
    if FState <> atsConnected then
      raise EAcpTransportError.Create('Transport not connected');
    { Production appends a LF when missing; record the logical line. }
    Logical := ALine;
    if (Length(Logical) > 0) and (Logical[Length(Logical)] = #$0A) then
      SetLength(Logical, Length(Logical) - 1);
    FWrittenLines.Add(Logical);
    FWrittenTicks.Add(GetTickCount64);
    Callback := FOnLineSent;
  finally
    FLock.Leave;
  end;

  if Assigned(Callback) then
  begin
    try
      Callback(Logical);
    except
      on E: Exception do
      begin
        FLock.Enter;
        try
          if FCallbackFailure = '' then
            FCallbackFailure := E.ClassName + ': ' + E.Message;
        finally
          FLock.Leave;
        end;
      end;
    end;
  end;
end;

procedure TAcpByteStreamTransport.Close;
begin
  FLock.Enter;
  try
    { TAcpStdioTransport.Close also sets atsError (not atsDisconnected). }
    FClosed := True;
    FState := atsError;
    FDataEvent.SetEvent;
  finally
    FLock.Leave;
  end;
end;

function TAcpByteStreamTransport.GetState: TAcpTransportState;
begin
  FLock.Enter;
  try
    Result := FState;
  finally
    FLock.Leave;
  end;
end;

function TAcpByteStreamTransport.IsConnected: Boolean;
begin
  Result := GetState = atsConnected;
end;

procedure TAcpByteStreamTransport.InjectBytes(const Bytes: TBytes;
  const SplitPlan: TArray<Integer>);
var
  Offset, Size, I: Integer;
begin
  FLock.Enter;
  try
    Offset := 0;
    for I := 0 to High(SplitPlan) do
    begin
      if Offset >= Length(Bytes) then
        Break;
      Size := SplitPlan[I];
      if Size <= 0 then
        Continue;
      if Size > Length(Bytes) - Offset then
        Size := Length(Bytes) - Offset;
      FChunks.Enqueue(Copy(Bytes, Offset, Size));
      Inc(Offset, Size);
    end;
    if Offset < Length(Bytes) then
      FChunks.Enqueue(Copy(Bytes, Offset, Length(Bytes) - Offset));
    FDataEvent.SetEvent;
  finally
    FLock.Leave;
  end;
end;

procedure TAcpByteStreamTransport.InjectUtf8(const Text: string;
  const SplitPlan: TArray<Integer>);
begin
  InjectBytes(TEncoding.UTF8.GetBytes(Text), SplitPlan);
end;

procedure TAcpByteStreamTransport.InjectLine(const ALine: UTF8String);
var
  Bytes: TBytes;
begin
  SetLength(Bytes, Length(ALine) + 1);
  if Length(ALine) > 0 then
    Move(ALine[1], Bytes[0], Length(ALine));
  Bytes[Length(ALine)] := $0A;
  InjectBytes(Bytes, nil);
end;

procedure TAcpByteStreamTransport.InjectError(const Reason: string);
begin
  FLock.Enter;
  try
    FErrorReason := Reason;
    FState := atsError;
    FDataEvent.SetEvent;
  finally
    FLock.Leave;
  end;
end;

function TAcpByteStreamTransport.ErrorReason: string;
begin
  FLock.Enter;
  try
    Result := FErrorReason;
  finally
    FLock.Leave;
  end;
end;

function TAcpByteStreamTransport.WrittenCount: Integer;
begin
  FLock.Enter;
  try
    Result := FWrittenLines.Count;
  finally
    FLock.Leave;
  end;
end;

function TAcpByteStreamTransport.WrittenLine(Index: Integer): UTF8String;
begin
  FLock.Enter;
  try
    Result := FWrittenLines[Index];
  finally
    FLock.Leave;
  end;
end;

function TAcpByteStreamTransport.WrittenLines: TArray<UTF8String>;
begin
  FLock.Enter;
  try
    Result := FWrittenLines.ToArray;
  finally
    FLock.Leave;
  end;
end;

function TAcpByteStreamTransport.WrittenTick(Index: Integer): UInt64;
begin
  FLock.Enter;
  try
    Result := FWrittenTicks[Index];
  finally
    FLock.Leave;
  end;
end;

procedure TAcpByteStreamTransport.SetOnLineSent(const Proc: TAcpLineSentProc);
begin
  FLock.Enter;
  try
    FOnLineSent := Proc;
  finally
    FLock.Leave;
  end;
end;

function TAcpByteStreamTransport.CallbackFailure: string;
begin
  FLock.Enter;
  try
    Result := FCallbackFailure;
  finally
    FLock.Leave;
  end;
end;

function TAcpByteStreamTransport.GetMaxMessageSize: Cardinal;
begin
  FLock.Enter;
  try
    Result := FMaxMessageSize;
  finally
    FLock.Leave;
  end;
end;

procedure TAcpByteStreamTransport.SetMaxMessageSize(Value: Cardinal);
begin
  FLock.Enter;
  try
    FMaxMessageSize := Value;
  finally
    FLock.Leave;
  end;
end;

end.
