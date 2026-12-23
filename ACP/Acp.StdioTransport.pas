unit Acp.StdioTransport;

interface

uses
  System.SysUtils, System.Classes, System.SyncObjs, Winapi.Windows, Acp.Transport,
  Acp.Logging, Acp.Errors;

type
  TAcpStdioTransport = class(TInterfacedObject, IAcpTransport)
  private
    FLogger: IAcpLogger;
    FState: TAcpTransportState;
    FStdoutRead: THandle;
    FStdinWrite: THandle;
    FProcessHandle: THandle;   { optional: child process handle for exit detection }
    FReadBuffer: TBytes;
    FReadBufferPos: Integer;
    FReadLock: TCriticalSection;
    FWriteLock: TCriticalSection;
    FMaxMessageSize: Cardinal;
    FOwnsHandles: Boolean;
    procedure SetState(Value: TAcpTransportState);
    function ReadFromPipe(out Data: TBytes): Boolean;
    function ExtractLine(out Line: UTF8String): Boolean;
    function IsProcessAlive: Boolean;
  public
    constructor Create(
      StdoutRead: THandle;
      StdinWrite: THandle;
      Logger: IAcpLogger = nil;
      ProcessHandle: THandle = 0;
      OwnsHandles: Boolean = True);
    destructor Destroy; override;
    procedure Start;
    procedure SendLine(const ALine: UTF8String);
    function ReadLine(out ALine: UTF8String; TimeoutMs: Cardinal): Boolean;
    procedure Close;
    function GetState: TAcpTransportState;
    function IsConnected: Boolean;
    property MaxMessageSize: Cardinal read FMaxMessageSize write FMaxMessageSize;
  end;

implementation

const
  DEFAULT_BUFFER_SIZE = 64 * 1024;
  DEFAULT_MAX_MESSAGE = 10 * 1024 * 1024; { 10MB }
  { How long Close keeps cancelling a write that has not returned. }
  WRITE_CANCEL_TIMEOUT_MS = 5000;

{ TAcpStdioTransport }

constructor TAcpStdioTransport.Create(
  StdoutRead: THandle;
  StdinWrite: THandle;
  Logger: IAcpLogger;
  ProcessHandle: THandle;
  OwnsHandles: Boolean);
begin
  inherited Create;
  FLogger := Logger;
  FStdoutRead := StdoutRead;
  FStdinWrite := StdinWrite;
  FProcessHandle := ProcessHandle;
  FOwnsHandles := OwnsHandles;
  FState := atsDisconnected;
  FReadBuffer := nil;
  SetLength(FReadBuffer, 0);
  FReadBufferPos := 0;
  FReadLock := TCriticalSection.Create;
  FWriteLock := TCriticalSection.Create;
  FMaxMessageSize := DEFAULT_MAX_MESSAGE;
end;

destructor TAcpStdioTransport.Destroy;
begin
  Close;
  FReadLock.Free;
  FWriteLock.Free;
  SetLength(FReadBuffer, 0);
  inherited;
end;

procedure TAcpStdioTransport.SetState(Value: TAcpTransportState);
begin
  if FState <> Value then
  begin
    FState := Value;
    if Assigned(FLogger) then
      FLogger.Log(llDebug, 'Transport state: ' + IntToStr(Ord(Value)));
  end;
end;

function TAcpStdioTransport.IsProcessAlive: Boolean;
var
  ExitCode: DWORD;
begin
  if FProcessHandle = 0 then
    Exit(True); { No process handle - assume alive }
  if GetExitCodeProcess(FProcessHandle, ExitCode) then
    Result := (ExitCode = STILL_ACTIVE)
  else
    Result := False;
end;

procedure TAcpStdioTransport.Start;
begin
  if (FStdoutRead = 0) or (FStdinWrite = 0) then
    raise EAcpTransportError.Create('Invalid pipe handles');
  SetState(atsConnected);
  if Assigned(FLogger) then
    FLogger.Log(llInfo, 'Transport started');
end;

function TAcpStdioTransport.ReadFromPipe(out Data: TBytes): Boolean;
var
  BytesAvail: DWORD;
  BytesRead: DWORD;
  Buf: array[0..DEFAULT_BUFFER_SIZE - 1] of Byte;
  OK: BOOL;
