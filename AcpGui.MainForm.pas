unit AcpGui.MainForm;

interface

uses
  Winapi.Windows, Winapi.Messages,
  System.SysUtils, System.Variants, System.Classes, System.UITypes,
  System.DateUtils, System.IOUtils,
  System.Generics.Collections, System.Generics.Defaults,
  System.Threading,
  Vcl.Graphics, Vcl.Controls, Vcl.Forms, Vcl.Dialogs, Vcl.StdCtrls,
  Vcl.ComCtrls, Vcl.ExtCtrls, Vcl.FileCtrl,
  SHDocVw,
  Acp.Types,
  AcpGui.MonitorCore,
  AcpGui.QueueCore,
  AcpGui.SnifferCore,
  AcpGui.TaskDetailForm,
  AcpGui.Markdown;

type
  TFormMain = class(TForm)
    pgMain: TPageControl;
    tabMonitor: TTabSheet;
    tabQueue: TTabSheet;
    tabSniffer: TTabSheet;
    pnlMonTop: TPanel;
    lblMonWorkdir: TLabel;
    edtMonWorkdir: TEdit;
    lblMonProcNames: TLabel;
    edtMonProcNames: TEdit;
    lblMonInterval: TLabel;
    edtMonInterval: TEdit;
    lblMonStuckThreshold: TLabel;
    edtMonStuckThreshold: TEdit;
    btnMonRefresh: TButton;
    chkMonAutoRefresh: TCheckBox;
    lvMonitor: TListView;
    tmrMonitor: TTimer;
    splMonitorSplit: TSplitter;
    pnlMonDetail: TPanel;
    memoMonDetail: TMemo;
    pnlQueueTop: TPanel;
    lblQueueWorkdir: TLabel;
    edtQueueWorkdir: TEdit;
    btnQueueBrowse: TButton;
    btnQueueRefresh: TButton;
    chkQueueAutoRefresh: TCheckBox;
    pnlQueueMain: TPanel;
    lvQueue: TListView;
    splQueueSplit: TSplitter;
    pnlQueueRight: TPanel;
    lblQueueSummary: TLabel;
    tmrQueue: TTimer;
    btnMonBrowse: TButton;
    btnSniffBrowse: TButton;
    pnlSniffTop: TPanel;
    lblSniffPrompt: TLabel;
    medtSniffPrompt: TMemo;
    lblSniffWorkdir: TLabel;
    edtSniffWorkdir: TEdit;
    lblSniffTimeout: TLabel;
    edtSniffTimeout: TEdit;
    lblSniffPerm: TLabel;
    cbSniffPerm: TComboBox;
    lblSniffFilter: TLabel;
    edtSniffFilter: TEdit;
    btnSniffSend: TButton;
    lblSniffStatus: TLabel;
    memoSniffLog: TMemo;
    procedure FormCreate(Sender: TObject);
    procedure FormCloseQuery(Sender: TObject; var CanClose: Boolean);
    procedure btnMonRefreshClick(Sender: TObject);
    procedure chkMonAutoRefreshClick(Sender: TObject);
    procedure tmrMonitorTimer(Sender: TObject);
    procedure btnQueueRefreshClick(Sender: TObject);
    procedure chkQueueAutoRefreshClick(Sender: TObject);
    procedure tmrQueueTimer(Sender: TObject);
    procedure btnSniffSendClick(Sender: TObject);
    procedure lvQueueDblClick(Sender: TObject);
    procedure lvQueueColumnClick(Sender: TObject; Column: TListColumn);
    procedure lvQueueSelectItem(Sender: TObject; Item: TListItem;
      Selected: Boolean);
    procedure btnMonBrowseClick(Sender: TObject);
    procedure btnQueueBrowseClick(Sender: TObject);
    procedure btnSniffBrowseClick(Sender: TObject);
    procedure lvMonitorSelectItem(Sender: TObject; Item: TListItem;
      Selected: Boolean);
  private
    FSniffer: TAcpSnifferRunner;
    FQueueTasks: TArray<TTaskInfo>;
    FQueueSortColumn: Integer;
    FQueueSortAscending: Boolean;
    FMonitorRows: TArray<TMonitorRow>;
    FMonitorRefreshing: Boolean;
    FRefreshBusy: Boolean;
    wbQueuePreview: TWebBrowser;
    procedure EnsureQueuePreview;
    procedure RefreshMonitor;
    procedure RefreshQueue;
    procedure SortQueueTasks;
    procedure UpdateQueueColumnCaptions;
    procedure SetPreviewHtml(const Html: string);
    procedure UpdateQueuePreview(Idx: Integer);
    procedure UpdateMonitorPreview(Idx: Integer);
    procedure DoMonitorCaptured(Direction: TAcpMessageDirection;
      const Timestamp: TDateTime; const RawJson: string);
    procedure DoSnifferComplete(FinishKind: TSnifferFinishKind;
      const Message: string);
  public
  end;

