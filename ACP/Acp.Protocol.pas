unit Acp.Protocol;

interface

uses
  System.SysUtils, System.Classes, System.JSON, System.Generics.Collections,
  Acp.Types, Acp.JsonUtils;

type
  TAcpAgentCapabilities = class
  private
    FLoadSession: Boolean;
    FPromptImage: Boolean;
    FPromptAudio: Boolean;
    FPromptEmbeddedContext: Boolean;
    FMcpHttp: Boolean;
    FMcpSse: Boolean;
    FSessionClose: Boolean;
    FSessionFork: Boolean;
    FSessionList: Boolean;
    FSessionResume: Boolean;
  public
    property LoadSession: Boolean read FLoadSession;
    property PromptImage: Boolean read FPromptImage;
    property PromptAudio: Boolean read FPromptAudio;
    property PromptEmbeddedContext: Boolean read FPromptEmbeddedContext;
    property McpHttp: Boolean read FMcpHttp;
    property McpSse: Boolean read FMcpSse;
    property SessionClose: Boolean read FSessionClose;
    property SessionFork: Boolean read FSessionFork;
    property SessionList: Boolean read FSessionList;
    property SessionResume: Boolean read FSessionResume;
  end;

  TAcpInitializeResult = class
  private
    FProtocolVersion: Integer;
    FAgentCapabilities: TAcpAgentCapabilities;
    FAgentName: string;
    FAgentVersion: string;
    FAuthMethodIds: TArray<string>;
  public
    constructor Create;
    destructor Destroy; override;
    property ProtocolVersion: Integer read FProtocolVersion;
    property AgentCapabilities: TAcpAgentCapabilities read FAgentCapabilities;
    property AgentName: string read FAgentName;
    property AgentVersion: string read FAgentVersion;
    property AuthMethodIds: TArray<string> read FAuthMethodIds;
  end;

  TAcpConfigOptionValue = record
    Value: string;
    Name: string;
    Description: string;
  end;

  TAcpSessionConfigOption = record
    Id: string;
    Name: string;
    Description: string;
    Category: string;
    OptionType: string;
    CurrentValue: string;
    Options: TArray<TAcpConfigOptionValue>;
  end;

  TAcpPromptResult = class
  private
    FStopReason: TStopReason;
    FInputTokens: Int64;
    FOutputTokens: Int64;
    FTotalTokens: Int64;
    FRawJson: TJSONObject;
  public
    constructor Create;
    destructor Destroy; override;
    property StopReason: TStopReason read FStopReason;
    property InputTokens: Int64 read FInputTokens;
    property OutputTokens: Int64 read FOutputTokens;
    property TotalTokens: Int64 read FTotalTokens;
    property RawJson: TJSONObject read FRawJson;
  end;

function ParseInitializeResult(const Json: TJSONObject): TAcpInitializeResult;
function ParsePromptResult(const Json: TJSONObject): TAcpPromptResult;
function ParseConfigOptions(const Json: TJSONObject): TArray<TAcpSessionConfigOption>;

implementation

function ParseInitializeResult(const Json: TJSONObject): TAcpInitializeResult;
var
  Caps: TJSONObject;
  PromptCaps: TJSONObject;
  McpCaps: TJSONObject;
  SessionCaps: TJSONObject;
  AgentInfo: TJSONObject;
  AuthArr: TJSONArray;
  i: Integer;