begin
  Result := False;
  SetLength(Data, 0);

  if FStdoutRead = 0 then Exit;

  { Check if data is available }
  if not PeekNamedPipe(FStdoutRead, nil, 0, nil, @BytesAvail, nil) then
  begin
    { Pipe broken - agent has closed stdout or process exited }
    if Assigned(FLogger) then
      FLogger.Log(llDebug, 'PeekNamedPipe failed: ' + IntToStr(GetLastError) +
        ' - ' + SysErrorMessage(GetLastError));
    SetState(atsError);
    Exit;
  end;

  if BytesAvail = 0 then
  begin
    { No data available. Check if child process has exited. }
    if not IsProcessAlive then
    begin
      if Assigned(FLogger) then
        FLogger.Log(llInfo, 'Child process exited, marking transport as error');
      SetState(atsError);
      Exit;
    end;
    { No data available, but pipe is still open and process alive }
    Result := True;
    Exit;
  end;

  { Read available data }
  if BytesAvail > DEFAULT_BUFFER_SIZE then
    BytesAvail := DEFAULT_BUFFER_SIZE;

  OK := ReadFile(FStdoutRead, Buf[0], BytesAvail, BytesRead, nil);
  if (not OK) or (BytesRead = 0) then
  begin
    if Assigned(FLogger) then
      FLogger.Log(llDebug, 'ReadFile returned 0/failed');
    SetState(atsError);
    Exit;
  end;

  SetLength(Data, BytesRead);
  Move(Buf[0], Data[0], BytesRead);
  Result := True;
end;