var
  FormMain: TFormMain;

implementation

{$R *.dfm}

{ Helpers }

function FmtDateTime(const Dt: TDateTime): string;
begin
  if Dt <= 0 then
    Result := '-'
  else
    Result := FormatDateTime('yyyy-mm-dd hh:nn:ss', Dt);
end;

function FmtSeconds(Sec: Double): string;
begin
  if Sec < 0 then
    Result := 'N/A'
  else if Sec < 1 then
    Result := Format('%.1fs', [Sec])
  else
    Result := Format('%.0fs', [Sec]);
end;

function FmtDateTimeShort(const DT: TDateTime): string;
begin
  if DT = 0 then
    Result := '-'
  else
    Result := FormatDateTime('yyyy-mm-dd hh:nn', DT);
end;

function SafeInt(const S: string; Default: Cardinal): Cardinal;
var
  V: Int64;
begin
  if TryStrToInt64(Trim(S), V) and (V > 0) then
    Result := Cardinal(V)
  else
    Result := Default;
end;

{ TFormMain }

procedure TFormMain.EnsureQueuePreview;
begin
  if wbQueuePreview = nil then
  begin
    { TWebBrowser is an OLE/ActiveX control; its first creation triggers
      in-place activation which can take 100ms-2s+. Show a wait cursor
      so the user gets immediate feedback instead of an apparently
      frozen UI. The control MUST be created on the main thread (OLE
      requirement), so we cannot move this to a background thread. }
    Screen.Cursor := crHourglass;
    try
      wbQueuePreview := TWebBrowser.Create(Self);
      TWinControl(wbQueuePreview).Parent := pnlQueueRight;
      wbQueuePreview.Align := alClient;
    finally
      Screen.Cursor := crDefault;
    end;
  end;
end;

procedure TFormMain.FormCreate(Sender: TObject);
var
  WorkDir: string;
begin
  WorkDir := ExtractFilePath(Application.ExeName);
  if WorkDir = '' then
    WorkDir := GetCurrentDir;

  Caption := 'ACP Dashboard';

  { When this form is reparented into a TTabSheet by PTest26's
    Automation form, Position must be poDesigned. If left as
    poScreenCenter (the DFM default from standalone AcpDashboardGUI),
    TCustomForm.CMShowingChanged fires the screen-center repositioning
    code (SetBounds + SetWindowToMonitor with absolute screen coords)
    the first time the host tab becomes visible. For a child window
    those coords are relative to the parent, so the form jumps to a
    huge offset, then alClient Realign snaps it back — a wasteful and
    potentially dangerous layout thrash that can interact badly with
    focus/activation messages during the real-mouse-click tab switch. }
  Position := poDesigned;

  { Tab captions must match exactly what the spec says. }
  tabMonitor.Caption := 'Session Monitor';
  tabQueue.Caption   := 'Task Queue';
  tabSniffer.Caption := 'Protocol Sniffer';

  pgMain.ActivePage := tabMonitor;

  edtMonWorkdir.Text := WorkDir;
  edtMonProcNames.Text := 'opencode,BatchACPClient,InteractiveACPClient';
  edtMonInterval.Text := IntToStr(DEFAULT_INTERVAL);
  edtMonStuckThreshold.Text := IntToStr(DEFAULT_STUCK_THRESHOLD);
  tmrMonitor.Enabled := False;
  tmrMonitor.Interval := DEFAULT_INTERVAL;

  edtQueueWorkdir.Text := WorkDir;
  tmrQueue.Enabled := False;
  tmrQueue.Interval := 3000;
  FQueueSortColumn := 5;
  FQueueSortAscending := False;

  edtSniffWorkdir.Text := WorkDir;
  edtSniffTimeout.Text := '300000';
  cbSniffPerm.Items.Add('FullAccess');
  cbSniffPerm.Items.Add('WorkspaceWrite');
  cbSniffPerm.Items.Add('ReadOnly');
  cbSniffPerm.ItemIndex := 0;
  medtSniffPrompt.Text := 'Reply exactly: GUI_SNIFF_TEST';
  lblSniffStatus.Caption := 'Idle';

  FSniffer := TAcpSnifferRunner.Create;

  { wbQueuePreview is created lazily by EnsureQueuePreview when the user
    first interacts with the Queue tab. Eager creation here causes OLE
    in-place activation before the form is reparented by the host app,
    which breaks the ActiveX message routing and freezes the host. }

  { Delay auto-populate until after the form is fully shown. Populating
    the ListView during FormCreate causes an access violation in
    COMCTL32.dll because the ListView window handle is not ready yet. }
  tmrMonitor.Interval := 500;
  tmrMonitor.Enabled := True;
