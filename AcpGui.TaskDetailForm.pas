unit AcpGui.TaskDetailForm;

interface

uses
  Winapi.Windows, Winapi.Messages,
  System.SysUtils, System.Classes, System.IOUtils,
  Vcl.Graphics, Vcl.Controls, Vcl.Forms, Vcl.Dialogs, Vcl.StdCtrls,
  Vcl.ComCtrls, Vcl.ExtCtrls,
  SHDocVw,
  AcpGui.QueueCore,
  AcpGui.Markdown;

type
  TFormTaskDetail = class(TForm)
    pnlDetailTop: TPanel;
    lblDetailTitle: TLabel;
    pgDetail: TPageControl;
    tabBrief: TTabSheet;
    tabReport: TTabSheet;
    pnlDetailBottom: TPanel;
    btnDetailClose: TButton;
    procedure btnDetailCloseClick(Sender: TObject);
    procedure FormCreate(Sender: TObject);
  private
    wbDetailBrief: TWebBrowser;
    wbDetailReport: TWebBrowser;
    procedure EnsureDetailBrowsers;
    procedure LoadHtmlToBrowser(WB: TWebBrowser; const Html: string;
      const TmpName: string);
  public
    procedure LoadDetail(const TaskID, Role, StatusStr: string;
      const TaskFile, ReportFile: string);
  end;

var
  FormTaskDetail: TFormTaskDetail;

implementation

{$R *.dfm}

procedure TFormTaskDetail.btnDetailCloseClick(Sender: TObject);
begin
  Close;
end;

procedure TFormTaskDetail.FormCreate(Sender: TObject);
begin
  { This form is shown via ShowModal from MainForm.lvQueueDblClick. When
    Position is poScreenCenter, TCustomForm.CMShowingChanged fires the
    screen-center repositioning code (SetBounds + SetWindowToMonitor with
    absolute screen coords) the first time the form becomes visible. If
    the host app (PTest26) has its own positioning or monitor context,
    the computed coords can be wrong, placing the modal dialog off-screen
    while it still holds modal activation — freezing all input to the
    entire app until the user alt-tabs to find and dismiss the invisible
    dialog. Position = poDesigned prevents this, exactly as the already
    proven fix in AcpGui.MainForm does. }
  Position := poDesigned;

  { TWebBrowser is an ActiveX/OLE control; created lazily by
    EnsureDetailBrowsers when LoadDetail is first called (after the form
    is fully constructed but before ShowModal), not eagerly here in
    FormCreate. Eager OLE in-place activation during the form's own
    creation can race with the form's window-handle initialization and
    the host app's message routing, matching the same rationale as
    MainForm's lazy EnsureQueuePreview pattern. }
end;

procedure TFormTaskDetail.EnsureDetailBrowsers;
begin
  if (wbDetailBrief = nil) or (wbDetailReport = nil) then
  begin
    { Two TWebBrowser OLE/ActiveX controls are created here; first-time
      OLE in-place activation can take 100ms-2s+. Show a wait cursor. }
    Screen.Cursor := crHourglass;
    try
      if wbDetailBrief = nil then
      begin
        wbDetailBrief := TWebBrowser.Create(Self);
        TWinControl(wbDetailBrief).Parent := tabBrief;
        wbDetailBrief.Align := alClient;
      end;
      if wbDetailReport = nil then
      begin
        wbDetailReport := TWebBrowser.Create(Self);
        TWinControl(wbDetailReport).Parent := tabReport;
        wbDetailReport.Align := alClient;
      end;
    finally
      Screen.Cursor := crDefault;
    end;
  end;
end;

procedure TFormTaskDetail.LoadHtmlToBrowser(WB: TWebBrowser;
  const Html: string; const TmpName: string);
var
  TmpFile, Url: string;
  WaitCount: Integer;
  Msg: TMsg;
begin
  TmpFile := TPath.Combine(TPath.GetTempPath, TmpName);
  try
    TFile.WriteAllText(TmpFile, Html, TEncoding.UTF8);
  except
    Exit;
  end;
  Url := 'file:///' + StringReplace(TmpFile, '\', '/', [rfReplaceAll]);
  WB.Navigate(Url);
  { Wait for navigation to complete WITHOUT Application.ProcessMessages
    (which is a reentrancy hazard that can "eat" user input messages).
    Instead, dispatch only COM/OLE and timer messages needed by the IE
    engine, and Sleep to yield. This prevents the modal dialog from
    reentrantly processing menu clicks or other UI input while waiting. }
  WaitCount := 0;
  while (WB.ReadyState <> 4) and (WaitCount < 100) do
  begin
    while PeekMessage(Msg, 0, WM_TIMER, WM_TIMER, PM_REMOVE) do
      DispatchMessage(Msg);
    while PeekMessage(Msg, 0, WM_USER, $7FFF, PM_REMOVE) do
      DispatchMessage(Msg);
    Sleep(10);
    Inc(WaitCount);
  end;
end;

procedure TFormTaskDetail.LoadDetail(const TaskID, Role, StatusStr: string;
  const TaskFile, ReportFile: string);
var
  Content: string;
  Truncated: Boolean;
begin
  EnsureDetailBrowsers;

  lblDetailTitle.Caption :=
    Format('TaskID: %s  |  Role: %s  |  Status: %s', [TaskID, Role, StatusStr]);
  Caption := 'Task Detail - ' + TaskID;

  { Load task brief -> render Markdown to HTML, write temp file, navigate }
  if TaskFile = '' then
    LoadHtmlToBrowser(wbDetailBrief,
      MarkdownToHtml('(no corresponding task brief file, ' +
      'possibly an orphan report from historical data)'),
      'acp_detail_brief.html')
  else
  begin
    Truncated := False;
    Content := LoadTextFileSafe(TaskFile, Truncated, 5242880);
    if Content = '' then
      LoadHtmlToBrowser(wbDetailBrief,
        MarkdownToHtml(Format('(Failed to read task brief file: %s)', [TaskFile])),
        'acp_detail_brief.html')
    else
      LoadHtmlToBrowser(wbDetailBrief, MarkdownToHtml(Content),
        'acp_detail_brief.html');
  end;

  { Load latest report -> render Markdown to HTML, write temp file, navigate }
  if ReportFile = '' then
    LoadHtmlToBrowser(wbDetailReport,
      MarkdownToHtml('(no report yet, task may not have completed)'),
      'acp_detail_report.html')
  else
  begin
    Truncated := False;
    Content := LoadTextFileSafe(ReportFile, Truncated, 5242880);
    if Content = '' then
      LoadHtmlToBrowser(wbDetailReport,
        MarkdownToHtml(Format('(Failed to read report file: %s)', [ReportFile])),
        'acp_detail_report.html')
    else
      LoadHtmlToBrowser(wbDetailReport, MarkdownToHtml(Content),
        'acp_detail_report.html');
  end;
end;

end.
