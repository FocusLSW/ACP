unit Acp.Types;

interface

uses
  System.SysUtils, System.Classes, System.JSON;

type
  TJsonRpcIdType = (idInteger, idString);

  TAcpProtocolVersion = type Integer;

  TAcpAgentState = (
    aasStopped,
    aasStarting,
    aasInitializing,
    aasReady,
    aasBusy,
    aasStopping,
    aasFailed
  );

  TAcpSessionState = (
    assCreated,
    assReady,
    assRunning,
    assCancelling,
    assIdle,
    assFailed,
    assClosed
  );

  TSessionUpdateKind = (
    sukAgentMessageChunk,
    sukUserMessageChunk,
    sukThoughtChunk,
    sukToolCall,
    sukToolCallUpdate,
    sukPlan,
    sukUsageUpdate,
    sukAvailableCommandsUpdate,
    sukCurrentModeUpdate,
    sukSessionInfoUpdate,
    sukConfigOptionUpdate,
    sukUnknown
  );

  TStopReason = (
    srEndTurn,
    srMaxTokens,
    srMaxTurnRequests,
    srRefusal,
    srCancelled,
    srUnknown
  );

  TToolCallStatus = (
    tcsPending,
    tcsInProgress,
    tcsCompleted,
    tcsFailed,
    tcsCancelled
  );

  TToolCallKind = (
    tckRead,
    tckEdit,
    tckDelete,
    tckMove,
    tckSearch,
    tckExecute,
    tckThink,
    tckFetch,
    tckOther
  );

  TPermissionOptionKind = (
    pokAllowOnce,
    pokAllowAlways,
    pokRejectOnce,
    pokRejectAlways
  );

  TPermissionOutcome = (
    poSelected,
    poCancelled
  );

  { Permission modes that govern what the client will auto-approve when the agent
    asks for permission to run a tool. The mode is enforced by the permission
    policy, not by relying on the prompt content. }
  TAcpPermissionMode = (
    pmReadOnly,
    pmWorkspaceWrite,
    pmFullAccess
  );

  TAcpMessageDirection = (mdClientToAgent, mdAgentToClient);

  TAcpRawMessageEvent = reference to procedure(
    Direction: TAcpMessageDirection;
    const Timestamp: TDateTime;
    const RawJson: string);

  TAcpEventCallback = reference to procedure(const EventJson: TJSONObject);

function AgentStateToString(const State: TAcpAgentState): string;
function SessionStateToString(const State: TAcpSessionState): string;
function StopReasonToString(const Reason: TStopReason): string;
function StopReasonFromString(const S: string): TStopReason;
function SessionUpdateKindToString(const Kind: TSessionUpdateKind): string;
function SessionUpdateKindFromString(const S: string): TSessionUpdateKind;
function ToolCallStatusFromString(const S: string): TToolCallStatus;
function ToolCallKindFromString(const S: string): TToolCallKind;
function PermissionModeToString(const Mode: TAcpPermissionMode): string;
function PermissionModeFromString(const S: string): TAcpPermissionMode;

implementation

function AgentStateToString(const State: TAcpAgentState): string;
begin
  case State of
    aasStopped: Result := 'Stopped';
    aasStarting: Result := 'Starting';
    aasInitializing: Result := 'Initializing';
    aasReady: Result := 'Ready';
    aasBusy: Result := 'Busy';
    aasStopping: Result := 'Stopping';
    aasFailed: Result := 'Failed';
  else
    Result := 'Unknown';
  end;
end;

function SessionStateToString(const State: TAcpSessionState): string;
begin
  case State of
    assCreated: Result := 'Created';
    assReady: Result := 'Ready';
    assRunning: Result := 'Running';
    assCancelling: Result := 'Cancelling';
    assIdle: Result := 'Idle';
    assFailed: Result := 'Failed';
    assClosed: Result := 'Closed';
  else
    Result := 'Unknown';
  end;
end;

function StopReasonToString(const Reason: TStopReason): string;
begin
  case Reason of
    srEndTurn: Result := 'end_turn';
    srMaxTokens: Result := 'max_tokens';
    srMaxTurnRequests: Result := 'max_turn_requests';
    srRefusal: Result := 'refusal';
    srCancelled: Result := 'cancelled';
  else
    Result := 'unknown';
  end;