end;

procedure TFormMain.FormCloseQuery(Sender: TObject; var CanClose: Boolean);
begin
  { The sniffer Cancel() waits for the worker thread, which in turn calls
    Agent.Stop — that kills the child opencode.exe via the Job Object. }
  if Assigned(FSniffer) then
  begin
    if FSniffer.IsRunning then
      lblSniffStatus.Caption := 'Stopping...';
    FSniffer.Cancel;
  end;
  CanClose := True;
end;

{ --------------------------- Tab 1: Monitor ----------------------------- }

procedure TFormMain.RefreshMonitor;
var
  WorkDir: string;
  ProcNamesStr: string;
  ProcNames: TArray<string>;
  StuckMs: Cardinal;
  Rows: TArray<TMonitorRow>;
  I: Integer;
  Li: TListItem;
begin
  WorkDir := Trim(edtMonWorkdir.Text);
  if WorkDir = '' then
    WorkDir := GetCurrentDir;
  ProcNamesStr := Trim(edtMonProcNames.Text);
  if ProcNamesStr = '' then
    ProcNames := DefaultProcNames
  else
    ProcNames := ProcNamesStr.Split([',']);
  StuckMs := SafeInt(edtMonStuckThreshold.Text, DEFAULT_STUCK_THRESHOLD);

  FMonitorRefreshing := True;
  lvMonitor.Items.BeginUpdate;
  try
    lvMonitor.Items.Clear;
    Rows := ScanSessions(WorkDir, ProcNames, StuckMs);
    FMonitorRows := Rows;
    for I := 0 to High(Rows) do
    begin
      Li := lvMonitor.Items.Add;
      Li.Caption := StatusNames[Rows[I].Status];
      Li.SubItems.Add(Rows[I].RunId);
      Li.SubItems.Add(Rows[I].LastEvent);
      Li.SubItems.Add(FmtSeconds(Rows[I].SecondsSinceLastEvent));
      Li.SubItems.Add(IntToStr(Rows[I].Pid));
      Li.SubItems.Add(Rows[I].ExeName);
      Li.SubItems.Add(FmtDateTime(Rows[I].CreateTime));
    end;
  finally
    lvMonitor.Items.EndUpdate;
  end;
  FMonitorRefreshing := False;
  { Update preview after EndUpdate to avoid COMCTL32 access violation
    caused by accessing ListView state during BeginUpdate/EndUpdate. }
  if lvMonitor.Items.Count = 0 then
    UpdateMonitorPreview(-1)
  else if lvMonitor.ItemIndex >= 0 then
    UpdateMonitorPreview(lvMonitor.ItemIndex)
  else
    UpdateMonitorPreview(-1);
end;

procedure TFormMain.btnMonRefreshClick(Sender: TObject);
begin
  { Trigger async refresh via the timer handler (which does background
    scanning without blocking the UI). }
  tmrMonitorTimer(Self);
