unit Acp.Events;

interface

uses
  System.SysUtils, System.Classes, System.JSON, Acp.Types, Acp.JsonUtils,
  Acp.Protocol;

type
  TAcpEventKind = (
    aekAgentMessageChunk,
    aekUserMessageChunk,
    aekThoughtChunk,
    aekToolCall,
    aekToolCallUpdate,
    aekPlan,
    aekUsageUpdate,
    aekAvailableCommandsUpdate,
    aekCurrentModeUpdate,
    aekSessionInfoUpdate,
    aekConfigOptionUpdate,
    aekUnknown
  );

  TAcpEvent = class
  private
    FKind: TAcpEventKind;
    FRawJson: TJSONObject;
  public
    constructor Create(Kind: TAcpEventKind; RawJson: TJSONObject);
    destructor Destroy; override;
    property Kind: TAcpEventKind read FKind;
    property RawJson: TJSONObject read FRawJson;
  end;

  TAcpAgentMessageEvent = class(TAcpEvent)
  private
    FMessageId: string;
    FText: string;
  public
    property MessageId: string read FMessageId;
    property Text: string read FText;
  end;

  TAcpToolCallEvent = class(TAcpEvent)
  private
    FToolCallId: string;
    FTitle: string;
    FKind: TToolCallKind;
    FStatus: TToolCallStatus;
  public
    property ToolCallId: string read FToolCallId;
    property Title: string read FTitle;
    property ToolKind: TToolCallKind read FKind;
    property Status: TToolCallStatus read FStatus;
  end;

  TAcpUsageUpdateEvent = class(TAcpEvent)
  private
    FUsed: Int64;
    FSize: Int64;
    FCostAmount: Double;
    FCostCurrency: string;
  public
    property Used: Int64 read FUsed;
    property Size: Int64 read FSize;
    property CostAmount: Double read FCostAmount;
    property CostCurrency: string read FCostCurrency;
  end;

  TAcpPlanEvent = class(TAcpEvent);

  TAcpConfigOptionUpdateEvent = class(TAcpEvent)
  private
    FConfigOptions: TArray<TAcpSessionConfigOption>;
  public
    property ConfigOptions: TArray<TAcpSessionConfigOption> read FConfigOptions;
  end;

  TAcpUnknownEvent = class(TAcpEvent);

  TAcpEventCallback = reference to procedure(const Event: TAcpEvent);

function ParseSessionUpdate(const Update: TJSONObject; out Event: TAcpEvent): Boolean;

{ Stable, human-readable name for an event kind. Used by clients to render
  events instead of opaque ordinal numbers. }
function AcpEventKindToString(Kind: TAcpEventKind): string;

{ Short diagnostic summary of an event (one line). For unknown events the
  raw payload (truncated) is included so nothing is silently dropped. }
function DescribeAcpEvent(const Event: TAcpEvent): string;

implementation

function ParseSessionUpdate(const Update: TJSONObject; out Event: TAcpEvent): Boolean;
var
  KindStr: string;
  Kind: TSessionUpdateKind;
  MsgEvent: TAcpAgentMessageEvent;
  ToolEvent: TAcpToolCallEvent;
  UsageEvent: TAcpUsageUpdateEvent;
  ContentObj: TJSONObject;
  TextVal: string;