begin
  Result := TAcpInitializeResult.Create;

  var Pv: Int64;
  if TryGetInt(Json, 'protocolVersion', Pv) then
    Result.FProtocolVersion := Integer(Pv);

  if TryGetObject(Json, 'agentCapabilities', Caps) then
  begin
    TryGetBool(Caps, 'loadSession', Result.FAgentCapabilities.FLoadSession);

    if TryGetObject(Caps, 'promptCapabilities', PromptCaps) then
    begin
      TryGetBool(PromptCaps, 'image', Result.FAgentCapabilities.FPromptImage);
      TryGetBool(PromptCaps, 'audio', Result.FAgentCapabilities.FPromptAudio);
      TryGetBool(PromptCaps, 'embeddedContext', Result.FAgentCapabilities.FPromptEmbeddedContext);
    end;

    if TryGetObject(Caps, 'mcpCapabilities', McpCaps) then
    begin
      TryGetBool(McpCaps, 'http', Result.FAgentCapabilities.FMcpHttp);
      TryGetBool(McpCaps, 'sse', Result.FAgentCapabilities.FMcpSse);
    end;

    if TryGetObject(Caps, 'sessionCapabilities', SessionCaps) then
    begin
      Result.FAgentCapabilities.FSessionClose := Assigned(SessionCaps.FindValue('close'));
      Result.FAgentCapabilities.FSessionFork := Assigned(SessionCaps.FindValue('fork'));
      Result.FAgentCapabilities.FSessionList := Assigned(SessionCaps.FindValue('list'));
      Result.FAgentCapabilities.FSessionResume := Assigned(SessionCaps.FindValue('resume'));
    end;
  end;

  if TryGetObject(Json, 'agentInfo', AgentInfo) then
  begin
    TryGetString(AgentInfo, 'name', Result.FAgentName);
    TryGetString(AgentInfo, 'version', Result.FAgentVersion);
  end;

  if TryGetArray(Json, 'authMethods', AuthArr) then
  begin
    SetLength(Result.FAuthMethodIds, AuthArr.Count);
    for i := 0 to AuthArr.Count - 1 do
    begin
      var AuthObj: TJSONObject;
      if AuthArr.Items[i] is TJSONObject then
      begin
        AuthObj := AuthArr.Items[i] as TJSONObject;
        var IdVal: string;
        TryGetString(AuthObj, 'id', IdVal);
        Result.FAuthMethodIds[i] := IdVal;
      end;
    end;
  end;
end;

function ParsePromptResult(const Json: TJSONObject): TAcpPromptResult;
var
  SrStr: string;
  UsageObj: TJSONObject;
begin
  Result := TAcpPromptResult.Create;
  Result.FRawJson := Json.Clone as TJSONObject;

  if TryGetString(Json, 'stopReason', SrStr) then
    Result.FStopReason := StopReasonFromString(SrStr);

  if TryGetObject(Json, 'usage', UsageObj) then
  begin
    TryGetInt(UsageObj, 'inputTokens', Result.FInputTokens);
    TryGetInt(UsageObj, 'outputTokens', Result.FOutputTokens);
    TryGetInt(UsageObj, 'totalTokens', Result.FTotalTokens);
  end;
end;

function ParseConfigOptions(const Json: TJSONObject): TArray<TAcpSessionConfigOption>;
var
  Arr: TJSONArray;
  i, j: Integer;
  OptObj: TJSONObject;
  ValsArr: TJSONArray;
  ValObj: TJSONObject;
begin
  Result := nil;
  if not Assigned(Json) then Exit;
  if not TryGetArray(Json, 'configOptions', Arr) then Exit;
  SetLength(Result, Arr.Count);
  for i := 0 to Arr.Count - 1 do
  begin
    if not (Arr.Items[i] is TJSONObject) then Continue;
    OptObj := Arr.Items[i] as TJSONObject;
    TryGetString(OptObj, 'id', Result[i].Id);
    TryGetString(OptObj, 'name', Result[i].Name);
    TryGetString(OptObj, 'description', Result[i].Description);
    TryGetString(OptObj, 'category', Result[i].Category);
    TryGetString(OptObj, 'type', Result[i].OptionType);
    TryGetString(OptObj, 'currentValue', Result[i].CurrentValue);
    if TryGetArray(OptObj, 'options', ValsArr) then
    begin
      SetLength(Result[i].Options, ValsArr.Count);
      for j := 0 to ValsArr.Count - 1 do
      begin
        if not (ValsArr.Items[j] is TJSONObject) then Continue;
        ValObj := ValsArr.Items[j] as TJSONObject;
        TryGetString(ValObj, 'value', Result[i].Options[j].Value);
        TryGetString(ValObj, 'name', Result[i].Options[j].Name);
        TryGetString(ValObj, 'description', Result[i].Options[j].Description);
      end;
    end;
  end;
end;

{ TAcpInitializeResult }

constructor TAcpInitializeResult.Create;
begin
  inherited;
  FAgentCapabilities := TAcpAgentCapabilities.Create;
end;

destructor TAcpInitializeResult.Destroy;
begin
  FAgentCapabilities.Free;
  inherited;
end;

{ TAcpPromptResult }

constructor TAcpPromptResult.Create;
begin
  inherited;
  FStopReason := srUnknown;
end;

destructor TAcpPromptResult.Destroy;
begin
  FRawJson.Free;
  inherited;
end;

end.