end;

procedure TFormMain.chkMonAutoRefreshClick(Sender: TObject);
var
  IntervalMs: Cardinal;
begin
  if chkMonAutoRefresh.Checked then
  begin
    IntervalMs := SafeInt(edtMonInterval.Text, DEFAULT_INTERVAL);
    tmrMonitor.Interval := IntervalMs;
    tmrMonitor.Enabled := True;
    { Trigger immediate async refresh }
    tmrMonitorTimer(Self);
  end
  else
    tmrMonitor.Enabled := False;
end;

procedure TFormMain.tmrMonitorTimer(Sender: TObject);
begin
  { If this is the first fire (auto-populate), disable the timer and
    populate both tabs. After that, only refresh if auto-refresh is on. }
  if not chkMonAutoRefresh.Checked then
    tmrMonitor.Enabled := False;

  { Move directory scanning to a background thread to avoid blocking the
    UI thread. ScanSessions (process enumeration + audit log reading) and
    ScanTasks (reading all .agents\tasks\ and .agents\reports\ files) can
    take noticeable time when there are many files. Running them on the
    main thread caused "first click does nothing" symptoms: the timer
    fired ~500ms after form creation, and the synchronous scan blocked
    all UI input (menu clicks, tab switches) until it completed. }
  if FRefreshBusy then
    Exit;
  FRefreshBusy := True;

  TThread.CreateAnonymousThread(
    procedure
    var
      MonWorkDir, MonProcNamesStr: string;
      MonProcNames: TArray<string>;
      MonStuckMs: Cardinal;
      MonRows: TArray<TMonitorRow>;
      QWorkDir: string;
      QTasks: TArray<TTaskInfo>;
      QSummary: TQueueSummary;
    begin
      { Capture UI values on the main thread before starting background work }
      TThread.Synchronize(nil,
        procedure
        begin
          MonWorkDir := Trim(edtMonWorkdir.Text);
          if MonWorkDir = '' then
            MonWorkDir := GetCurrentDir;
          MonProcNamesStr := Trim(edtMonProcNames.Text);
          MonStuckMs := SafeInt(edtMonStuckThreshold.Text, DEFAULT_STUCK_THRESHOLD);
          QWorkDir := Trim(edtQueueWorkdir.Text);
          if QWorkDir = '' then
            QWorkDir := GetCurrentDir;
        end);

      if MonProcNamesStr = '' then
        MonProcNames := DefaultProcNames
      else
        MonProcNames := MonProcNamesStr.Split([',']);

      { Background scanning — does NOT touch VCL }
      MonRows := ScanSessions(MonWorkDir, MonProcNames, MonStuckMs);
      QTasks := ScanTasks(QWorkDir, QSummary);

      { Update UI on the main thread }
      TThread.Queue(nil,
        procedure
        var
          I: Integer;
          Li: TListItem;
        begin
          { --- Monitor tab --- }
          FMonitorRefreshing := True;
          lvMonitor.Items.BeginUpdate;
          try
            lvMonitor.Items.Clear;
            FMonitorRows := MonRows;
            for I := 0 to High(MonRows) do
            begin
              Li := lvMonitor.Items.Add;
              Li.Caption := StatusNames[MonRows[I].Status];
              Li.SubItems.Add(MonRows[I].RunId);
              Li.SubItems.Add(MonRows[I].LastEvent);
              Li.SubItems.Add(FmtSeconds(MonRows[I].SecondsSinceLastEvent));
              Li.SubItems.Add(IntToStr(MonRows[I].Pid));
              Li.SubItems.Add(MonRows[I].ExeName);
              Li.SubItems.Add(FmtDateTime(MonRows[I].CreateTime));
            end;
          finally
            lvMonitor.Items.EndUpdate;
          end;
          FMonitorRefreshing := False;
          if lvMonitor.Items.Count = 0 then
            UpdateMonitorPreview(-1)
          else if lvMonitor.ItemIndex >= 0 then
            UpdateMonitorPreview(lvMonitor.ItemIndex)
          else
            UpdateMonitorPreview(-1);

          { --- Queue tab --- }
          FQueueTasks := QTasks;
          SortQueueTasks;
          UpdateQueueColumnCaptions;

          lvQueue.Items.BeginUpdate;
          try
            lvQueue.Items.Clear;
            for I := 0 to High(FQueueTasks) do
            begin
              Li := lvQueue.Items.Add;
              Li.Caption := FQueueTasks[I].ID;
              Li.SubItems.Add(FQueueTasks[I].Role);
              Li.SubItems.Add(STATUS_STR[FQueueTasks[I].Status]);
              Li.SubItems.Add(IntToStr(FQueueTasks[I].ReportVersionCount));
              Li.SubItems.Add(IntToStr(FQueueTasks[I].RetryCount));
              Li.SubItems.Add(FmtDateTimeShort(FQueueTasks[I].LastModified));
            end;
            if lvQueue.Items.Count = 0 then
              UpdateQueuePreview(-1);
          finally
            lvQueue.Items.EndUpdate;
          end;

          lblQueueSummary.Caption :=
            Format('Total: %d | PENDING %d | DISPATCHED %d | DONE_PASS %d | DONE_FAIL %d | DONE %d | DONE_UNKNOWN %d | FailRate %s | AvgRetry %s | MaxRetry %d',
              [QSummary.TotalTasks, QSummary.Pending, QSummary.Dispatched,
               QSummary.DonePass, QSummary.DoneFail, QSummary.Done,
               QSummary.DoneUnknown, QSummary.FailRate, QSummary.AvgRetry,
               QSummary.MaxRetry]);

          FRefreshBusy := False;
        end);
    end).Start;
