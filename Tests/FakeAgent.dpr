program FakeAgent;

{$APPTYPE CONSOLE}
{
  FakeAgent - A minimal ACP server for deterministic testing.
  Reads ND-JSON from stdin, writes ND-JSON to stdout.
}

uses
  System.SysUtils, System.Classes, System.JSON, System.SyncObjs,
  Winapi.Windows,
  Acp.JsonUtils;

var
  GMode: string = 'normal';
  GDelay: Integer = 0;
  GStop: Boolean = False;
  PermId: Int64 = 1000;

function ReadLine(out Line: string): Boolean;
var
  Buf: array[0..0] of Byte;
  BytesRead: DWORD;
  S: TBytes;
  OK: BOOL;
begin
  Result := False;
  Line := '';
  SetLength(S, 0);
  while True do
  begin
    OK := ReadFile(GetStdHandle(STD_INPUT_HANDLE), Buf[0], 1, BytesRead, nil);
    if (not OK) or (BytesRead = 0) then Exit;
    if Buf[0] = $0A then
    begin
      Line := TEncoding.UTF8.GetString(S);
      Result := True;
      Exit;
    end;
    if Buf[0] = $0D then Continue;
    SetLength(S, Length(S) + 1);
    S[Length(S) - 1] := Buf[0];
  end;
end;

procedure SendLine(const S: string);
var
  Bytes: TBytes;
  Written: DWORD;