end;

function StopReasonFromString(const S: string): TStopReason;
begin
  if S = 'end_turn' then Result := srEndTurn
  else if S = 'max_tokens' then Result := srMaxTokens
  else if S = 'max_turn_requests' then Result := srMaxTurnRequests
  else if S = 'refusal' then Result := srRefusal
  else if S = 'cancelled' then Result := srCancelled
  else Result := srUnknown;
end;

function SessionUpdateKindToString(const Kind: TSessionUpdateKind): string;
begin
  case Kind of
    sukAgentMessageChunk: Result := 'agent_message_chunk';
    sukUserMessageChunk: Result := 'user_message_chunk';
    sukThoughtChunk: Result := 'agent_thought_chunk';
    sukToolCall: Result := 'tool_call';
    sukToolCallUpdate: Result := 'tool_call_update';
    sukPlan: Result := 'plan';
    sukUsageUpdate: Result := 'usage_update';
    sukAvailableCommandsUpdate: Result := 'available_commands_update';
    sukCurrentModeUpdate: Result := 'current_mode_update';
    sukSessionInfoUpdate: Result := 'session_info_update';
    sukConfigOptionUpdate: Result := 'config_option_update';
  else
    Result := 'unknown';
  end;
end;

function SessionUpdateKindFromString(const S: string): TSessionUpdateKind;
begin
  if S = 'agent_message_chunk' then Result := sukAgentMessageChunk
  else if S = 'user_message_chunk' then Result := sukUserMessageChunk
  else if S = 'agent_thought_chunk' then Result := sukThoughtChunk
  else if S = 'thought_chunk' then Result := sukThoughtChunk
  else if S = 'tool_call' then Result := sukToolCall
  else if S = 'tool_call_update' then Result := sukToolCallUpdate
  else if S = 'plan' then Result := sukPlan
  else if S = 'usage_update' then Result := sukUsageUpdate
  else if S = 'available_commands_update' then Result := sukAvailableCommandsUpdate
  else if S = 'current_mode_update' then Result := sukCurrentModeUpdate
  else if S = 'session_info_update' then Result := sukSessionInfoUpdate
  else if S = 'config_option_update' then Result := sukConfigOptionUpdate
  else Result := sukUnknown;
end;

function ToolCallStatusFromString(const S: string): TToolCallStatus;
begin
  if S = 'pending' then Result := tcsPending
  else if S = 'in_progress' then Result := tcsInProgress
  else if S = 'completed' then Result := tcsCompleted
  else if S = 'failed' then Result := tcsFailed
  else if S = 'cancelled' then Result := tcsCancelled
  else Result := tcsPending;
end;

function ToolCallKindFromString(const S: string): TToolCallKind;
begin
  if S = 'read' then Result := tckRead
  else if S = 'edit' then Result := tckEdit
  else if S = 'delete' then Result := tckDelete
  else if S = 'move' then Result := tckMove
  else if S = 'search' then Result := tckSearch
  else if S = 'execute' then Result := tckExecute
  else if S = 'think' then Result := tckThink
  else if S = 'fetch' then Result := tckFetch
  else Result := tckOther;
end;

function PermissionModeToString(const Mode: TAcpPermissionMode): string;
begin
  case Mode of
    pmReadOnly: Result := 'ReadOnly';
    pmWorkspaceWrite: Result := 'WorkspaceWrite';
    pmFullAccess: Result := 'FullAccess';
  else
    Result := 'Unknown';
  end;
end;

function PermissionModeFromString(const S: string): TAcpPermissionMode;
begin
  if SameText(S, 'ReadOnly') or SameText(S, 'read-only') or SameText(S, 'ro') then
    Result := pmReadOnly
  else if SameText(S, 'WorkspaceWrite') or SameText(S, 'workspace-write') or SameText(S, 'ws') then
    Result := pmWorkspaceWrite
  else if SameText(S, 'FullAccess') or SameText(S, 'full-access') or SameText(S, 'full') then
    Result := pmFullAccess
  else
    Result := pmFullAccess;
end;

end.
