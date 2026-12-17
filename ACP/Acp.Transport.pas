unit Acp.Transport;

interface

uses
  System.SysUtils, System.Classes;

type
  TAcpTransportState = (
    atsDisconnected,
    atsConnected,
    atsError
  );

  IAcpTransport = interface
    ['{7C3B8A50-1D4E-4F2A-9B6C-8E7D3A1F5B20}']
    procedure Start;
    procedure SendLine(const ALine: UTF8String);
    function ReadLine(out ALine: UTF8String; TimeoutMs: Cardinal): Boolean;
    procedure Close;
    function GetState: TAcpTransportState;
    function IsConnected: Boolean;
  end;

  { Optional transport factory for TAcpAgentConfig.TransportFactory. When set,
    TAcpAgent uses the returned transport instead of spawning a child process.
    Intended for tests (in-process transport doubles). }
  TAcpTransportFactory = reference to function: IAcpTransport;

implementation

end.
