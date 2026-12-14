unit Acp.NDJsonBuffer;

interface

uses
  System.SysUtils, System.Classes;

type
  TNDJsonBuffer = class
  private
    FBuffer: TBytes;
    FPos: Integer;
    FMaxMessageSize: Cardinal;
    procedure Compact;
  public
    constructor Create(MaxMessageSize: Cardinal = 10 * 1024 * 1024);
    procedure Append(const Data: TBytes);
    function TryExtract(out Line: string): Boolean;
    function GetBufferLength: Integer;
    procedure Reset;
    property MaxMessageSize: Cardinal read FMaxMessageSize write FMaxMessageSize;
  end;

implementation

constructor TNDJsonBuffer.Create(MaxMessageSize: Cardinal);
begin
  inherited Create;
  FMaxMessageSize := MaxMessageSize;
  SetLength(FBuffer, 0);
  FPos := 0;
end;

procedure TNDJsonBuffer.Append(const Data: TBytes);
var
  OldLen: Integer;
begin
  if Length(Data) = 0 then Exit;

  OldLen := Length(FBuffer);
  { If we have unconsumed data at the beginning, compact first }
  if FPos > 0 then
  begin
    if FPos < OldLen then
    begin
      Move(FBuffer[FPos], FBuffer[0], OldLen - FPos);
      SetLength(FBuffer, OldLen - FPos);
    end
    else
    begin
      SetLength(FBuffer, 0);
    end;
    FPos := 0;
    OldLen := Length(FBuffer);
  end;

  SetLength(FBuffer, OldLen + Length(Data));
  Move(Data[0], FBuffer[OldLen], Length(Data));

  if Cardinal(Length(FBuffer)) > FMaxMessageSize then
    raise Exception.CreateFmt('ND-JSON buffer exceeds max size: %d bytes', [Length(FBuffer)]);
end;

procedure TNDJsonBuffer.Compact;
begin
  if FPos > 0 then
  begin
    if FPos < Length(FBuffer) then
    begin
      Move(FBuffer[FPos], FBuffer[0], Length(FBuffer) - FPos);
      SetLength(FBuffer, Length(FBuffer) - FPos);
    end
    else
      SetLength(FBuffer, 0);
    FPos := 0;
  end;
end;

function TNDJsonBuffer.TryExtract(out Line: string): Boolean;
var
  i, LineEnd: Integer;
  LFPos: Integer;
  FoundCRLF: Boolean;
  RawBytes: TBytes;
begin
  Result := False;
  Line := '';

  if Length(FBuffer) = 0 then Exit;
  if FPos >= Length(FBuffer) then Exit;

  LFPos := -1;
  FoundCRLF := False;
  for i := FPos to Length(FBuffer) - 1 do
  begin
    if FBuffer[i] = $0A then { LF }
    begin
      LFPos := i;
      if (i > FPos) and (FBuffer[i - 1] = $0D) then
        FoundCRLF := True;
      Break;
    end;
  end;

  if LFPos < 0 then Exit;

  if FoundCRLF then
    LineEnd := LFPos - 1
  else
    LineEnd := LFPos;

  SetLength(RawBytes, LineEnd - FPos);
  if Length(RawBytes) > 0 then
    Move(FBuffer[FPos], RawBytes[0], Length(RawBytes));

  Line := TEncoding.UTF8.GetString(RawBytes);

  FPos := LFPos + 1;

  if FPos > Length(FBuffer) div 2 then
    Compact;

  Result := True;
end;

function TNDJsonBuffer.GetBufferLength: Integer;
begin
  Result := Length(FBuffer) - FPos;
end;

procedure TNDJsonBuffer.Reset;
begin
  SetLength(FBuffer, 0);
  FPos := 0;
end;

end.