end;

{ --------------------------- Tab 2: Queue ------------------------------- }

procedure TFormMain.RefreshQueue;
var
  WorkDir: string;
  Tasks: TArray<TTaskInfo>;
  Summary: TQueueSummary;
  I: Integer;
  Li: TListItem;
begin
  WorkDir := Trim(edtQueueWorkdir.Text);
  if WorkDir = '' then
    WorkDir := GetCurrentDir;

  Tasks := ScanTasks(WorkDir, Summary);
  FQueueTasks := Tasks;
  SortQueueTasks;
  UpdateQueueColumnCaptions;

  lvQueue.Items.BeginUpdate;
  try
    lvQueue.Items.Clear;
    for I := 0 to High(FQueueTasks) do
    begin
      Li := lvQueue.Items.Add;
      Li.Caption := FQueueTasks[I].ID;
      Li.SubItems.Add(FQueueTasks[I].Role);
      Li.SubItems.Add(STATUS_STR[FQueueTasks[I].Status]);
      Li.SubItems.Add(IntToStr(FQueueTasks[I].ReportVersionCount));
      Li.SubItems.Add(IntToStr(FQueueTasks[I].RetryCount));
      Li.SubItems.Add(FmtDateTimeShort(FQueueTasks[I].LastModified));
    end;
    { Reset preview to placeholder when list is refreshed/cleared. }
    if lvQueue.Items.Count = 0 then
      UpdateQueuePreview(-1);
  finally
    lvQueue.Items.EndUpdate;
  end;

  lblQueueSummary.Caption :=
    Format('Total: %d | PENDING %d | DISPATCHED %d | DONE_PASS %d | DONE_FAIL %d | DONE %d | DONE_UNKNOWN %d | FailRate %s | AvgRetry %s | MaxRetry %d',
      [Summary.TotalTasks, Summary.Pending, Summary.Dispatched,
       Summary.DonePass, Summary.DoneFail, Summary.Done,
       Summary.DoneUnknown, Summary.FailRate, Summary.AvgRetry,
       Summary.MaxRetry]);
end;

procedure TFormMain.btnQueueRefreshClick(Sender: TObject);
begin
  { Trigger async refresh via the timer handler. }
  tmrMonitorTimer(Self);
end;

procedure TFormMain.SortQueueTasks;
var
  Comparer: IComparer<TTaskInfo>;
  Col: Integer;
  Asc: Boolean;
