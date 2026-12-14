program AcpDashboardGUI;

{ AcpDashboardGUI - multi-tab GUI combining three verified ACP visualization
  tools into a single VCL application.

  Tabs:
    1. Session Monitor  - from AcpMonitorDashboard.dpr (MON01, PASS)
    2. Task Queue        - from AcpTaskQueueViz.dpr     (QUEUE01, PASS, rework)
    3. Protocol Sniffer  - from AcpProtocolSniffer.dpr (SNIFF01, PASS)

  Logic is extracted verbatim from the verified CLI tools into three pure
  units: AcpGui.MonitorCore, AcpGui.QueueCore, AcpGui.SnifferCore.

  The three original CLI tools remain untouched and independently compilable. }

uses
  Vcl.Forms,
  System.SysUtils,
  Acp.Types in 'ACP\Acp.Types.pas',
  Acp.Errors in 'ACP\Acp.Errors.pas',
  Acp.JsonUtils in 'ACP\Acp.JsonUtils.pas',
  Acp.Logging in 'ACP\Acp.Logging.pas',
  Acp.Transport in 'ACP\Acp.Transport.pas',
  Acp.StdioTransport in 'ACP\Acp.StdioTransport.pas',
  Acp.Process in 'ACP\Acp.Process.pas',
  Acp.JsonRpc in 'ACP\Acp.JsonRpc.pas',
  Acp.Events in 'ACP\Acp.Events.pas',
  Acp.Protocol in 'ACP\Acp.Protocol.pas',
  Acp.Session in 'ACP\Acp.Session.pas',
  Acp.Permissions in 'ACP\Acp.Permissions.pas',
  Acp.AuditLog in 'ACP\Acp.AuditLog.pas',
  Acp.PathFence in 'ACP\Acp.PathFence.pas',
  AcpGui.MainForm in 'AcpGui.MainForm.pas' {FormMain},
  AcpGui.MonitorCore in 'AcpGui.MonitorCore.pas',
  AcpGui.QueueCore in 'AcpGui.QueueCore.pas',
  AcpGui.SnifferCore in 'AcpGui.SnifferCore.pas',
  AcpGui.Markdown in 'AcpGui.Markdown.pas',
  AcpGui.TaskDetailForm in 'AcpGui.TaskDetailForm.pas' {FormTaskDetail};

{$R *.res}

begin
  Application.Initialize;
  Application.MainFormOnTaskbar := True;
  Application.Title := 'ACP Dashboard';
  Application.CreateForm(TFormMain, FormMain);
  Application.Run;
end.