begin
  Bytes := TEncoding.UTF8.GetBytes(S + #10);
  WriteFile(GetStdHandle(STD_OUTPUT_HANDLE), Bytes[0], Length(Bytes), Written, nil);
end;

function BuildInitializeResponse(const Id: Int64): string;
var
  Resp, R, Caps, PromptCaps, SessionCaps, AgentInfo: TJSONObject;
begin
  Resp := TJSONObject.Create;
  try
    Resp.AddPair('jsonrpc', '2.0');
    Resp.AddPair('id', TJSONNumber.Create(Id));
    R := TJSONObject.Create;
    R.AddPair('protocolVersion', TJSONNumber.Create(1));
    Caps := TJSONObject.Create;
    Caps.AddPair('loadSession', TJSONBool.Create(True));
    PromptCaps := TJSONObject.Create;
    PromptCaps.AddPair('image', TJSONBool.Create(True));
    PromptCaps.AddPair('embeddedContext', TJSONBool.Create(True));
    Caps.AddPair('promptCapabilities', PromptCaps);
    SessionCaps := TJSONObject.Create;
    SessionCaps.AddPair('close', TJSONObject.Create);
    SessionCaps.AddPair('list', TJSONObject.Create);
    SessionCaps.AddPair('resume', TJSONObject.Create);
    Caps.AddPair('sessionCapabilities', SessionCaps);
    R.AddPair('agentCapabilities', Caps);
    AgentInfo := TJSONObject.Create;
    AgentInfo.AddPair('name', 'FakeAgent');
    AgentInfo.AddPair('version', '1.0.0-test');
    R.AddPair('agentInfo', AgentInfo);
    R.AddPair('authMethods', TJSONArray.Create);
    Resp.AddPair('result', R);
    Exit(Resp.ToJSON);
  finally
    Resp.Free;
  end;
end;

function BuildSessionNewResponse(const Id: Int64): string;
var
  Resp, R: TJSONObject;
begin
  Resp := TJSONObject.Create;
  try
    Resp.AddPair('jsonrpc', '2.0');
    Resp.AddPair('id', TJSONNumber.Create(Id));
    R := TJSONObject.Create;
    R.AddPair('sessionId', 'sess_fake_' + IntToStr(Id));
    Resp.AddPair('result', R);
    Exit(Resp.ToJSON);
  finally
    Resp.Free;
  end;
end;

function BuildPromptResponse(const Id: Int64; const StopReason: string = 'end_turn'): string;
var
  Resp, R, Usage: TJSONObject;
begin
  Resp := TJSONObject.Create;
  try
    Resp.AddPair('jsonrpc', '2.0');
    Resp.AddPair('id', TJSONNumber.Create(Id));
    R := TJSONObject.Create;
    R.AddPair('stopReason', StopReason);
    Usage := TJSONObject.Create;
    Usage.AddPair('inputTokens', TJSONNumber.Create(100));
    Usage.AddPair('outputTokens', TJSONNumber.Create(10));
    Usage.AddPair('totalTokens', TJSONNumber.Create(110));
    R.AddPair('usage', Usage);
    Resp.AddPair('result', R);
    Exit(Resp.ToJSON);
  finally
    Resp.Free;
  end;
end;

function BuildSessionUpdate(const SessionId: string; const UpdateKind: string; const Text: string = ''): string;
var
  Msg, Params, Update, Content: TJSONObject;
begin
  Msg := TJSONObject.Create;
  try
    Msg.AddPair('jsonrpc', '2.0');
    Msg.AddPair('method', 'session/update');
    Params := TJSONObject.Create;
    Params.AddPair('sessionId', SessionId);
    Update := TJSONObject.Create;
    Update.AddPair('sessionUpdate', UpdateKind);
    if Text <> '' then
    begin
      Update.AddPair('messageId', 'msg_fake');
      Content := TJSONObject.Create;
      Content.AddPair('type', 'text');
      Content.AddPair('text', Text);
      Update.AddPair('content', Content);
    end;
    Params.AddPair('update', Update);
    Msg.AddPair('params', Params);
    Exit(Msg.ToJSON);
  finally
    Msg.Free;
  end;
end;

function BuildPermissionRequest(const Id: Int64; const SessionId: string): string;
var
  Msg, Params, ToolCall: TJSONObject;
  Options: TJSONArray;
  Opt: TJSONObject;
begin
  Msg := TJSONObject.Create;
  try
    Msg.AddPair('jsonrpc', '2.0');
    Msg.AddPair('id', TJSONNumber.Create(Id));
    Msg.AddPair('method', 'session/request_permission');
    Params := TJSONObject.Create;
    Params.AddPair('sessionId', SessionId);
    ToolCall := TJSONObject.Create;
    ToolCall.AddPair('toolCallId', 'call_fake_001');
    { Include kind/title so mode-based policies can make a real decision. }
    ToolCall.AddPair('name', 'bash');
    ToolCall.AddPair('title', 'Run compiler');
    ToolCall.AddPair('kind', 'execute');
    Params.AddPair('toolCall', ToolCall);
    Options := TJSONArray.Create;
    Opt := TJSONObject.Create;
    Opt.AddPair('optionId', 'allow-once');
    Opt.AddPair('name', 'Allow once');
    Opt.AddPair('kind', 'allow_once');
    Options.Add(Opt);
    Opt := TJSONObject.Create;
    Opt.AddPair('optionId', 'reject-once');
    Opt.AddPair('name', 'Reject');
    Opt.AddPair('kind', 'reject_once');
    Options.Add(Opt);
    Params.AddPair('options', Options);
    Msg.AddPair('params', Params);
    Exit(Msg.ToJSON);
  finally
    Msg.Free;
  end;
end;

{ Build a permission request for an edit tool with a file path argument.
  Mode: permission_file -> path inside workspace (should be allowed)
  Mode: permission_file_out -> path outside workspace (should be denied) }
function BuildFileEditPermissionRequest(const Id: Int64; const SessionId: string;
  const FilePath: string): string;
var
  Msg, Params, ToolCall, Arguments: TJSONObject;
  Options: TJSONArray;
  Opt: TJSONObject;
begin
  Msg := TJSONObject.Create;
  try
    Msg.AddPair('jsonrpc', '2.0');
    Msg.AddPair('id', TJSONNumber.Create(Id));
    Msg.AddPair('method', 'session/request_permission');
    Params := TJSONObject.Create;
    Params.AddPair('sessionId', SessionId);
    ToolCall := TJSONObject.Create;
    ToolCall.AddPair('toolCallId', 'call_edit_' + IntToStr(Id));
    ToolCall.AddPair('name', 'edit');
    ToolCall.AddPair('title', 'Edit file');
    ToolCall.AddPair('kind', 'edit');
    Arguments := TJSONObject.Create;
    Arguments.AddPair('filePath', FilePath);
    Arguments.AddPair('content', 'new content');
    ToolCall.AddPair('arguments', Arguments);
    Params.AddPair('toolCall', ToolCall);
    Options := TJSONArray.Create;
    Opt := TJSONObject.Create;
    Opt.AddPair('optionId', 'allow-once');
    Opt.AddPair('name', 'Allow once');
    Opt.AddPair('kind', 'allow_once');
    Options.Add(Opt);
    Opt := TJSONObject.Create;
    Opt.AddPair('optionId', 'reject-once');
    Opt.AddPair('name', 'Reject');
    Opt.AddPair('kind', 'reject_once');
    Options.Add(Opt);
    Params.AddPair('options', Options);
    Msg.AddPair('params', Params);
    Exit(Msg.ToJSON);
  finally
    Msg.Free;
  end;
end;

procedure ProcessMessage(const Line: string);
var
  Msg: TJSONObject;
  IdVal: TJSONValue;
  Id: Int64;
  Method, SessionId: string;
begin
  Msg := ParseJsonLenient(Line);
  if not Assigned(Msg) then Exit;
  try
    IdVal := Msg.FindValue('id');
    Id := -1;
    if Assigned(IdVal) and (IdVal is TJSONNumber) then
      Id := (IdVal as TJSONNumber).AsInt64;

    if not TryGetString(Msg, 'method', Method) then Exit;

    if GDelay > 0 then
      Sleep(GDelay);

    if Method = 'initialize' then
    begin
      if GMode = 'malformed' then
        SendLine('this is not valid JSON {{{')
      else if GMode = 'crash' then
        Halt(42)
      else
        SendLine(BuildInitializeResponse(Id));
    end
    else if Method = 'session/new' then
    begin
      if GMode <> 'no-response' then
        SendLine(BuildSessionNewResponse(Id));
    end
    else if Method = 'session/prompt' then
    begin
      SessionId := 'sess_fake_' + IntToStr(Id);

      if GMode = 'permission' then
      begin
        PermId := PermId + 1;
        SendLine(BuildPermissionRequest(PermId, SessionId));
        SendLine(BuildSessionUpdate(SessionId, 'agent_message_chunk', 'Hello from FakeAgent'));
        SendLine(BuildSessionUpdate(SessionId, 'usage_update'));
        SendLine(BuildPromptResponse(Id, 'end_turn'));
      end
      else if GMode = 'permission_file' then
      begin
        PermId := PermId + 1;
        { Path inside the session cwd (which is the workspace root in tests) }
        SendLine(BuildFileEditPermissionRequest(PermId, SessionId, 'src/main.pas'));
        SendLine(BuildSessionUpdate(SessionId, 'agent_message_chunk', 'Edited file'));
        SendLine(BuildSessionUpdate(SessionId, 'usage_update'));
        SendLine(BuildPromptResponse(Id, 'end_turn'));
      end
      else if GMode = 'permission_file_out' then
      begin
        PermId := PermId + 1;
        { Path that resolves outside the workspace }
        SendLine(BuildFileEditPermissionRequest(PermId, SessionId, '..\..\..\Windows\System32\config.sys'));
        SendLine(BuildSessionUpdate(SessionId, 'agent_message_chunk', 'Attempted edit'));
        SendLine(BuildSessionUpdate(SessionId, 'usage_update'));
        SendLine(BuildPromptResponse(Id, 'end_turn'));
      end
      else if GMode = 'crash' then
        Halt(42)
      else if GMode <> 'no-response' then
      begin
        SendLine(BuildSessionUpdate(SessionId, 'agent_message_chunk', 'ACP connection OK'));
        SendLine(BuildSessionUpdate(SessionId, 'usage_update'));
        SendLine(BuildPromptResponse(Id, 'end_turn'));
      end;
    end;
  finally
    Msg.Free;
  end;
end;

var
  i: Integer;
  Line: string;

begin
  try
    for i := 1 to ParamCount do
    begin
      var arg := ParamStr(i);
      if arg.StartsWith('--mode=') then
        GMode := arg.Substring(7)
      else if arg.StartsWith('--delay=') then
        GMode := 'no-response';
    end;

    while not GStop do
    begin
      if not ReadLine(Line) then
        Break;
      if Trim(Line) = '' then Continue;
      ProcessMessage(Line);
    end;
  except
    on E: Exception do
    begin
      WriteLn(ErrOutput, 'FakeAgent ERROR: ' + E.Message);
      ExitCode := 1;
    end;
  end;
end.