begin
  Col := FQueueSortColumn;
  Asc := FQueueSortAscending;
  Comparer := TDelegatedComparer<TTaskInfo>.Construct(
    function(const A, B: TTaskInfo): Integer
    var
      C: Integer;
    begin
      case Col of
        0: C := CompareText(A.ID, B.ID);
        1: C := CompareText(A.Role, B.Role);
        2: C := CompareText(STATUS_STR[A.Status], STATUS_STR[B.Status]);
        3: C := A.ReportVersionCount - B.ReportVersionCount;
        4: C := A.RetryCount - B.RetryCount;
        5:
          begin
            if A.LastModified > B.LastModified then C := 1
            else if A.LastModified < B.LastModified then C := -1
            else C := 0;
          end;
      else
        C := 0;
      end;
      if not Asc then C := -C;
      if C = 0 then
        C := CompareText(A.ID, B.ID);
      Result := C;
    end);
  TArray.Sort<TTaskInfo>(FQueueTasks, Comparer);
end;

procedure TFormMain.UpdateQueueColumnCaptions;
const
  BaseCaptions: array[0..5] of string = (
    'TaskID', 'Role', 'Status', 'Ver', 'Ret', 'LastModified');
var
  I: Integer;
  Arrow: string;
begin
  for I := 0 to 5 do
  begin
    if I = FQueueSortColumn then
    begin
      if FQueueSortAscending then Arrow := ' ' + #$25B2
      else Arrow := ' ' + #$25BC;
    end
    else
      Arrow := '';
    lvQueue.Columns[I].Caption := BaseCaptions[I] + Arrow;
  end;
end;

procedure TFormMain.lvQueueColumnClick(Sender: TObject; Column: TListColumn);
begin
  if Column.ID = FQueueSortColumn then
    FQueueSortAscending := not FQueueSortAscending
  else
  begin
    FQueueSortColumn := Column.ID;
    FQueueSortAscending := True;
  end;
  RefreshQueue;
end;

procedure TFormMain.lvQueueDblClick(Sender: TObject);
var
  Idx: Integer;
  Info: TTaskInfo;
  Form: TFormTaskDetail;
begin
  Idx := lvQueue.ItemIndex;
  if (Idx < 0) or (Idx > High(FQueueTasks)) then Exit;
  Info := FQueueTasks[Idx];

  Form := TFormTaskDetail.Create(nil);
  try
    Form.LoadDetail(Info.ID, Info.Role, STATUS_STR[Info.Status],
      Info.TaskFile, Info.LatestReportFile);
    Form.ShowModal;
  finally
    Form.Free;
  end;
end;

procedure TFormMain.SetPreviewHtml(const Html: string);
var
  TmpFile, Url: string;