begin
  Result := False;
  Event := nil;
  if not Assigned(Update) then Exit;

  if not TryGetString(Update, 'sessionUpdate', KindStr) then Exit;
  Kind := SessionUpdateKindFromString(KindStr);

  { Clone the raw JSON for the event }
  var RawClone := Update.Clone as TJSONObject;

  case Kind of
    sukAgentMessageChunk:
      begin
        Event := TAcpAgentMessageEvent.Create(aekAgentMessageChunk, RawClone);
        TryGetString(Update, 'messageId', TAcpAgentMessageEvent(Event).FMessageId);
        if TryGetObject(Update, 'content', ContentObj) then
        begin
          if TryGetString(ContentObj, 'text', TextVal) then
            TAcpAgentMessageEvent(Event).FText := TextVal;
        end;
      end;
    sukThoughtChunk:
      begin
        { thought_chunk has the same content.text shape as agent_message_chunk,
          so reuse TAcpAgentMessageEvent but tag it with aekThoughtChunk so
          consumers can distinguish reasoning from the agent's message. }
        Event := TAcpAgentMessageEvent.Create(aekThoughtChunk, RawClone);
        if TryGetObject(Update, 'content', ContentObj) then
        begin
          if TryGetString(ContentObj, 'text', TextVal) then
            TAcpAgentMessageEvent(Event).FText := TextVal;
        end;
      end;
    sukToolCall:
      begin
        Event := TAcpToolCallEvent.Create(aekToolCall, RawClone);
        TryGetString(Update, 'toolCallId', TAcpToolCallEvent(Event).FToolCallId);
        TryGetString(Update, 'title', TAcpToolCallEvent(Event).FTitle);
        var KindStr2: string;
        if TryGetString(Update, 'kind', KindStr2) then
          TAcpToolCallEvent(Event).FKind := ToolCallKindFromString(KindStr2);
        if TryGetString(Update, 'status', KindStr2) then
          TAcpToolCallEvent(Event).FStatus := ToolCallStatusFromString(KindStr2);
      end;
    sukToolCallUpdate:
      begin
        Event := TAcpToolCallEvent.Create(aekToolCallUpdate, RawClone);
        TryGetString(Update, 'toolCallId', TAcpToolCallEvent(Event).FToolCallId);
        var StatusStr: string;
        if TryGetString(Update, 'status', StatusStr) then
          TAcpToolCallEvent(Event).FStatus := ToolCallStatusFromString(StatusStr);
      end;
    sukUsageUpdate:
      begin
        Event := TAcpUsageUpdateEvent.Create(aekUsageUpdate, RawClone);
        TryGetInt(Update, 'used', TAcpUsageUpdateEvent(Event).FUsed);
        TryGetInt(Update, 'size', TAcpUsageUpdateEvent(Event).FSize);
        var CostObj: TJSONObject;
        if TryGetObject(Update, 'cost', CostObj) then
        begin
          TryGetFloat(CostObj, 'amount', TAcpUsageUpdateEvent(Event).FCostAmount);
          TryGetString(CostObj, 'currency', TAcpUsageUpdateEvent(Event).FCostCurrency);
        end;
      end;
    sukPlan:
      Event := TAcpPlanEvent.Create(aekPlan, RawClone);
    sukAvailableCommandsUpdate:
      Event := TAcpUnknownEvent.Create(aekAvailableCommandsUpdate, RawClone);
    sukCurrentModeUpdate:
      Event := TAcpUnknownEvent.Create(aekCurrentModeUpdate, RawClone);
    sukSessionInfoUpdate:
      Event := TAcpUnknownEvent.Create(aekSessionInfoUpdate, RawClone);
    sukConfigOptionUpdate:
      begin
        Event := TAcpConfigOptionUpdateEvent.Create(aekConfigOptionUpdate, RawClone);
        TAcpConfigOptionUpdateEvent(Event).FConfigOptions := ParseConfigOptions(Update);
      end;
  else
    Event := TAcpUnknownEvent.Create(aekUnknown, RawClone);
  end;

  Result := Assigned(Event);
end;

{ TAcpEvent }

constructor TAcpEvent.Create(Kind: TAcpEventKind; RawJson: TJSONObject);
begin
  inherited Create;
  FKind := Kind;
  FRawJson := RawJson;
end;

destructor TAcpEvent.Destroy;
begin
  FRawJson.Free;
  inherited;
end;

function AcpEventKindToString(Kind: TAcpEventKind): string;
begin
  case Kind of
    aekAgentMessageChunk: Result := 'agent_message_chunk';
    aekUserMessageChunk: Result := 'user_message_chunk';
    aekThoughtChunk: Result := 'agent_thought_chunk';
    aekToolCall: Result := 'tool_call';
    aekToolCallUpdate: Result := 'tool_call_update';
    aekPlan: Result := 'plan';
    aekUsageUpdate: Result := 'usage_update';
    aekAvailableCommandsUpdate: Result := 'available_commands_update';
    aekCurrentModeUpdate: Result := 'current_mode_update';
    aekSessionInfoUpdate: Result := 'session_info_update';
    aekConfigOptionUpdate: Result := 'config_option_update';
    aekUnknown: Result := 'unknown';
  else
    Result := 'event_' + IntToStr(Ord(Kind));
  end;
end;

function DescribeAcpEvent(const Event: TAcpEvent): string;
var
  Raw: string;
begin
  if not Assigned(Event) then
    Exit('event=nil');

  case Event.Kind of
    aekAgentMessageChunk:
      Exit('agent_message_chunk "' +
        Copy((Event as TAcpAgentMessageEvent).Text, 1, 60) + '"');
    aekUserMessageChunk:
      Exit('user_message_chunk');
    aekThoughtChunk:
      Exit('agent_thought_chunk "' +
        Copy((Event as TAcpAgentMessageEvent).Text, 1, 60) + '"');
    aekToolCall:
      begin
        var TE := Event as TAcpToolCallEvent;
        Exit('tool_call title="' + TE.Title + '" kind=' + IntToStr(Ord(TE.ToolKind)) +
          ' status=' + IntToStr(Ord(TE.Status)) + ' id=' + TE.ToolCallId);
      end;
    aekToolCallUpdate:
      begin
        var TE := Event as TAcpToolCallEvent;
        Exit('tool_call_update id=' + TE.ToolCallId + ' status=' + IntToStr(Ord(TE.Status)));
      end;
    aekPlan:
      Exit('plan');
    aekUsageUpdate:
      begin
        var UE := Event as TAcpUsageUpdateEvent;
        Exit('usage_update used=' + IntToStr(UE.Used) + ' size=' + IntToStr(UE.Size));
      end;
    aekAvailableCommandsUpdate:
      Exit('available_commands_update');
    aekCurrentModeUpdate:
      Exit('current_mode_update');
    aekSessionInfoUpdate:
      Exit('session_info_update');
    aekConfigOptionUpdate:
      begin
        var COpts := (Event as TAcpConfigOptionUpdateEvent).ConfigOptions;
        if Length(COpts) > 0 then
          Exit('config_option_update count=' + IntToStr(Length(COpts)))
        else
          Exit('config_option_update (empty)');
      end;
  else
    begin
      { Unknown event: keep the kind name and a truncated raw payload so the
        diagnostic information is preserved instead of being silently dropped. }
      if Assigned(Event.RawJson) then
        Raw := Copy(Event.RawJson.ToJSON, 1, 200)
      else
        Raw := '';
      Exit('unknown_event kind=' + AcpEventKindToString(Event.Kind) +
        ' raw=' + Raw);
    end;
  end;
end;

end.
