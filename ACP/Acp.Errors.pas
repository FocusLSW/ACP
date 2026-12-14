unit Acp.Errors;

interface

uses
  System.SysUtils, System.JSON;

type
  EAcpError = class(Exception)
  private
    FCode: Integer;
    FRawJson: string;
  public
    constructor Create(const Msg: string; Code: Integer = -1; const RawJson: string = ''); reintroduce;
    property Code: Integer read FCode;
    property RawJson: string read FRawJson;
  end;

  EAcpTransportError = class(EAcpError);
  EAcpProtocolError = class(EAcpError);
  EAcpJsonRpcError = class(EAcpError)
  private
    FData: TJSONValue;
  public
    constructor Create(const Msg: string; Code: Integer; const Data: TJSONValue); reintroduce;
    destructor Destroy; override;
    property Data: TJSONValue read FData;
  end;
  EAcpTimeoutError = class(EAcpError);
  EAcpInitializationError = class(EAcpError);
  EAcpSessionError = class(EAcpError);
  EAcpPermissionError = class(EAcpError);
  EAcpProcessError = class(EAcpError);
  EAcpDisconnectedError = class(EAcpError);
  EAcpNotSupportedError = class(EAcpError);

const
  JSONRPC_PARSE_ERROR      = -32700;
  JSONRPC_INVALID_REQUEST  = -32600;
  JSONRPC_METHOD_NOT_FOUND = -32601;
  JSONRPC_INVALID_PARAMS   = -32602;
  JSONRPC_INTERNAL_ERROR   = -32603;
  JSONRPC_REQUEST_CANCELLED = -32800;
  ACP_AUTH_REQUIRED        = -32001;

implementation

{ EAcpError }

constructor EAcpError.Create(const Msg: string; Code: Integer; const RawJson: string);
begin
  inherited Create(Msg);
  FCode := Code;
  FRawJson := RawJson;
end;

{ EAcpJsonRpcError }

constructor EAcpJsonRpcError.Create(const Msg: string; Code: Integer; const Data: TJSONValue);
begin
  inherited Create(Msg, Code, '');
  FData := Data;
end;

destructor EAcpJsonRpcError.Destroy;
begin
  FData.Free;
  inherited;
end;

end.