begin
  if wbQueuePreview = nil then
    Exit;
  TmpFile := TPath.Combine(TPath.GetTempPath, 'acp_preview.html');
  try
    TFile.WriteAllText(TmpFile, Html, TEncoding.UTF8);
  except
    Exit;
  end;
  Url := 'file:///' + StringReplace(TmpFile, '\', '/', [rfReplaceAll]);
  wbQueuePreview.Navigate(Url);
end;

procedure TFormMain.UpdateQueuePreview(Idx: Integer);
var
  Info: TTaskInfo;
  Content: string;
  Trunc: Boolean;
  FileLabel: string;
begin
  if (Idx < 0) or (Idx > High(FQueueTasks)) then
  begin
    if wbQueuePreview <> nil then
      SetPreviewHtml(MarkdownToHtml(
        '*&#36873;&#25321;&#24038;&#20391;&#19968;&#20010;&#20219;&#21153;' +
        '&#26597;&#30475;&#35814;&#24773;*'));
    Exit;
  end;
  EnsureQueuePreview;

  Info := FQueueTasks[Idx];

  { Priority: show latest report if available, otherwise task brief. }
  if Info.LatestReportFile <> '' then
  begin
    Trunc := False;
    Content := LoadTextFileSafe(Info.LatestReportFile, Trunc, 5242880);
    if Content = '' then
    begin
      SetPreviewHtml(MarkdownToHtml(
        Format('**(Failed to read report file: %s)**', [Info.LatestReportFile])));
    end
    else
    begin
      FileLabel := Format('### %s — Latest Report (%s)',
        [Info.ID, STATUS_STR[Info.Status]]);
      if Trunc then
        FileLabel := FileLabel + #13#10 + '*File was truncated (>5MB)*';
      SetPreviewHtml(MarkdownToHtml(FileLabel + #13#10 + '---' + #13#10 + Content));
    end;
  end
  else if Info.TaskFile <> '' then
  begin
    Trunc := False;
    Content := LoadTextFileSafe(Info.TaskFile, Trunc, 5242880);
    if Content = '' then
    begin
      SetPreviewHtml(MarkdownToHtml(
        Format('**(Failed to read task brief file: %s)**', [Info.TaskFile])));
    end
    else
    begin
      FileLabel := Format('### %s — Task Brief (%s)',
        [Info.ID, STATUS_STR[Info.Status]]);
      if Trunc then
        FileLabel := FileLabel + #13#10 + '*File was truncated (>5MB)*';
      SetPreviewHtml(MarkdownToHtml(FileLabel + #13#10 + '---' + #13#10 + Content));
    end;
  end
  else
  begin
    SetPreviewHtml(MarkdownToHtml(
      Format('### %s (%s)' + #13#10 + '---' + #13#10 +
      '*No task brief or report file available for this entry.*',
      [Info.ID, STATUS_STR[Info.Status]])));
  end;
end;

procedure TFormMain.lvQueueSelectItem(Sender: TObject; Item: TListItem;
  Selected: Boolean);
begin
  if Selected then
  begin
    EnsureQueuePreview;
    UpdateQueuePreview(lvQueue.ItemIndex);
  end;
end;

procedure TFormMain.chkQueueAutoRefreshClick(Sender: TObject);
begin
  if chkQueueAutoRefresh.Checked then
  begin
    tmrQueue.Enabled := True;
    { Trigger immediate async refresh }
    tmrMonitorTimer(Self);
  end
  else
    tmrQueue.Enabled := False;
end;

procedure TFormMain.tmrQueueTimer(Sender: TObject);
begin
  { Trigger async refresh (same background-thread scanning as tmrMonitorTimer). }
  tmrMonitorTimer(Self);
end;

procedure TFormMain.btnMonBrowseClick(Sender: TObject);
var
  Dir: string;
begin
  Dir := Trim(edtMonWorkdir.Text);
  if (Dir <> '') and TDirectory.Exists(Dir) then
    Dir := ExpandFileName(Dir)
  else
    Dir := '';
  if SelectDirectory('Select Work Directory', '', Dir) then
    edtMonWorkdir.Text := Dir;
end;

procedure TFormMain.lvMonitorSelectItem(Sender: TObject; Item: TListItem;
  Selected: Boolean);
begin
  if Selected and (not FMonitorRefreshing) and (lvMonitor.ItemIndex >= 0) then
    UpdateMonitorPreview(lvMonitor.ItemIndex);
end;

procedure TFormMain.UpdateMonitorPreview(Idx: Integer);
var
  Row: TMonitorRow;
  WorkDir, LogPath, Content: string;
  Trunc: Boolean;
begin
  if (Idx < 0) or (Idx > High(FMonitorRows)) then
  begin
    memoMonDetail.Clear;
    memoMonDetail.Lines.Add('(Select a session row to view its audit log details.)');
    Exit;
  end;

  Row := FMonitorRows[Idx];

  if Row.RunId = '' then
  begin
    memoMonDetail.Clear;
    memoMonDetail.Lines.Add(Format('PID: %d', [Row.Pid]));
    memoMonDetail.Lines.Add('Process: ' + Row.ExeName);
    if Row.HasCreateTime then
      memoMonDetail.Lines.Add('StartTime: ' + FmtDateTime(Row.CreateTime));
    memoMonDetail.Lines.Add('');
    memoMonDetail.Lines.Add('(No audit log file associated with this session.)');
    Exit;
  end;

  WorkDir := Trim(edtMonWorkdir.Text);
  if WorkDir = '' then
    WorkDir := GetCurrentDir;
  LogPath := TPath.Combine(TPath.Combine(WorkDir, 'logs'),
    'acp_audit_' + Row.RunId + '.jsonl');

  if not TFile.Exists(LogPath) then
  begin
    memoMonDetail.Clear;
    memoMonDetail.Lines.Add(Format('RunId: %s', [Row.RunId]));
    memoMonDetail.Lines.Add(Format('Status: %s', [StatusNames[Row.Status]]));
    memoMonDetail.Lines.Add('');
    memoMonDetail.Lines.Add('(Audit log file not found: ' + LogPath + ')');
    Exit;
  end;

  Content := FormatAuditLog(LogPath, Trunc, 1048576);
  if Content = '' then
  begin
    memoMonDetail.Clear;
    memoMonDetail.Lines.Add('(Failed to read audit log file: ' + LogPath + ')');
    Exit;
  end;

  memoMonDetail.Text := Content;
  if Trunc then
    memoMonDetail.Lines.Add('--- output truncated (>1MB) ---');
end;

procedure TFormMain.btnQueueBrowseClick(Sender: TObject);
var
  Dir: string;
begin
  Dir := Trim(edtQueueWorkdir.Text);
  if (Dir <> '') and TDirectory.Exists(Dir) then
    Dir := ExpandFileName(Dir)
  else
    Dir := '';
  if SelectDirectory('Select Work Directory', '', Dir) then
    edtQueueWorkdir.Text := Dir;
end;

procedure TFormMain.btnSniffBrowseClick(Sender: TObject);
var
  Dir: string;
begin
  Dir := Trim(edtSniffWorkdir.Text);
  if (Dir <> '') and TDirectory.Exists(Dir) then
    Dir := ExpandFileName(Dir)
  else
    Dir := '';
  if SelectDirectory('Select Work Directory', '', Dir) then
    edtSniffWorkdir.Text := Dir;
end;

{ --------------------------- Tab 3: Sniffer ------------------------------ }

procedure TFormMain.DoMonitorCaptured(Direction: TAcpMessageDirection;
  const Timestamp: TDateTime; const RawJson: string);
var
  Arrow, Line: string;
begin
  { This runs on the worker (reader) thread. Marshall to UI thread. }
  if Direction = mdClientToAgent then
    Arrow := '-->'
  else
    Arrow := '<--';
  Line := '[' + FormatDateTime('hh:nn:ss.zzz', Timestamp) + '] ' +
    Arrow + ' ' + RawJson;
  TThread.Queue(nil,
    procedure
    begin
      memoSniffLog.Lines.Add(Line);
    end);
end;

procedure TFormMain.DoSnifferComplete(FinishKind: TSnifferFinishKind;
  const Message: string);
var
  StatusStr: string;
begin
  case FinishKind of
    sfSuccess:   StatusStr := 'Done: ' + Message;
    sfTimeout:   StatusStr := 'Timeout: ' + Message;
    sfError:     StatusStr := 'Error: ' + Message;
    sfCancelled: StatusStr := 'Cancelled';
  else
    StatusStr := Message;
  end;
  TThread.Queue(nil,
    procedure
    begin
      btnSniffSend.Enabled := True;
      lblSniffStatus.Caption := StatusStr;
    end);
end;

procedure TFormMain.btnSniffSendClick(Sender: TObject);
var
  Prompt, WorkDir, FilterStr, PermStr: string;
  TimeoutMs: Cardinal;
  PermMode: TAcpPermissionMode;
begin
  Prompt := Trim(medtSniffPrompt.Text);
  if Prompt = '' then
  begin
    lblSniffStatus.Caption := 'Error: empty prompt';
    Exit;
  end;
  WorkDir := Trim(edtSniffWorkdir.Text);
  if WorkDir = '' then
    WorkDir := GetCurrentDir;
  TimeoutMs := SafeInt(edtSniffTimeout.Text, 300000);
  FilterStr := Trim(edtSniffFilter.Text);
  PermStr := cbSniffPerm.Text;
  if PermStr = '' then
    PermStr := 'FullAccess';
  PermMode := PermissionModeFromString(PermStr);

  memoSniffLog.Clear;
  btnSniffSend.Enabled := False;
  lblSniffStatus.Caption := 'Running...';

  FSniffer.Start(Prompt, WorkDir, PermMode, TimeoutMs, FilterStr,
    DoMonitorCaptured, DoSnifferComplete);
end;

end.
