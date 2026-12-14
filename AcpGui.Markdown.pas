unit AcpGui.Markdown;

{ Pure-logic Markdown -> HTML converter with embedded CSS.
  No VCL dependency; takes a Markdown string, returns a complete HTML
  document string suitable for loading into TWebBrowser.

  Supports: headings (#..######), bold (**text**), inline code (`code`),
  fenced code blocks (```), pipe tables, unordered lists (- or *),
  ordered lists (1.), horizontal rules (---), and links ([text](url)).
  Not full CommonMark; covers the syntax commonly used in ACP reports. }

interface

function MarkdownToHtml(const Markdown: string): string;

implementation

uses
  System.SysUtils, System.Classes, System.RegularExpressions;

const
  CSS_STYLE =
    'body { font-family: "Segoe UI", sans-serif; font-size: 14px; ' +
    'line-height: 1.6; padding: 16px; color: #333; margin: 0; background: #fff; }' +
    'h1,h2,h3,h4,h5,h6 { margin-top: 1.2em; margin-bottom: 0.5em; font-weight: 600; }' +
    'h1 { font-size: 1.8em; border-bottom: 2px solid #ddd; padding-bottom: 0.3em; }' +
    'h2 { font-size: 1.5em; border-bottom: 1px solid #eee; padding-bottom: 0.3em; }' +
    'h3 { font-size: 1.25em; }' +
    'h4 { font-size: 1.1em; }' +
    'h5 { font-size: 1em; }' +
    'h6 { font-size: 0.9em; color: #777; }' +
    'p { margin: 0.6em 0; }' +
    'pre { background: #f6f8fa; border: 1px solid #ddd; border-radius: 4px; ' +
    'padding: 12px; overflow-x: auto; margin: 1em 0; }' +
    'pre code { font-family: "Consolas", "Courier New", monospace; ' +
    'font-size: 13px; background: none; padding: 0; border: none; color: #333; }' +
    'code { font-family: "Consolas", "Courier New", monospace; font-size: 13px; ' +
    'background: #f0f0f0; padding: 2px 5px; border-radius: 3px; color: #c7254e; }' +
    'table { border-collapse: collapse; width: 100%; margin: 1em 0; font-size: 13px; }' +
    'th, td { border: 1px solid #ddd; padding: 6px 12px; text-align: left; }' +
    'th { background: #f0f0f0; font-weight: 600; }' +
    'tr:nth-child(even) td { background: #fafafa; }' +
    'ul, ol { margin: 0.5em 0; padding-left: 2em; }' +
    'li { margin: 0.3em 0; }' +
    'hr { border: none; border-top: 1px solid #ddd; margin: 1.5em 0; }' +
    'a { color: #0066cc; text-decoration: none; }' +
    'a:hover { text-decoration: underline; }' +
    'strong { font-weight: 700; }' +
    'blockquote { border-left: 4px solid #ddd; margin: 1em 0; ' +
    'padding: 0.5em 1em; color: #666; background: #fafafa; }';

function HtmlEscape(const S: string): string;
begin
  Result := S.Replace('&', '&amp;', [rfReplaceAll])
             .Replace('<', '&lt;', [rfReplaceAll])
             .Replace('>', '&gt;', [rfReplaceAll]);
end;

function ProcessInline(const S: string): string;
var
  T: string;
begin
  T := HtmlEscape(S);
  T := TRegEx.Replace(T, '\*\*(.+?)\*\*', '<strong>$1</strong>');
  T := TRegEx.Replace(T, '`([^`]+?)`', '<code>$1</code>');
  T := TRegEx.Replace(T, '\[([^\]]+?)\]\(([^)\s]+?)\)', '<a href="$2">$1</a>');
  Result := T;
end;

function IsHeading(const S: string; out Level: Integer; out Content: string): Boolean;
var
  P: Integer;
begin
  Result := False;
  if not S.StartsWith('#') then Exit;
  P := 1;
  while (P <= Length(S)) and (S[P] = '#') do
    Inc(P);
  Level := P - 1;
  if Level > 6 then Level := 6;
  if Level < 1 then Exit;
  Content := Trim(Copy(S, P, MaxInt));
  if Content = '' then Exit;
  Result := True;
end;

function IsHRule(const S: string): Boolean;
var
  I: Integer;
  Ch: Char;
begin
  if Length(S) < 3 then Exit(False);
  Ch := S[1];
  if not CharInSet(Ch, ['-', '*', '_']) then Exit(False);
  for I := 1 to Length(S) do
    if S[I] <> Ch then Exit(False);
  Result := True;
end;

function IsTableLine(const S: string): Boolean;
begin
  Result := S.StartsWith('|') or (Trim(S).StartsWith('|'));
end;

function IsTableSeparator(const S: string): Boolean;
var
  T: string;
  I: Integer;
begin
  T := Trim(S);
  if not T.StartsWith('|') then Exit(False);
  T := T.Replace('|', '', [rfReplaceAll]);
  T := T.Replace(' ', '', [rfReplaceAll]);
  if Length(T) = 0 then Exit(False);
  for I := 1 to Length(T) do
    if T[I] <> '-' then Exit(False);
  Result := True;
end;

function SplitTableRow(const S: string): TArray<string>;
var
  T: string;
  Parts: TArray<string>;
  I: Integer;
begin
  T := Trim(S);
  if T.StartsWith('|') then
    T := Copy(T, 2, MaxInt);
  if T.EndsWith('|') then
    T := Copy(T, 1, Length(T) - 1);
  Parts := T.Split(['|']);
  for I := 0 to High(Parts) do
    Parts[I] := Trim(Parts[I]);
  Result := Parts;
end;

function IsUnorderedItem(const S: string; out Content: string): Boolean;
begin
  Result := False;
  if (Length(S) >= 2) and ((S[1] = '-') or (S[1] = '*')) and (S[2] = ' ') then
  begin
    Content := Trim(Copy(S, 3, MaxInt));
    Result := True;
  end;
end;

function IsOrderedItem(const S: string; out Content: string): Boolean;
var
  P: Integer;
begin
  Result := False;
  P := 1;
  while (P <= Length(S)) and CharInSet(S[P], ['0'..'9']) do
    Inc(P);
  if (P > 1) and (P <= Length(S)) and (S[P] = '.') then
  begin
    Inc(P);
    while (P <= Length(S)) and (S[P] = ' ') do
      Inc(P);
    Content := Copy(S, P, MaxInt);
    Result := Content <> '';
  end;
end;

function MarkdownToHtml(const Markdown: string): string;
var
  SL: TStringList;
  I: Integer;
  S: string;
  InCodeBlock: Boolean;
  InTable, IsTableHeader: Boolean;
  InUl, InOl: Boolean;
  Level: Integer;
  Content: string;
  Cells: TArray<string>;
  J: Integer;
  SB: TStringBuilder;

  procedure CloseLists;
  begin
    if InUl then
    begin
      SB.AppendLine('</ul>');
      InUl := False;
    end;
    if InOl then
    begin
      SB.AppendLine('</ol>');
      InOl := False;
    end;
  end;

  procedure CloseTable;
  begin
    if InTable then
    begin
      SB.AppendLine('</tbody></table>');
      InTable := False;
    end;
  end;

begin
  SB := TStringBuilder.Create(Length(Markdown) * 2 + 4096);
  try
    SL := TStringList.Create;
    try
      SL.Text := Markdown;
      InCodeBlock := False;
      InTable := False;
      InUl := False;
      InOl := False;
      IsTableHeader := False;

      I := 0;
      while I < SL.Count do
      begin
        S := SL[I];

        { --- Code block (fenced) --- }
        if InCodeBlock then
        begin
          if Trim(S).StartsWith('```') then
          begin
            SB.AppendLine('</code></pre>');
            InCodeBlock := False;
          end
          else
            SB.AppendLine(HtmlEscape(S));
          Inc(I);
          Continue;
        end;

        if Trim(S).StartsWith('```') then
        begin
          CloseLists;
          CloseTable;
          SB.AppendLine('<pre><code>');
          InCodeBlock := True;
          Inc(I);
          Continue;
        end;

        { --- Empty line --- }
        if Trim(S) = '' then
        begin
          CloseLists;
          CloseTable;
          Inc(I);
          Continue;
        end;

        { --- Horizontal rule --- }
        if IsHRule(Trim(S)) then
        begin
          CloseLists;
          CloseTable;
          SB.AppendLine('<hr/>');
          Inc(I);
          Continue;
        end;

        { --- Heading --- }
        if IsHeading(Trim(S), Level, Content) then
        begin
          CloseLists;
          CloseTable;
          SB.AppendLine(Format('<h%d>%s</h%d>',
            [Level, ProcessInline(Content), Level]));
          Inc(I);
          Continue;
        end;

        { --- Table --- }
        if IsTableLine(Trim(S)) then
        begin
          CloseLists;
          if not InTable then
          begin
            SB.AppendLine('<table>');
            InTable := True;
            IsTableHeader := True;
          end;

          if IsTableSeparator(Trim(S)) then
          begin
            Inc(I);
            Continue;
          end;

          Cells := SplitTableRow(Trim(S));
          if IsTableHeader then
          begin
            SB.AppendLine('<thead><tr>');
            for J := 0 to High(Cells) do
              SB.AppendLine('<th>' + ProcessInline(Cells[J]) + '</th>');
            SB.AppendLine('</tr></thead><tbody>');
            IsTableHeader := False;
          end
          else
          begin
            SB.AppendLine('<tr>');
            for J := 0 to High(Cells) do
              SB.AppendLine('<td>' + ProcessInline(Cells[J]) + '</td>');
            SB.AppendLine('</tr>');
          end;
          Inc(I);
          Continue;
        end;

        { --- Unordered list --- }
        if IsUnorderedItem(Trim(S), Content) then
        begin
          CloseTable;
          if not InUl then
          begin
            CloseLists;
            SB.AppendLine('<ul>');
            InUl := True;
          end;
          SB.AppendLine('<li>' + ProcessInline(Content) + '</li>');
          Inc(I);
          Continue;
        end;

        { --- Ordered list --- }
        if IsOrderedItem(Trim(S), Content) then
        begin
          CloseTable;
          if not InOl then
          begin
            CloseLists;
            SB.AppendLine('<ol>');
            InOl := True;
          end;
          SB.AppendLine('<li>' + ProcessInline(Content) + '</li>');
          Inc(I);
          Continue;
        end;

        { --- Regular paragraph --- }
        CloseLists;
        CloseTable;
        SB.AppendLine('<p>' + ProcessInline(Trim(S)) + '</p>');
        Inc(I);
      end;

      CloseLists;
      CloseTable;
      if InCodeBlock then
        SB.AppendLine('</code></pre>');

    finally
      SL.Free;
    end;

    Result :=
      '<!DOCTYPE html>' + #13#10 +
      '<html><head><meta charset="utf-8">' +
      '<style>' + CSS_STYLE + '</style></head>' +
      '<body>' + SB.ToString + '</body></html>';
  finally
    SB.Free;
  end;
end;

end.
