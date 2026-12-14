object FormTaskDetail: TFormTaskDetail
  Left = 0
  Top = 0
  Caption = 'Task Detail'
  ClientHeight = 600
  ClientWidth = 900
  Color = clBtnFace
  Font.Charset = DEFAULT_CHARSET
  Font.Color = clWindowText
  Font.Height = -12
  Font.Name = 'Segoe UI'
  Font.Style = []
  OldCreateOrder = False
  OnCreate = FormCreate
  Position = poDesigned
  PixelsPerInch = 96
  TextHeight = 15
  object pnlDetailTop: TPanel
    Left = 0
    Top = 0
    Width = 900
    Height = 40
    Align = alTop
    BevelOuter = bvNone
    TabOrder = 0
    object lblDetailTitle: TLabel
      Left = 8
      Top = 10
      Width = 3
      Height = 15
      ShowAccelChar = False
    end
  end
  object pgDetail: TPageControl
    Left = 0
    Top = 40
    Width = 900
    Height = 520
    Align = alClient
    TabOrder = 1
    object tabBrief: TTabSheet
      Caption = #20219#21153#31616#25253
    end
    object tabReport: TTabSheet
      Caption = #26368#26032#25253#21578
      ImageIndex = 1
    end
  end
  object pnlDetailBottom: TPanel
    Left = 0
    Top = 560
    Width = 900
    Height = 40
    Align = alBottom
    BevelOuter = bvNone
    TabOrder = 2
    object btnDetailClose: TButton
      Left = 820
      Top = 8
      Width = 70
      Height = 25
      Caption = #20851#38381
      TabOrder = 0
      OnClick = btnDetailCloseClick
    end
  end
end
