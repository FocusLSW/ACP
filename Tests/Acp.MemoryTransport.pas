unit Acp.MemoryTransport;

interface

uses
  System.SysUtils, System.Classes, System.SyncObjs, System.Generics.Collections,
  Acp.Transport, Acp.Logging;

type
  TAcpMemoryTransport = class(TInterfacedObject, IAcpTransport)
  private
    FState: TAcpTransportState;
    FWriteLog: TList<UTF8String>;
    FReadQueue: TQueue<UTF8String>;
    FLock: TCriticalSection;
    FReadEvent: TEvent;
    FMaxMessageSize: Cardinal;
    FPartialMode: Boolean;
    FPartialChunkSize: Integer;
  public
    constructor Create;
    destructor Destroy; override;
    procedure Start;
    procedure SendLine(const ALine: UTF8String);
    function ReadLine(out ALine: UTF8String; TimeoutMs: Cardinal): Boolean;
    procedure Close;
    function GetState: TAcpTransportState;
    function IsConnected: Boolean;

    { Test helpers }
    procedure EnqueueResponse(const Line: string);
    procedure EnqueueResponseBytes(const Bytes: TBytes);
    procedure EnqueueRawBytes(const Bytes: TBytes);
    procedure SetPartialMode(ChunkSize: Integer);
    function GetWrittenLines: TArray<UTF8String>;
    procedure ClearWritten;
  end;

implementation

constructor TAcpMemoryTransport.Create;
begin
  inherited;
  FState := atsDisconnected;
  FWriteLog := TList<UTF8String>.Create;
  FReadQueue := TQueue<UTF8String>.Create;
  FLock := TCriticalSection.Create;
  FReadEvent := TEvent.Create(nil, True, False, '');
  FMaxMessageSize := 10 * 1024 * 1024;
  FPartialMode := False;
  FPartialChunkSize := 1;
end;

destructor TAcpMemoryTransport.Destroy;
begin
  FReadEvent.Free;
  FLock.Free;
  FReadQueue.Free;
  FWriteLog.Free;
  inherited;
end;

procedure TAcpMemoryTransport.Start;
begin
  FState := atsConnected;
end;

procedure TAcpMemoryTransport.SendLine(const ALine: UTF8String);
begin
  FLock.Enter;
  try
    FWriteLog.Add(ALine);
  finally
    FLock.Leave;
  end;
end;

function TAcpMemoryTransport.ReadLine(out ALine: UTF8String; TimeoutMs: Cardinal): Boolean;
var
  WaitResult: TWaitResult;
begin
  Result := False;
  ALine := '';

  while FState = atsConnected do
  begin
    FLock.Enter;
    try
      if FReadQueue.Count > 0 then
      begin
        ALine := FReadQueue.Dequeue;
        Result := True;
        Exit;
      end;
      FReadEvent.ResetEvent;
    finally
      FLock.Leave;
    end;

    WaitResult := FReadEvent.WaitFor(10);
    if WaitResult = wrSignaled then
      Continue;
    if WaitResult = wrTimeout then
    begin
      if TimeoutMs = INFINITE then Continue;
      Exit(False);
    end;
  end;
end;

procedure TAcpMemoryTransport.Close;
begin
  FState := atsDisconnected;
  FReadEvent.SetEvent;
end;

function TAcpMemoryTransport.GetState: TAcpTransportState;
begin
  Result := FState;
end;

function TAcpMemoryTransport.IsConnected: Boolean;
begin
  Result := FState = atsConnected;
end;

procedure TAcpMemoryTransport.EnqueueResponse(const Line: string);
begin
  FLock.Enter;
  try
    FReadQueue.Enqueue(UTF8String(Line));
    FReadEvent.SetEvent;
  finally
    FLock.Leave;
  end;
end;

procedure TAcpMemoryTransport.EnqueueResponseBytes(const Bytes: TBytes);
var
  FullLine: UTF8String;
begin
  FullLine := UTF8String(TEncoding.UTF8.GetString(Bytes));
  FLock.Enter;
  try
    FReadQueue.Enqueue(FullLine);
    FReadEvent.SetEvent;
  finally
    FLock.Leave;
  end;
end;

procedure TAcpMemoryTransport.EnqueueRawBytes(const Bytes: TBytes);
var
  FullLine: UTF8String;
  i, Start: Integer;
  Chunk: TBytes;
begin
  if FPartialMode and (FPartialChunkSize > 0) then
  begin
    { Split into small chunks }
    Start := 0;
    while Start < Length(Bytes) do
    begin
      var ChunkLen := FPartialChunkSize;
      if Start + ChunkLen > Length(Bytes) then
        ChunkLen := Length(Bytes) - Start;
      SetLength(Chunk, ChunkLen);
      Move(Bytes[Start], Chunk[0], ChunkLen);

      FLock.Enter;
      try
        FReadQueue.Enqueue(UTF8String(TEncoding.UTF8.GetString(Chunk)));
        FReadEvent.SetEvent;
      finally
        FLock.Leave;
      end;
      Start := Start + ChunkLen;
    end;
  end
  else
  begin
    FullLine := UTF8String(TEncoding.UTF8.GetString(Bytes));
    FLock.Enter;
    try
      FReadQueue.Enqueue(FullLine);
      FReadEvent.SetEvent;
    finally
      FLock.Leave;
    end;
  end;
end;

procedure TAcpMemoryTransport.SetPartialMode(ChunkSize: Integer);
begin
  FPartialMode := True;
  FPartialChunkSize := ChunkSize;
end;

function TAcpMemoryTransport.GetWrittenLines: TArray<UTF8String>;
begin
  FLock.Enter;
  try
    Result := FWriteLog.ToArray;
  finally
    FLock.Leave;
  end;
end;

procedure TAcpMemoryTransport.ClearWritten;
begin
  FLock.Enter;
  try
    FWriteLog.Clear;
  finally
    FLock.Leave;
  end;
end;

end.
