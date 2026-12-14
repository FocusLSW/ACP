object FormMain: TFormMain
  Left = 0
  Top = 0
  Caption = 'ACP Dashboard'
  ClientHeight = 640
  ClientWidth = 960
  Color = clBtnFace
  Font.Charset = DEFAULT_CHARSET
  Font.Color = clWindowText
  Font.Height = -12
  Font.Name = 'Segoe UI'
  Font.Style = []
  OldCreateOrder = False
  Position = poDesigned
  OnCloseQuery = FormCloseQuery
  OnCreate = FormCreate
  PixelsPerInch = 96
  TextHeight = 15
  object pgMain: TPageControl
    Left = 0
    Top = 0
    Width = 960
    Height = 640
    Align = alClient
    TabOrder = 0
    object tabMonitor: TTabSheet
      Caption = 'Session Monitor'
      object pnlMonTop: TPanel
        Left = 0
        Top = 0
        Width = 952
        Height = 80
        Align = alTop
        BevelOuter = bvNone
        TabOrder = 0
        object lblMonWorkdir: TLabel
          Left = 8
          Top = 8
          Width = 46
          Height = 15
          Caption = 'Workdir:'
        end
        object edtMonWorkdir: TEdit
          Left = 60
          Top = 5
          Width = 320
          Height = 23
          TabOrder = 0
        end
        object btnMonBrowse: TButton
          Left = 384
          Top = 5
          Width = 46
          Height = 25
          Caption = '...'
          TabOrder = 6
          OnClick = btnMonBrowseClick
        end
        object lblMonProcNames: TLabel
          Left = 8
          Top = 36
          Width = 62
          Height = 15
          Caption = 'Proc names:'
        end
        object edtMonProcNames: TEdit
          Left = 76
          Top = 33
          Width = 240
          Height = 23
          TabOrder = 1
        end
        object lblMonInterval: TLabel
          Left = 330
          Top = 36
          Width = 42
          Height = 15
          Caption = 'Interval:'
        end
        object edtMonInterval: TEdit
          Left = 378
          Top = 33
          Width = 70
          Height = 23
          TabOrder = 2
        end
        object lblMonStuckThreshold: TLabel
          Left = 460
          Top = 36
          Width = 88
          Height = 15
          Caption = 'Stuck threshold:'
        end
        object edtMonStuckThreshold: TEdit
          Left = 554
          Top = 33
          Width = 70
          Height = 23
          TabOrder = 3
        end
        object btnMonRefresh: TButton
          Left = 640
          Top = 32
          Width = 70
          Height = 25
          Caption = 'Refresh'
          TabOrder = 4
          OnClick = btnMonRefreshClick
        end
        object chkMonAutoRefresh: TCheckBox
          Left = 720
          Top = 36
          Width = 100
          Height = 17
          Caption = 'Auto refresh'
          TabOrder = 5
          OnClick = chkMonAutoRefreshClick
        end
      end
      object lvMonitor: TListView
        Left = 0
        Top = 80
        Width = 620
        Height = 527
        Align = alLeft
        Columns = <
          item
            Caption = 'Status'
            Width = 80
          end
          item
            Caption = 'RunId'
            Width = 200
          end
          item
            Caption = 'LastEvent'
            Width = 140
          end
          item
            Caption = 'SecondsAgo'
            Width = 80
          end
          item
            Caption = 'PID'
            Width = 70
          end
          item
            Caption = 'Process'
            Width = 120
          end
          item
            Caption = 'StartTime'
            Width = 140
          end>
        ReadOnly = True
        RowSelect = True
        TabOrder = 1
        ViewStyle = vsReport
        OnSelectItem = lvMonitorSelectItem
      end
      object splMonitorSplit: TSplitter
        Left = 620
        Top = 80
        Width = 4
        Height = 527
        MinSize = 100
        ResizeStyle = rsUpdate
      end
      object pnlMonDetail: TPanel
        Left = 624
        Top = 80
        Width = 328
        Height = 527
        Align = alClient
        BevelOuter = bvNone
        TabOrder = 2
        object memoMonDetail: TMemo
          Left = 0
          Top = 0
          Width = 328
          Height = 527
          Align = alClient
          Font.Charset = DEFAULT_CHARSET
          Font.Color = clWindowText
          Font.Height = -12
          Font.Name = 'Consolas'
          Font.Style = []
          ParentFont = False
          ReadOnly = True
          ScrollBars = ssBoth
          TabOrder = 0
          WordWrap = False
        end
      end
    end
    object tabQueue: TTabSheet
      Caption = 'Task Queue'
      ImageIndex = 1
      object pnlQueueTop: TPanel
        Left = 0
        Top = 0
        Width = 952
        Height = 50
        Align = alTop
        BevelOuter = bvNone
        TabOrder = 0
        object lblQueueWorkdir: TLabel
          Left = 8
          Top = 12
          Width = 46
          Height = 15
          Caption = 'Workdir:'
        end
        object edtQueueWorkdir: TEdit
          Left = 60
          Top = 9
          Width = 310
          Height = 23
          TabOrder = 0
        end
        object btnQueueBrowse: TButton
          Left = 374
          Top = 7
          Width = 46
          Height = 25
          Caption = '...'
          TabOrder = 3
          OnClick = btnQueueBrowseClick
        end
        object btnQueueRefresh: TButton
          Left = 428
          Top = 7
          Width = 70
          Height = 25
          Caption = 'Refresh'
          TabOrder = 1
          OnClick = btnQueueRefreshClick
        end
        object chkQueueAutoRefresh: TCheckBox
          Left = 508
          Top = 12
          Width = 100
          Height = 17
          Caption = 'Auto refresh'
          TabOrder = 2
          OnClick = chkQueueAutoRefreshClick
        end
      end
      object lblQueueSummary: TLabel
        Left = 0
        Top = 560
        Width = 952
        Height = 47
        Align = alBottom
        Caption = 'Summary'
        ShowAccelChar = False
        WordWrap = True
      end
      object pnlQueueMain: TPanel
        Left = 0
        Top = 50
        Width = 952
        Height = 510
        Align = alClient
        BevelOuter = bvNone
        TabOrder = 1
        object lvQueue: TListView
          Left = 0
          Top = 0
          Width = 380
          Height = 510
          Align = alLeft
          Columns = <
            item
              Caption = 'TaskID'
              Width = 180
            end
            item
              Caption = 'Role'
              Width = 40
            end
            item
              Caption = 'Status'
              Width = 80
            end
            item
              Caption = 'Ver'
              Width = 35
            end
            item
              Caption = 'Ret'
              Width = 35
            end
            item
              Caption = 'LastModified'
              Width = 120
            end>
          ReadOnly = True
          RowSelect = True
          TabOrder = 0
          ViewStyle = vsReport
          OnColumnClick = lvQueueColumnClick
          OnDblClick = lvQueueDblClick
          OnSelectItem = lvQueueSelectItem
        end
        object splQueueSplit: TSplitter
          Left = 380
          Top = 0
          Width = 4
          Height = 510
          MinSize = 100
          ResizeStyle = rsUpdate
        end
        object pnlQueueRight: TPanel
          Left = 384
          Top = 0
          Width = 568
          Height = 510
          Align = alClient
          BevelOuter = bvNone
          TabOrder = 1
        end
      end
    end
    object tabSniffer: TTabSheet
      Caption = 'Protocol Sniffer'
      ImageIndex = 2
      object pnlSniffTop: TPanel
        Left = 0
        Top = 0
        Width = 952
        Height = 130
        Align = alTop
        BevelOuter = bvNone
        TabOrder = 0
        object lblSniffPrompt: TLabel
          Left = 8
          Top = 8
          Width = 41
          Height = 15
          Caption = 'Prompt:'
        end
        object medtSniffPrompt: TMemo
          Left = 60
          Top = 5
          Width = 460
          Height = 60
          TabOrder = 0
        end
        object lblSniffWorkdir: TLabel
          Left = 8
          Top = 76
          Width = 46
          Height = 15
          Caption = 'Workdir:'
        end
        object edtSniffWorkdir: TEdit
          Left = 60
          Top = 73
          Width = 260
          Height = 23
          TabOrder = 1
        end
        object btnSniffBrowse: TButton
          Left = 324
          Top = 73
          Width = 46
          Height = 25
          Caption = '...'
          TabOrder = 6
          OnClick = btnSniffBrowseClick
        end
        object lblSniffTimeout: TLabel
          Left = 374
          Top = 76
          Width = 44
          Height = 15
          Caption = 'Timeout:'
        end
        object edtSniffTimeout: TEdit
          Left = 424
          Top = 73
          Width = 80
          Height = 23
          TabOrder = 2
        end
        object lblSniffPerm: TLabel
          Left = 8
          Top = 104
          Width = 30
          Height = 15
          Caption = 'Perm:'
        end
        object cbSniffPerm: TComboBox
          Left = 60
          Top = 101
          Width = 120
          Height = 23
          Style = csDropDownList
          TabOrder = 3
        end
        object lblSniffFilter: TLabel
          Left = 194
          Top = 104
          Width = 28
          Height = 15
          Caption = 'Filter:'
        end
        object edtSniffFilter: TEdit
          Left = 228
          Top = 101
          Width = 160
          Height = 23
          TabOrder = 4
        end
        object btnSniffSend: TButton
          Left = 404
          Top = 100
          Width = 70
          Height = 25
          Caption = 'Send'
          TabOrder = 5
          OnClick = btnSniffSendClick
        end
        object lblSniffStatus: TLabel
          Left = 486
          Top = 105
          Width = 30
          Height = 15
          Caption = 'Idle'
        end
      end
      object memoSniffLog: TMemo
        Left = 0
        Top = 130
        Width = 952
        Height = 477
        Align = alClient
        ReadOnly = True
        ScrollBars = ssBoth
        TabOrder = 1
        WordWrap = False
      end
    end
  end
  object tmrMonitor: TTimer
    Enabled = False
    Interval = 2000
    OnTimer = tmrMonitorTimer
    Left = 16
    Top = 600
  end
  object tmrQueue: TTimer
    Enabled = False
    Interval = 3000
    OnTimer = tmrQueueTimer
    Left = 56
    Top = 600
  end
end