function TAcpStdioTransport.ExtractLine(out Line: UTF8String): Boolean;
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
  begin
    { No complete line yet }
    Exit;
  end;

  { Extract the line (without the LF or CRLF) }
  if FoundCRLF then
    LineEnd := LFPos - 1
  else
    LineEnd := LFPos;

  SetLength(Line2, LineEnd - LineStart);
  if Length(Line2) > 0 then
    Move(FReadBuffer[LineStart], Line2[0], Length(Line2));

  Line := UTF8String(TEncoding.UTF8.GetString(Line2));

  { Advance past the LF (or CRLF) }
  FReadBufferPos := LFPos + 1;

  { Compact buffer if we've consumed more than half }
  if FReadBufferPos > Length(FReadBuffer) div 2 then
  begin
    if FReadBufferPos < Length(FReadBuffer) then
    begin
      Move(FReadBuffer[FReadBufferPos], FReadBuffer[0],
        Length(FReadBuffer) - FReadBufferPos);
      SetLength(FReadBuffer, Length(FReadBuffer) - FReadBufferPos);
    end
    else
    begin
      SetLength(FReadBuffer, 0);
    end;
    FReadBufferPos := 0;
  end;

  Result := True;
end;

function TAcpStdioTransport.ReadLine(out ALine: UTF8String; TimeoutMs: Cardinal): Boolean;
var
  Data: TBytes;
  StartTime: Cardinal;
  CurrentLen: Integer;
  Combined: TBytes;
begin
  Result := False;
  ALine := '';

  FReadLock.Enter;
  try
    if FState <> atsConnected then Exit;

    StartTime := GetTickCount;

    { First, try to extract a complete line from existing buffer }
    if ExtractLine(ALine) then
    begin
      Result := True;
      Exit;
    end;

    { Need to read more data }
    while True do
    begin
      { Check timeout }
      if (TimeoutMs > 0) and (GetTickCount - StartTime > TimeoutMs) then
        Exit;

      { Read from pipe }
      if not ReadFromPipe(Data) then
        Exit;  { atsError set by ReadFromPipe }

      if Length(Data) = 0 then
      begin
        { No data available - wait a bit and retry }
        Sleep(10);
        Continue;
      end;

      { Append data to buffer }
      CurrentLen := Length(FReadBuffer);
      if FReadBufferPos < CurrentLen then
      begin
        { Compact first }
        Move(FReadBuffer[FReadBufferPos], FReadBuffer[0], CurrentLen - FReadBufferPos);
        SetLength(FReadBuffer, CurrentLen - FReadBufferPos);
      end
      else
      begin
        SetLength(FReadBuffer, 0);
      end;
      FReadBufferPos := 0;

      SetLength(Combined, Length(FReadBuffer) + Length(Data));
      if Length(FReadBuffer) > 0 then
        Move(FReadBuffer[0], Combined[0], Length(FReadBuffer));
      if Length(Data) > 0 then
        Move(Data[0], Combined[Length(FReadBuffer)], Length(Data));

      FReadBuffer := Combined;

      { Check for message size limit }
      if Cardinal(Length(FReadBuffer)) > FMaxMessageSize then
      begin
        if Assigned(FLogger) then
          FLogger.Log(llError, 'Message exceeds max size: ' + IntToStr(Length(FReadBuffer)));
        raise EAcpTransportError.Create('Message exceeds maximum size');
      end;

      { Try to extract a line }
      if ExtractLine(ALine) then
      begin
        Result := True;
        Exit;
      end;

      { No complete line yet, continue reading }
    end;
  finally
    FReadLock.Leave;
  end;
end;

procedure TAcpStdioTransport.SendLine(const ALine: UTF8String);
var
  Written: DWORD;
  DataToSend: UTF8String;
begin
  FWriteLock.Enter;
  try
    if FState <> atsConnected then
      raise EAcpTransportError.Create('Transport not connected');

    if FStdinWrite = 0 then
      raise EAcpTransportError.Create('Invalid stdin handle');

    { Ensure line ends with LF }
    DataToSend := ALine;
    if (Length(DataToSend) = 0) or (DataToSend[Length(DataToSend)] <> #$0A) then
      DataToSend := DataToSend + #$0A;

    if not WriteFile(FStdinWrite, DataToSend[1], Length(DataToSend), Written, nil) then
    begin
      SetState(atsError);
      raise EAcpTransportError.Create('WriteFile failed: ' +
        IntToStr(GetLastError) + ' - ' + SysErrorMessage(GetLastError));
    end;

    if Assigned(FLogger) then
      FLogger.Log(llDebug, 'SEND ' + IntToStr(Written) + ' bytes');
  finally
    FWriteLock.Leave;
  end;
end;

procedure TAcpStdioTransport.Close;
var
  LocalStdin: THandle;
  LocalStdout: THandle;
  Deadline: UInt64;
  Idle: Boolean;
begin
  { Set state first so reader/writer threads can detect it }
  SetState(atsError);

  { Atomically swap handles to 0 without holding locks.
    Reader/writer threads may be holding FReadLock/FWriteLock in their loops. }
  LocalStdin := THandle(InterlockedExchangePointer(Pointer(FStdinWrite), nil));
  LocalStdout := THandle(InterlockedExchangePointer(Pointer(FStdoutRead), nil));

  if FOwnsHandles then
  begin
    if LocalStdin <> 0 then
    begin
      { The pipe is synchronous: while a WriteFile is blocked because the child
        does not read, CloseHandle blocks too. So cancel the write until the
        writer has left SendLine, and only then close. No new write can start:
        the state is already atsError. }
      Deadline := GetTickCount64 + WRITE_CANCEL_TIMEOUT_MS;
      Idle := FWriteLock.TryEnter;
      while (not Idle) and (GetTickCount64 < Deadline) do
      begin
        CancelIoEx(LocalStdin, nil);
        Sleep(1);
        Idle := FWriteLock.TryEnter;
      end;
      if Idle then
      try
        CloseHandle(LocalStdin);
      finally
        FWriteLock.Leave;
      end
      else
      begin
        { Better a handle left open than a Close that never returns; the
          destructor tries again. }
        InterlockedExchangePointer(Pointer(FStdinWrite), Pointer(LocalStdin));
        if Assigned(FLogger) then
          FLogger.Log(llError, 'Transport close: the pending write could not be ' +
            'cancelled, stdin left open');
      end;
    end;
    { The reader only reads what PeekNamedPipe reported, so it does not block. }
    if LocalStdout <> 0 then
      CloseHandle(LocalStdout);
  end;

  if Assigned(FLogger) then
    FLogger.Log(llInfo, 'Transport closed');
end;

function TAcpStdioTransport.GetState: TAcpTransportState;
begin
  Result := FState;
end;

function TAcpStdioTransport.IsConnected: Boolean;
begin
  Result := (FState = atsConnected) and (FStdoutRead <> 0) and (FStdinWrite <> 0);
end;

end.
