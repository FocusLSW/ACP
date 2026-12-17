unit Acp.Test.ScriptEngine;

{
  Acp.Test.ScriptEngine - interpreter for FakeAgent v2 scenario scripts.

  Used by Tests\FakeAgentV2.dpr (the agent runs as a child process and talks
  newline-delimited JSON-RPC on stdin/stdout). The script format is
  documented in tools/fakeagent/acpscript.py.

  Design notes
  - The step list runs on the calling thread. A reader thread reads stdin
    line by line (UTF-8, LF terminated, a trailing CR is dropped), answers
    the default requests (initialize, session/new, unknown requests,
    session/cancel) and queues scripted requests/notifications in an inbox.
  - Everything written to stdout goes through WriteSegments: raw bytes,
    written with WriteFile on the OS handle (no RTL text buffering), under
    FWriteLock so that a write_plan (including its delays) is never
    interleaved with an automatic reply.
  - Lock order: FWriteLock -> FLock -> FTranscriptLock. Never take
    FWriteLock while holding FLock.
  - JSON ownership: every TJSONValue returned by Render, JsonPathGet clones,
    MakeInitializeResult, etc. is owned by the caller. SendReply takes
    ownership of its ResultV/ErrorV arguments. Inbox messages and client
    responses are owned by the engine until it is destroyed; pointers to
    them stay valid for the engine's lifetime.
  - Messages are serialised with JsonCanonical (compact, document key order,
    raw UTF-8, same escapes as Python's json.dumps(ensure_ascii=False)) so
    that write_plan.split_at byte offsets computed on Linux are exact.

  Ops not implemented: spawn, stop_reading, crash how=stack_overflow. A
  script that uses them is rejected at load time (exit code 4).
}

interface

uses
  System.SysUtils, System.Classes, System.JSON, System.SyncObjs,
  System.Generics.Collections, Winapi.Windows;

const
  EXIT_SCRIPT_OK = 0;
  EXIT_SCRIPT_BAD = 2;
  EXIT_SCRIPT_STEP_FAILED = 3;
  EXIT_SCRIPT_NOT_IMPLEMENTED = 4;
  EXIT_SCRIPT_CRASH_TERMINATE = 99;
  EXIT_SCRIPT_INTERNAL = 70;

type
  EScriptError = class(Exception);
  EScriptNotImplemented = class(EScriptError);

  EScriptExit = class(Exception)
  private
    FCode: Integer;
  public
    constructor Create(ACode: Integer);
    property Code: Integer read FCode;
  end;

  TSplitMix64 = record
    State: UInt64;
    procedure Init(Seed: UInt64);
    function Next: UInt64;
    function Below(N: UInt64): UInt64;
  end;

  TInboxItem = class
  public
    Msg: TJSONObject;
    Method: string;
    Used: Boolean;
    destructor Destroy; override;
  end;

  TScriptEngine = class
  private
    FScript: TJSONObject;
    FSteps: TJSONArray;
    FDefaults: TJSONObject;
    FScriptDir: string;
    FSidGen: TSplitMix64;
    FMiscGen: TSplitMix64;
    FFirstSid: string;
    FSessionCount: Integer;
    FVars: TObjectDictionary<string, TJSONValue>;
    FScripted: TDictionary<string, Boolean>;
    FLock: TCriticalSection;
    FWriteLock: TCriticalSection;
    FTranscriptLock: TCriticalSection;
    FEvent: TEvent;
    FInbox: TObjectList<TInboxItem>;
    FOpen: TDictionary<string, string>;
    FReplied: TDictionary<string, Boolean>;
    FLastReply: TDictionary<string, TBytes>;
    FResponses: TObjectDictionary<string, TJSONObject>;
    FHeld: TDictionary<string, TArray<TJSONObject>>;
    FEof: Boolean;
    FStdoutClosed: Boolean;
    FNextRequestId: Int64;
    FStartTick: UInt64;
    FIn: THandle;
    FOut: THandle;
    FErr: THandle;
    FTranscript: THandle;
    FReader: TThread;

    { defaults }
    function DefaultStr(const Name, Def: string): string;
    function MakeInitializeResult: TJSONObject;

    { variables and templates }
    procedure SetVar(const Name: string; Value: TJSONValue);
    function LookupValue(const Name: string): TJSONValue;
    function RenderString(const S: string): TJSONValue;
    procedure CaptureInto(const Spec: TJSONValue; const Root: TJSONValue);

    { transcript }
    function NewRec(const Dir, StepLabel: string): TJSONObject;
    procedure Tr(Rec: TJSONObject);
    procedure TrInfo(const StepLabel, Event: string; const Key: string = '';
      Value: TJSONValue = nil);
    procedure AddBytesFields(Rec: TJSONObject; const Data: TBytes);

    { output }
    procedure WriteSegments(const Segs: TArray<TBytes>; const StepLabel: string;
      DelayMs: Integer);
    procedure SendMessage(const Msg: TJSONValue; const StepLabel: string);
    procedure SendReply(const IdV: TJSONValue; ResultV, ErrorV: TJSONValue;
      Force: Boolean; const StepLabel: string);
    procedure WriteStdErr(const S: string);

    { input (called on the reader thread) }
    procedure HandleInboundLine(const Raw: TBytes);
    procedure OnRequest(Msg: TJSONObject);
    procedure OnNotification(Msg: TJSONObject);
    procedure OnResponse(Msg: TJSONObject);
    procedure MarkEof;

    { steps }
    function Take(const Method: string; const Subset: TJSONValue;
      TimeoutMs: Int64; out Item: TInboxItem; out Why: string): Boolean;
    procedure Fail(const St: TJSONObject; const StepLabel, Check, Reason: string;
      Expected: TJSONValue);
    procedure RunSteps(const Steps: TJSONArray; const Prefix: string);
    procedure RunStep(const St: TJSONObject; const StepLabel, ChildPrefix: string);
    procedure DoExpect(const St: TJSONObject; const StepLabel: string);
    procedure DoHold(const St: TJSONObject; const StepLabel: string);
    procedure DoRelease(const St: TJSONObject; const StepLabel: string);
    procedure DoReply(const St: TJSONObject; const StepLabel: string);
    procedure DoDuplicateReply(const St: TJSONObject; const StepLabel: string);
    procedure DoRequest(const St: TJSONObject; const StepLabel: string);
    procedure AwaitResponse(const StepLabel: string; const IdV: TJSONValue;
      const Aw: TJSONObject);
    procedure DoWritePlan(const St: TJSONObject; const StepLabel: string);
    procedure DoSendFixture(const St: TJSONObject; const StepLabel: string);
    procedure DoStdErr(const St: TJSONObject; const StepLabel: string);
    procedure DoCrash(const St: TJSONObject; const StepLabel: string);
  public
    { Takes ownership of Script. Handles are not closed by the engine except
      by the close_stdout op. TranscriptPath may be empty. }
    constructor Create(Script: TJSONObject; const ScriptDir: string; Seed: UInt64;
      const TranscriptPath: string; InHandle, OutHandle, ErrHandle: THandle);
    destructor Destroy; override;
    { --var NAME=VALUE (stored as a JSON string). }
    procedure SetStringVar(const Name, Value: string);
    { Runs the steps and returns the process exit code. }
    function Run: Integer;
  end;

{ Pure helpers (exposed for unit tests). }
function SessionIdFor(Seed: UInt64; Index: Integer): string;
function Hex16(V: UInt64): string;
function JsonCanonical(const V: TJSONValue): string;
function JsonCanonicalBytes(const V: TJSONValue): TBytes;
function JsonIsSubset(const Pattern, Actual: TJSONValue): Boolean;
function JsonObjGet(const Obj: TJSONObject; const Name: string): TJSONValue;
function JsonPathGet(const Root: TJSONValue; const Path: string): TJSONValue;
function JsonIdKey(const V: TJSONValue): string;
function ComputePlanSegments(const Messages: TArray<TBytes>;
  const Step: TJSONObject): TArray<TBytes>;
function RenderWithVars(const Template: TJSONValue;
  const Vars: TObjectDictionary<string, TJSONValue>): TJSONValue;
procedure CheckScript(const Script: TJSONObject);
function LoadScriptFile(const FileName: string): TJSONObject;

{ Entry point of FakeAgentV2.exe: parses ParamStr, runs the script and
  returns the exit code. }
function RunFakeAgentV2: Integer;

implementation

uses
  System.IOUtils, System.NetEncoding;

const
  TRANSCRIPT_B64_LIMIT = 65536;
  TRANSCRIPT_B64_HEAD = 4096;
  LF_BYTE: Byte = 10;

function CancelSynchronousIo(hThread: THandle): BOOL; stdcall;
  external kernel32 name 'CancelSynchronousIo';

type
  TScriptReaderThread = class(TThread)
  private
    FEngine: TScriptEngine;
  protected
    procedure Execute; override;
  public
    constructor Create(Engine: TScriptEngine);
  end;

{ ---------------------------------------------------------------------- }
{ small helpers                                                           }
{ ---------------------------------------------------------------------- }

function BytesOf(const S: string): TBytes;
begin
  Result := TEncoding.UTF8.GetBytes(S);
end;

function WithLf(const B: TBytes): TBytes;
begin
  SetLength(Result, Length(B) + 1);
  if Length(B) > 0 then
    Move(B[0], Result[0], Length(B));
  Result[Length(B)] := LF_BYTE;
end;

function WriteAll(H: THandle; const Data: TBytes): Boolean;
var
  Off: Integer;
  Written: DWORD;
begin
  Result := True;
  Off := 0;
  while Off < Length(Data) do
  begin
    Written := 0;
    if not WriteFile(H, Data[Off], DWORD(Length(Data) - Off), Written, nil) then
      Exit(False);
    if Written = 0 then
      Exit(False);
    Inc(Off, Integer(Written));
  end;
end;

function B64Encode(const Data: TBytes): string;
var
  Enc: TBase64Encoding;
begin
  if Length(Data) = 0 then
    Exit('');
  Enc := TBase64Encoding.Create(0);
  try
    Result := Enc.EncodeBytesToString(Data);
  finally
    Enc.Free;
  end;
end;

function B64Decode(const S: string): TBytes;
var
  Enc: TBase64Encoding;
begin
  Enc := TBase64Encoding.Create(0);
  try
    Result := Enc.DecodeStringToBytes(S);
  finally
    Enc.Free;
  end;
end;

function JsonObjGet(const Obj: TJSONObject; const Name: string): TJSONValue;
var
  I: Integer;
  P: TJSONPair;
begin
  Result := nil;
  if Obj = nil then
    Exit;
  for I := 0 to Obj.Count - 1 do
  begin
    P := Obj.Pairs[I];
    if P.JsonString.Value = Name then
      Exit(P.JsonValue);
  end;
end;

function IsJsonStringValue(const V: TJSONValue): Boolean;
begin
  Result := (V is TJSONString) and not (V is TJSONNumber);
end;

function StepStr(const St: TJSONObject; const Name, Def: string): string;
var
  V: TJSONValue;
begin
  V := JsonObjGet(St, Name);
  if IsJsonStringValue(V) then
    Result := TJSONString(V).Value
  else
    Result := Def;
end;

function StepInt(const St: TJSONObject; const Name: string; Def: Int64): Int64;
var
  V: TJSONValue;
begin
  V := JsonObjGet(St, Name);
  if V is TJSONNumber then
    Result := TJSONNumber(V).AsInt64
  else
    Result := Def;
end;

function StepBool(const St: TJSONObject; const Name: string; Def: Boolean): Boolean;
var
  V: TJSONValue;
begin
  V := JsonObjGet(St, Name);
  if V is TJSONBool then
    Result := TJSONBool(V).AsBoolean
  else
    Result := Def;
end;

function StepHas(const St: TJSONObject; const Name: string): Boolean;
begin
  Result := JsonObjGet(St, Name) <> nil;
end;

function CloneOrNull(const V: TJSONValue): TJSONValue;
begin
  if V = nil then
    Result := TJSONNull.Create
  else
    Result := V.Clone as TJSONValue;
end;

{ ---------------------------------------------------------------------- }
{ splitmix64                                                              }
{ ---------------------------------------------------------------------- }

{$IFOPT Q+}{$DEFINE ACPSE_Q_WAS_ON}{$ENDIF}
{$IFOPT R+}{$DEFINE ACPSE_R_WAS_ON}{$ENDIF}
{$Q-}
{$R-}

function MkU64(Hi, Lo: Cardinal): UInt64;
begin
  Result := (UInt64(Hi) shl 32) or UInt64(Lo);
end;

procedure TSplitMix64.Init(Seed: UInt64);
begin
  State := Seed;
end;

function TSplitMix64.Next: UInt64;
var
  Z: UInt64;
begin
  State := State + MkU64($9E3779B9, $7F4A7C15);
  Z := State;
  Z := (Z xor (Z shr 30)) * MkU64($BF58476D, $1CE4E5B9);
  Z := (Z xor (Z shr 27)) * MkU64($94D049BB, $133111EB);
  Result := Z xor (Z shr 31);
end;

function TSplitMix64.Below(N: UInt64): UInt64;
begin
  if N = 0 then
    Result := 0
  else
    Result := Next mod N;
end;

function Hex16(V: UInt64): string;
const
  Digits: array[0..15] of Char = ('0', '1', '2', '3', '4', '5', '6', '7',
    '8', '9', 'a', 'b', 'c', 'd', 'e', 'f');
var
  I: Integer;
begin
  SetLength(Result, 16);
  for I := 0 to 15 do
    Result[16 - I] := Digits[Integer((V shr (I * 4)) and $F)];
end;

function MiscSeed(Seed: UInt64): UInt64;
begin
  Result := Seed xor UInt64($5DEECE66D);
end;

{$IFDEF ACPSE_Q_WAS_ON}{$Q+}{$ENDIF}
{$IFDEF ACPSE_R_WAS_ON}{$R+}{$ENDIF}

function SessionIdFor(Seed: UInt64; Index: Integer): string;
var
  G: TSplitMix64;
  V: UInt64;
  I: Integer;
begin
  G.Init(Seed);
  V := 0;
  for I := 1 to Index do
    V := G.Next;
  Result := 'sess_' + Hex16(V);
end;

{ ---------------------------------------------------------------------- }
{ canonical JSON                                                          }
{ ---------------------------------------------------------------------- }

function NeedsEscape(C: Char): Boolean; inline;
begin
  Result := (Ord(C) < 32) or (C = '"') or (C = '\');
end;

procedure AppendQuoted(SB: TStringBuilder; const S: string);
var
  I: Integer;
  C: Char;
  Plain: Boolean;
begin
  Plain := True;
  for I := 1 to Length(S) do
    if NeedsEscape(S[I]) then
    begin
      Plain := False;
      Break;
    end;
  SB.Append('"');
  if Plain then
    SB.Append(S)
  else
    for I := 1 to Length(S) do
    begin
      C := S[I];
      case C of
        '"': SB.Append('\"');
        '\': SB.Append('\\');
        #8: SB.Append('\b');
        #9: SB.Append('\t');
        #10: SB.Append('\n');
        #12: SB.Append('\f');
        #13: SB.Append('\r');
      else
        if Ord(C) < 32 then
          SB.Append('\u').Append(LowerCase(IntToHex(Ord(C), 4)))
        else
          SB.Append(C);
      end;
    end;
  SB.Append('"');
end;

procedure AppendCanonical(SB: TStringBuilder; const V: TJSONValue);
var
  I: Integer;
  Obj: TJSONObject;
  Arr: TJSONArray;
begin
  if V = nil then
    SB.Append('null')
  else if V is TJSONObject then
  begin
    Obj := TJSONObject(V);
    SB.Append('{');
    for I := 0 to Obj.Count - 1 do
    begin
      if I > 0 then
        SB.Append(',');
      AppendQuoted(SB, Obj.Pairs[I].JsonString.Value);
      SB.Append(':');
      AppendCanonical(SB, Obj.Pairs[I].JsonValue);
    end;
    SB.Append('}');
  end
  else if V is TJSONArray then
  begin
    Arr := TJSONArray(V);
    SB.Append('[');
    for I := 0 to Arr.Count - 1 do
    begin
      if I > 0 then
        SB.Append(',');
      AppendCanonical(SB, Arr.Items[I]);
    end;
    SB.Append(']');
  end
  else if V is TJSONNumber then
    SB.Append(TJSONNumber(V).ToJSON)
  else if V is TJSONString then
    AppendQuoted(SB, TJSONString(V).Value)
  else if V is TJSONBool then
  begin
    if TJSONBool(V).AsBoolean then
      SB.Append('true')
    else
      SB.Append('false');
  end
  else if V is TJSONNull then
    SB.Append('null')
  else
    SB.Append(V.ToJSON);
end;

function JsonCanonical(const V: TJSONValue): string;
var
  SB: TStringBuilder;
begin
  SB := TStringBuilder.Create;
  try
    AppendCanonical(SB, V);
    Result := SB.ToString;
  finally
    SB.Free;
  end;
end;

function JsonCanonicalBytes(const V: TJSONValue): TBytes;
begin
  Result := BytesOf(JsonCanonical(V));
end;

{ ---------------------------------------------------------------------- }
{ subset match, JSONPath, ids                                             }
{ ---------------------------------------------------------------------- }

function JsonIsSubset(const Pattern, Actual: TJSONValue): Boolean;
var
  I: Integer;
  P: TJSONObject;
  PA, AA: TJSONArray;
  AV: TJSONValue;
begin
  Result := False;
  if (Pattern = nil) or (Actual = nil) then
    Exit((Pattern = nil) and (Actual = nil));
  if Pattern is TJSONObject then
  begin
    if not (Actual is TJSONObject) then
      Exit;
    P := TJSONObject(Pattern);
    for I := 0 to P.Count - 1 do
    begin
      AV := JsonObjGet(TJSONObject(Actual), P.Pairs[I].JsonString.Value);
      if (AV = nil) or not JsonIsSubset(P.Pairs[I].JsonValue, AV) then
        Exit;
    end;
    Result := True;
  end
  else if Pattern is TJSONArray then
  begin
    if not (Actual is TJSONArray) then
      Exit;
    PA := TJSONArray(Pattern);
    AA := TJSONArray(Actual);
    if PA.Count <> AA.Count then
      Exit;
    for I := 0 to PA.Count - 1 do
      if not JsonIsSubset(PA.Items[I], AA.Items[I]) then
        Exit;
    Result := True;
  end
  else if Pattern is TJSONNumber then
    Result := (Actual is TJSONNumber) and
      (TJSONNumber(Pattern).AsDouble = TJSONNumber(Actual).AsDouble)
  else if Pattern is TJSONString then
    Result := IsJsonStringValue(Actual) and
      (TJSONString(Pattern).Value = TJSONString(Actual).Value)
  else if Pattern is TJSONBool then
    Result := (Actual is TJSONBool) and
      (TJSONBool(Pattern).AsBoolean = TJSONBool(Actual).AsBoolean)
  else if Pattern is TJSONNull then
    Result := Actual is TJSONNull
  else
    Result := JsonCanonical(Pattern) = JsonCanonical(Actual);
end;

function JsonPathGet(const Root: TJSONValue; const Path: string): TJSONValue;
var
  Ix, Start, Idx: Integer;
  Name: string;
  Cur: TJSONValue;
begin
  if (Length(Path) = 0) or (Path[1] <> '$') then
    raise EScriptError.Create('JSONPath must start with $: ' + Path);
  Cur := Root;
  Ix := 2;
  while Ix <= Length(Path) do
  begin
    if Path[Ix] = '.' then
    begin
      Inc(Ix);
      Start := Ix;
      while (Ix <= Length(Path)) and CharInSet(Path[Ix],
        ['A'..'Z', 'a'..'z', '0'..'9', '_', '-']) do
        Inc(Ix);
      if Ix = Start then
        raise EScriptError.Create('unsupported JSONPath: ' + Path);
      Name := Copy(Path, Start, Ix - Start);
      if not (Cur is TJSONObject) then
        Exit(nil);
      Cur := JsonObjGet(TJSONObject(Cur), Name);
      if Cur = nil then
        Exit(nil);
    end
    else if Path[Ix] = '[' then
    begin
      Inc(Ix);
      Start := Ix;
      while (Ix <= Length(Path)) and CharInSet(Path[Ix], ['0'..'9']) do
        Inc(Ix);
      if (Ix = Start) or (Ix > Length(Path)) or (Path[Ix] <> ']') then
        raise EScriptError.Create('unsupported JSONPath: ' + Path);
      Idx := StrToInt(Copy(Path, Start, Ix - Start));
      Inc(Ix);
      if not (Cur is TJSONArray) then
        Exit(nil);
      if Idx >= TJSONArray(Cur).Count then
        Exit(nil);
      Cur := TJSONArray(Cur).Items[Idx];
    end
    else
      raise EScriptError.Create('unsupported JSONPath: ' + Path);
  end;
  Result := Cur;
end;

function JsonIdKey(const V: TJSONValue): string;
begin
  if V is TJSONNumber then
    Result := 'i:' + IntToStr(TJSONNumber(V).AsInt64)
  else if V is TJSONString then
    Result := 's:' + TJSONString(V).Value
  else
    Result := '';
end;

{ ---------------------------------------------------------------------- }
{ templates                                                               }
{ ---------------------------------------------------------------------- }

type
  TLookupFunc = reference to function(const Name: string): TJSONValue;

function FillValue(const Name: string): string;
var
  P: Integer;
  CountStr, Text: string;
  N: Integer;
  SB: TStringBuilder;
  I: Integer;
begin
  { Name = 'fill:<count>:<text>' }
  P := Pos(':', Copy(Name, 6, MaxInt));
  if P = 0 then
    raise EScriptError.Create('bad fill placeholder: ${' + Name + '}');
  CountStr := Copy(Name, 6, P - 1);
  Text := Copy(Name, 6 + P, MaxInt);
  if (CountStr = '') or not TryStrToInt(CountStr, N) or (N < 0) then
    raise EScriptError.Create('bad fill placeholder: ${' + Name + '}');
  SB := TStringBuilder.Create(N * Length(Text) + 1);
  try
    for I := 1 to N do
      SB.Append(Text);
    Result := SB.ToString;
  finally
    SB.Free;
  end;
end;

function RenderStr(const S: string; const Lookup: TLookupFunc): TJSONValue;
var
  P, Q, I: Integer;
  Name: string;
  V: TJSONValue;
  SB: TStringBuilder;
begin
  { whole-string placeholder keeps the variable's JSON type }
  if (Length(S) > 3) and (Copy(S, 1, 2) = '${') and (S[Length(S)] = '}') and
     (Pos('}', S) = Length(S)) then
    Exit(Lookup(Copy(S, 3, Length(S) - 3)));

  if Pos('${', S) = 0 then
    Exit(TJSONString.Create(S));

  SB := TStringBuilder.Create;
  try
    I := 1;
    while I <= Length(S) do
    begin
      P := Pos('${', S, I);
      if P = 0 then
      begin
        SB.Append(Copy(S, I, MaxInt));
        Break;
      end;
      Q := Pos('}', S, P + 2);
      if Q = 0 then
      begin
        SB.Append(Copy(S, I, MaxInt));
        Break;
      end;
      SB.Append(Copy(S, I, P - I));
      Name := Copy(S, P + 2, Q - P - 2);
      V := Lookup(Name);
      try
        if IsJsonStringValue(V) then
          SB.Append(TJSONString(V).Value)
        else
          SB.Append(JsonCanonical(V));
      finally
        V.Free;
      end;
      I := Q + 1;
    end;
    Result := TJSONString.Create(SB.ToString);
  finally
    SB.Free;
  end;
end;

function RenderValue(const V: TJSONValue; const Lookup: TLookupFunc): TJSONValue;
var
  I: Integer;
  Src, Dst: TJSONObject;
  SrcA, DstA: TJSONArray;
begin
  if V = nil then
    Exit(TJSONNull.Create);
  if V is TJSONObject then
  begin
    Src := TJSONObject(V);
    Dst := TJSONObject.Create;
    try
      for I := 0 to Src.Count - 1 do
        Dst.AddPair(Src.Pairs[I].JsonString.Value,
          RenderValue(Src.Pairs[I].JsonValue, Lookup));
    except
      Dst.Free;
      raise;
    end;
    Result := Dst;
  end
  else if V is TJSONArray then
  begin
    SrcA := TJSONArray(V);
    DstA := TJSONArray.Create;
    try
      for I := 0 to SrcA.Count - 1 do
        DstA.AddElement(RenderValue(SrcA.Items[I], Lookup));
    except
      DstA.Free;
      raise;
    end;
    Result := DstA;
  end
  else if V is TJSONNumber then
    Result := V.Clone as TJSONValue
  else if V is TJSONString then
    Result := RenderStr(TJSONString(V).Value, Lookup)
  else
    Result := V.Clone as TJSONValue;
end;

function RenderWithVars(const Template: TJSONValue;
  const Vars: TObjectDictionary<string, TJSONValue>): TJSONValue;
var
  VarMap: TObjectDictionary<string, TJSONValue>;
begin
  VarMap := Vars;
  Result := RenderValue(Template,
    function(const Name: string): TJSONValue
    var
      Found: TJSONValue;
    begin
      if Copy(Name, 1, 5) = 'fill:' then
        Exit(TJSONString.Create(FillValue(Name)));
      if not VarMap.TryGetValue(Name, Found) then
        raise EScriptError.Create('undefined variable: ${' + Name + '}');
      Result := Found.Clone as TJSONValue;
    end);
end;

{ ---------------------------------------------------------------------- }
{ write_plan                                                              }
{ ---------------------------------------------------------------------- }

function LineEndingBytes(const Name: string): TBytes;
begin
  if Name = 'lf' then
    Result := TBytes.Create(10)
  else if Name = 'crlf' then
    Result := TBytes.Create(13, 10)
  else if Name = 'cr' then
    Result := TBytes.Create(13)
  else if Name = 'none' then
    SetLength(Result, 0)
  else
    raise EScriptError.Create('bad line_ending: ' + Name);
end;

function ComputePlanSegments(const Messages: TArray<TBytes>;
  const Step: TJSONObject): TArray<TBytes>;
var
  LE, Stream: TBytes;
  Join: string;
  Bounds: TList<Integer>;
  I, Off, Total, ChunkSize, Prev, Count: Integer;
  SplitV: TJSONValue;
  SplitA: TJSONArray;
begin
  LE := LineEndingBytes(StepStr(Step, 'line_ending', 'lf'));
  Join := StepStr(Step, 'join', 'separate');
  if (Join <> 'separate') and (Join <> 'sticky') then
    raise EScriptError.Create('bad join: ' + Join);

  Total := 0;
  for I := 0 to High(Messages) do
    Inc(Total, Length(Messages[I]) + Length(LE));
  SetLength(Stream, Total);

  Bounds := TList<Integer>.Create;
  try
    Off := 0;
    for I := 0 to High(Messages) do
    begin
      if Length(Messages[I]) > 0 then
        Move(Messages[I][0], Stream[Off], Length(Messages[I]));
      Inc(Off, Length(Messages[I]));
      if Length(LE) > 0 then
        Move(LE[0], Stream[Off], Length(LE));
      Inc(Off, Length(LE));
      if Join = 'separate' then
        Bounds.Add(Off);
    end;

    SplitV := JsonObjGet(Step, 'split_at');
    if SplitV <> nil then
    begin
      if not (SplitV is TJSONArray) then
        raise EScriptError.Create('split_at must be an array');
      SplitA := TJSONArray(SplitV);
      for I := 0 to SplitA.Count - 1 do
      begin
        if not (SplitA.Items[I] is TJSONNumber) then
          raise EScriptError.Create('split_at entries must be numbers');
        Off := TJSONNumber(SplitA.Items[I]).AsInt;
        if (Off <= 0) or (Off >= Total) then
          raise EScriptError.CreateFmt('split_at offset %d outside 1..%d', [Off, Total - 1]);
        Bounds.Add(Off);
      end;
    end;

    ChunkSize := Integer(StepInt(Step, 'chunk_size', 0));
    if ChunkSize > 0 then
    begin
      Off := ChunkSize;
      while Off < Total do
      begin
        Bounds.Add(Off);
        Inc(Off, ChunkSize);
      end;
    end;

    Bounds.Add(Total);
    Bounds.Sort;

    SetLength(Result, Bounds.Count);
    Count := 0;
    Prev := 0;
    for I := 0 to Bounds.Count - 1 do
    begin
      Off := Bounds[I];
      if (Off <= Prev) or (Off > Total) then
        Continue;
      Result[Count] := Copy(Stream, Prev, Off - Prev);
      Inc(Count);
      Prev := Off;
    end;
    SetLength(Result, Count);
  finally
    Bounds.Free;
  end;
end;

{ ---------------------------------------------------------------------- }
{ script loading and checks                                               }
{ ---------------------------------------------------------------------- }

function LoadScriptFile(const FileName: string): TJSONObject;
var
  Raw: TBytes;
  Start: Integer;
  Text: string;
  V: TJSONValue;
begin
  Raw := TFile.ReadAllBytes(FileName);
  Start := 0;
  if (Length(Raw) >= 3) and (Raw[0] = $EF) and (Raw[1] = $BB) and (Raw[2] = $BF) then
    Start := 3;
  Text := TEncoding.UTF8.GetString(Raw, Start, Length(Raw) - Start);
  V := TJSONObject.ParseJSONValue(Text, True);
  if not (V is TJSONObject) then
  begin
    V.Free;
    raise EScriptError.Create('script is not a JSON object: ' + FileName);
  end;
  Result := TJSONObject(V);
end;

procedure CheckSteps(const Steps: TJSONArray; const Prefix: string);
const
  Implemented: array[0..16] of string = ('expect', 'reply', 'send', 'request',
    'write_plan', 'send_raw', 'send_fixture', 'hold', 'release',
    'duplicate_reply', 'sleep_ms', 'stderr', 'close_stdout', 'exit', 'crash',
    'loop', 'mark');

  procedure Need(const St: TJSONObject; const Lbl, Op, Key: string);
  begin
    if not StepHas(St, Key) then
      raise EScriptError.CreateFmt('step %s (%s) needs "%s"', [Lbl, Op, Key]);
  end;

var
  I, K: Integer;
  St: TJSONObject;
  Op, Lbl, How: string;
  Known: Boolean;
  Sub: TJSONValue;
begin
  for I := 0 to Steps.Count - 1 do
  begin
    if not (Steps.Items[I] is TJSONObject) then
      raise EScriptError.CreateFmt('step #%s%d is not an object', [Prefix, I]);
    St := TJSONObject(Steps.Items[I]);
    Lbl := StepStr(St, 'id', '#' + Prefix + IntToStr(I));
    Op := StepStr(St, 'op', '');
    if (Op = 'spawn') or (Op = 'stop_reading') then
      raise EScriptNotImplemented.CreateFmt('op "%s" is not implemented (step %s)', [Op, Lbl]);
    Known := False;
    for K := Low(Implemented) to High(Implemented) do
      if Implemented[K] = Op then
        Known := True;
    if not Known then
      raise EScriptError.CreateFmt('unknown op "%s" (step %s)', [Op, Lbl]);
    if (Op = 'expect') or (Op = 'request') then
      Need(St, Lbl, Op, 'method')
    else if Op = 'reply' then
      Need(St, Lbl, Op, 'to')
    else if Op = 'send' then
      Need(St, Lbl, Op, 'message')
    else if Op = 'write_plan' then
      Need(St, Lbl, Op, 'messages')
    else if Op = 'send_fixture' then
      Need(St, Lbl, Op, 'path')
    else if Op = 'hold' then
    begin
      Need(St, Lbl, Op, 'method');
      Need(St, Lbl, Op, 'as');
    end
    else if Op = 'release' then
      Need(St, Lbl, Op, 'as')
    else if Op = 'duplicate_reply' then
      Need(St, Lbl, Op, 'to')
    else if Op = 'sleep_ms' then
      Need(St, Lbl, Op, 'ms')
    else if Op = 'mark' then
      Need(St, Lbl, Op, 'label')
    else if Op = 'crash' then
    begin
      How := StepStr(St, 'how', 'terminate');
      if (How <> 'terminate') and (How <> 'access_violation') then
        raise EScriptNotImplemented.CreateFmt('crash how="%s" is not implemented (step %s)',
          [How, Lbl]);
    end
    else if Op = 'loop' then
    begin
      Need(St, Lbl, Op, 'steps');
      Sub := JsonObjGet(St, 'steps');
      if not (Sub is TJSONArray) then
        raise EScriptError.CreateFmt('step %s: loop.steps must be an array', [Lbl]);
      CheckSteps(TJSONArray(Sub), Prefix + IntToStr(I) + '.');
    end;
  end;
end;

procedure CheckScript(const Script: TJSONObject);
var
  V: TJSONValue;
begin
  if StepInt(Script, 'version', 0) <> 1 then
    raise EScriptError.Create('unsupported script version');
  V := JsonObjGet(Script, 'steps');
  if not (V is TJSONArray) then
    raise EScriptError.Create('steps must be an array');
  CheckSteps(TJSONArray(V), '');
end;

procedure CollectScripted(const Steps: TJSONArray; Into: TDictionary<string, Boolean>);
var
  I: Integer;
  St: TJSONObject;
  Op: string;
  Sub: TJSONValue;
begin
  for I := 0 to Steps.Count - 1 do
  begin
    St := Steps.Items[I] as TJSONObject;
    Op := StepStr(St, 'op', '');
    if (Op = 'expect') or (Op = 'hold') then
      Into.AddOrSetValue(StepStr(St, 'method', ''), True)
    else if Op = 'loop' then
    begin
      Sub := JsonObjGet(St, 'steps');
      if Sub is TJSONArray then
        CollectScripted(TJSONArray(Sub), Into);
    end;
  end;
end;

{ ---------------------------------------------------------------------- }
{ EScriptExit, TInboxItem, reader thread                                  }
{ ---------------------------------------------------------------------- }

constructor EScriptExit.Create(ACode: Integer);
begin
  inherited CreateFmt('script exit %d', [ACode]);
  FCode := ACode;
end;

destructor TInboxItem.Destroy;
begin
  Msg.Free;
  inherited;
end;

constructor TScriptReaderThread.Create(Engine: TScriptEngine);
begin
  FEngine := Engine;
  FreeOnTerminate := False;
  inherited Create(False);
end;

procedure TScriptReaderThread.Execute;
var
  Buf: TBytes;
  Got: DWORD;
  Pending, Line: TBytes;
  N, I, Start: Integer;
begin
  SetLength(Buf, 65536);
  SetLength(Pending, 0);
  while not Terminated do
  begin
    Got := 0;
    if not ReadFile(FEngine.FIn, Buf[0], DWORD(Length(Buf)), Got, nil) then
      Break;
    if Got = 0 then
      Break;
    N := Length(Pending);
    SetLength(Pending, N + Integer(Got));
    Move(Buf[0], Pending[N], Got);
    Start := 0;
    for I := N to Length(Pending) - 1 do
      if Pending[I] = LF_BYTE then
      begin
        Line := Copy(Pending, Start, I - Start + 1);
        try
          FEngine.HandleInboundLine(Line);
        except
          on E: Exception do
            FEngine.TrInfo('', 'dispatch_error', 'detail',
              TJSONString.Create(E.ClassName + ': ' + E.Message));
        end;
        Start := I + 1;
      end;
    if Start > 0 then
      Pending := Copy(Pending, Start, Length(Pending) - Start);
  end;
  FEngine.MarkEof;
end;

{ ---------------------------------------------------------------------- }
{ TScriptEngine                                                           }
{ ---------------------------------------------------------------------- }

constructor TScriptEngine.Create(Script: TJSONObject; const ScriptDir: string;
  Seed: UInt64; const TranscriptPath: string; InHandle, OutHandle, ErrHandle: THandle);
var
  V: TJSONValue;
  VarsObj: TJSONObject;
  I: Integer;
begin
  inherited Create;
  FScript := Script;
  FScriptDir := ScriptDir;
  FIn := InHandle;
  FOut := OutHandle;
  FErr := ErrHandle;
  FTranscript := INVALID_HANDLE_VALUE;
  FStartTick := GetTickCount64;
  FNextRequestId := 1000;

  FLock := TCriticalSection.Create;
  FWriteLock := TCriticalSection.Create;
  FTranscriptLock := TCriticalSection.Create;
  FEvent := TEvent.Create(nil, True, False, '');
  FVars := TObjectDictionary<string, TJSONValue>.Create([doOwnsValues]);
  FScripted := TDictionary<string, Boolean>.Create;
  FInbox := TObjectList<TInboxItem>.Create(True);
  FOpen := TDictionary<string, string>.Create;
  FReplied := TDictionary<string, Boolean>.Create;
  FLastReply := TDictionary<string, TBytes>.Create;
  FResponses := TObjectDictionary<string, TJSONObject>.Create([doOwnsValues]);
  FHeld := TDictionary<string, TArray<TJSONObject>>.Create;

  CheckScript(FScript);
  FSteps := JsonObjGet(FScript, 'steps') as TJSONArray;
  V := JsonObjGet(FScript, 'defaults');
  if V is TJSONObject then
    FDefaults := TJSONObject(V)
  else
    FDefaults := nil;
  CollectScripted(FSteps, FScripted);

  FSidGen.Init(Seed);
  FMiscGen.Init(MiscSeed(Seed));
  FFirstSid := 'sess_' + Hex16(FSidGen.Next);

  V := JsonObjGet(FScript, 'vars');
  if V is TJSONObject then
  begin
    VarsObj := TJSONObject(V);
    for I := 0 to VarsObj.Count - 1 do
      SetVar(VarsObj.Pairs[I].JsonString.Value,
        VarsObj.Pairs[I].JsonValue.Clone as TJSONValue);
  end;
  { like the reference interpreter, the generated id wins over a script var }
  SetVar('sid', TJSONString.Create(FFirstSid));

  if TranscriptPath <> '' then
  begin
    FTranscript := CreateFile(PChar(TranscriptPath), GENERIC_WRITE,
      FILE_SHARE_READ, nil, CREATE_ALWAYS, FILE_ATTRIBUTE_NORMAL, 0);
    if FTranscript = INVALID_HANDLE_VALUE then
      raise EScriptError.Create('cannot create transcript: ' + TranscriptPath +
        ' (' + SysErrorMessage(GetLastError) + ')');
  end;
end;

destructor TScriptEngine.Destroy;
begin
  if Assigned(FReader) then
  begin
    FReader.Terminate;
    if not FReader.Finished then
      CancelSynchronousIo(FReader.Handle);
    FReader.WaitFor;
    FReader.Free;
  end;
  if FTranscript <> INVALID_HANDLE_VALUE then
    CloseHandle(FTranscript);
  FHeld.Free;
  FResponses.Free;
  FLastReply.Free;
  FReplied.Free;
  FOpen.Free;
  FInbox.Free;
  FScripted.Free;
  FVars.Free;
  FEvent.Free;
  FTranscriptLock.Free;
  FWriteLock.Free;
  FLock.Free;
  FScript.Free;
  inherited;
end;

{ ---- defaults ---- }

function TScriptEngine.DefaultStr(const Name, Def: string): string;
begin
  Result := StepStr(FDefaults, Name, Def);
end;

function TScriptEngine.MakeInitializeResult: TJSONObject;
var
  V: TJSONValue;
  Caps, PromptCaps, McpCaps, Info: TJSONObject;
begin
  V := JsonObjGet(FDefaults, 'initialize_result');
  if V is TJSONObject then
    Exit(V.Clone as TJSONObject);
  Result := TJSONObject.Create;
  Result.AddPair('protocolVersion', TJSONNumber.Create(1));
  Caps := TJSONObject.Create;
  Result.AddPair('agentCapabilities', Caps);
  Caps.AddPair('loadSession', TJSONBool.Create(False));
  PromptCaps := TJSONObject.Create;
  Caps.AddPair('promptCapabilities', PromptCaps);
  PromptCaps.AddPair('image', TJSONBool.Create(False));
  PromptCaps.AddPair('audio', TJSONBool.Create(False));
  PromptCaps.AddPair('embeddedContext', TJSONBool.Create(False));
  McpCaps := TJSONObject.Create;
  Caps.AddPair('mcpCapabilities', McpCaps);
  McpCaps.AddPair('http', TJSONBool.Create(False));
  McpCaps.AddPair('sse', TJSONBool.Create(False));
  Info := TJSONObject.Create;
  Result.AddPair('agentInfo', Info);
  Info.AddPair('name', 'FakeAgentV2');
  Info.AddPair('version', '2.0.0-test');
  Result.AddPair('authMethods', TJSONArray.Create);
end;

{ ---- variables ---- }

procedure TScriptEngine.SetVar(const Name: string; Value: TJSONValue);
begin
  FLock.Enter;
  try
    FVars.AddOrSetValue(Name, Value);
  finally
    FLock.Leave;
  end;
end;

procedure TScriptEngine.SetStringVar(const Name, Value: string);
begin
  { --var values never replace the generated session id (same as the
    reference interpreter) }
  if Name = 'sid' then
    Exit;
  SetVar(Name, TJSONString.Create(Value));
end;

function TScriptEngine.LookupValue(const Name: string): TJSONValue;
var
  Found: TJSONValue;
begin
  if Copy(Name, 1, 5) = 'fill:' then
    Exit(TJSONString.Create(FillValue(Name)));
  FLock.Enter;
  try
    if not FVars.TryGetValue(Name, Found) then
      raise EScriptError.Create('undefined variable: ${' + Name + '}');
    Result := Found.Clone as TJSONValue;
  finally
    FLock.Leave;
  end;
end;

function TScriptEngine.RenderString(const S: string): TJSONValue;
begin
  Result := RenderStr(S,
    function(const Name: string): TJSONValue
    begin
      Result := LookupValue(Name);
    end);
end;

procedure TScriptEngine.CaptureInto(const Spec: TJSONValue; const Root: TJSONValue);
var
  I: Integer;
  SpecObj: TJSONObject;
  PathV, Found: TJSONValue;
begin
  if not (Spec is TJSONObject) then
    Exit;
  SpecObj := TJSONObject(Spec);
  for I := 0 to SpecObj.Count - 1 do
  begin
    PathV := SpecObj.Pairs[I].JsonValue;
    if not IsJsonStringValue(PathV) then
      raise EScriptError.Create('capture paths must be strings');
    Found := JsonPathGet(Root, TJSONString(PathV).Value);
    if Found = nil then
      raise EScriptError.CreateFmt('capture %s: path %s not found',
        [SpecObj.Pairs[I].JsonString.Value, TJSONString(PathV).Value]);
    SetVar(SpecObj.Pairs[I].JsonString.Value, Found.Clone as TJSONValue);
  end;
end;

{ ---- transcript ---- }

function TScriptEngine.NewRec(const Dir, StepLabel: string): TJSONObject;
begin
  Result := TJSONObject.Create;
  Result.AddPair('t_ms', TJSONNumber.Create(Int64(GetTickCount64 - FStartTick)));
  Result.AddPair('dir', Dir);
  if StepLabel <> '' then
    Result.AddPair('step', StepLabel);
end;

procedure TScriptEngine.Tr(Rec: TJSONObject);
var
  Line: TBytes;
begin
  try
    if FTranscript = INVALID_HANDLE_VALUE then
      Exit;
    Line := WithLf(JsonCanonicalBytes(Rec));
    FTranscriptLock.Enter;
    try
      WriteAll(FTranscript, Line);
    finally
      FTranscriptLock.Leave;
    end;
  finally
    Rec.Free;
  end;
end;

procedure TScriptEngine.TrInfo(const StepLabel, Event: string; const Key: string;
  Value: TJSONValue);
var
  Rec: TJSONObject;
begin
  Rec := NewRec('info', StepLabel);
  Rec.AddPair('event', Event);
  if Assigned(Value) then
  begin
    if Key <> '' then
      Rec.AddPair(Key, Value)
    else
      Rec.AddPair('detail', Value);
  end;
  Tr(Rec);
end;

procedure TScriptEngine.AddBytesFields(Rec: TJSONObject; const Data: TBytes);
begin
  Rec.AddPair('bytes_len', TJSONNumber.Create(Length(Data)));
  if Length(Data) <= TRANSCRIPT_B64_LIMIT then
    Rec.AddPair('bytes_b64', B64Encode(Data))
  else
  begin
    Rec.AddPair('bytes_b64', B64Encode(Copy(Data, 0, TRANSCRIPT_B64_HEAD)));
    Rec.AddPair('truncated', TJSONBool.Create(True));
  end;
end;

{ ---- output ---- }

procedure TScriptEngine.WriteSegments(const Segs: TArray<TBytes>;
  const StepLabel: string; DelayMs: Integer);
var
  I: Integer;
  Ok: Boolean;
  Err: DWORD;
  Rec: TJSONObject;
begin
  FWriteLock.Enter;
  try
    for I := 0 to High(Segs) do
    begin
      if FStdoutClosed then
      begin
        TrInfo(StepLabel, 'write_after_close');
        Exit;
      end;
      if (I > 0) and (DelayMs > 0) then
        Sleep(DelayMs);
      Ok := WriteAll(FOut, Segs[I]);
      Err := GetLastError;
      Rec := NewRec('a2c', StepLabel);
      Rec.AddPair('seg', TJSONNumber.Create(I));
      Rec.AddPair('segs', TJSONNumber.Create(Length(Segs)));
      AddBytesFields(Rec, Segs[I]);
      Tr(Rec);
      if not Ok then
      begin
        { The client went away; further writes are dropped and recorded. }
        FStdoutClosed := True;
        TrInfo(StepLabel, 'write_failed', 'detail', TJSONString.Create(SysErrorMessage(Err)));
        Exit;
      end;
    end;
  finally
    FWriteLock.Leave;
  end;
end;

procedure TScriptEngine.SendMessage(const Msg: TJSONValue; const StepLabel: string);
var
  Segs: TArray<TBytes>;
begin
  SetLength(Segs, 1);
  Segs[0] := WithLf(JsonCanonicalBytes(Msg));
  WriteSegments(Segs, StepLabel, 0);
end;

procedure TScriptEngine.SendReply(const IdV: TJSONValue; ResultV, ErrorV: TJSONValue;
  Force: Boolean; const StepLabel: string);
var
  Msg: TJSONObject;
  Key: string;
  Suppress: Boolean;
  Data: TBytes;
  Segs: TArray<TBytes>;
begin
  Msg := TJSONObject.Create;
  try
    { take ownership of both values first so that every path frees them }
    if Assigned(ErrorV) then
    begin
      ResultV.Free;
      ResultV := nil;
    end;
    Msg.AddPair('jsonrpc', '2.0');
    Msg.AddPair('id', CloneOrNull(IdV));
    if Assigned(ErrorV) then
      Msg.AddPair('error', ErrorV)
    else if Assigned(ResultV) then
      Msg.AddPair('result', ResultV)
    else
      Msg.AddPair('result', TJSONObject.Create);

    Key := JsonIdKey(IdV);
    FLock.Enter;
    try
      Suppress := FReplied.ContainsKey(Key) and not FOpen.ContainsKey(Key) and not Force;
      if not Suppress then
      begin
        FOpen.Remove(Key);
        FReplied.AddOrSetValue(Key, True);
      end;
    finally
      FLock.Leave;
    end;
    if Suppress then
    begin
      TrInfo(StepLabel, 'reply_suppressed', 'id', CloneOrNull(IdV));
      Exit;
    end;

    Data := WithLf(JsonCanonicalBytes(Msg));
    FLock.Enter;
    try
      FLastReply.AddOrSetValue(Key, Data);
    finally
      FLock.Leave;
    end;
    SetLength(Segs, 1);
    Segs[0] := Data;
    WriteSegments(Segs, StepLabel, 0);
  finally
    Msg.Free;
  end;
end;

procedure TScriptEngine.WriteStdErr(const S: string);
begin
  WriteAll(FErr, BytesOf(S + #10));
end;

{ ---- input (reader thread) ---- }

procedure TScriptEngine.HandleInboundLine(const Raw: TBytes);
var
  Len: Integer;
  Text: string;
  V, MethodV, IdV: TJSONValue;
  Msg: TJSONObject;
  Rec: TJSONObject;
  HasMethod, HasId: Boolean;
begin
  Len := Length(Raw);
  if (Len > 0) and (Raw[Len - 1] = 10) then
    Dec(Len);
  if (Len > 0) and (Raw[Len - 1] = 13) then
    Dec(Len);
  try
    Text := TEncoding.UTF8.GetString(Raw, 0, Len);
    V := TJSONObject.ParseJSONValue(Text, True);
  except
    V := nil;   { invalid UTF-8 or JSON: reported as c2a_unparsable below }
  end;

  Rec := NewRec('c2a', '');
  AddBytesFields(Rec, Raw);
  if V is TJSONObject then
  begin
    MethodV := JsonObjGet(TJSONObject(V), 'method');
    if MethodV <> nil then
      Rec.AddPair('method', MethodV.Clone as TJSONValue);
    IdV := JsonObjGet(TJSONObject(V), 'id');
    if IdV <> nil then
      Rec.AddPair('id', IdV.Clone as TJSONValue);
  end;
  Tr(Rec);

  if not (V is TJSONObject) then
  begin
    V.Free;
    TrInfo('', 'c2a_unparsable');
    Exit;
  end;
  Msg := TJSONObject(V);
  MethodV := JsonObjGet(Msg, 'method');
  IdV := JsonObjGet(Msg, 'id');
  HasMethod := IsJsonStringValue(MethodV);
  HasId := (IdV <> nil) and not (IdV is TJSONNull);
  if HasMethod and HasId then
    OnRequest(Msg)
  else if HasMethod then
    OnNotification(Msg)
  else if HasId then
    OnResponse(Msg)
  else
  begin
    Msg.Free;
    TrInfo('', 'c2a_unclassified');
  end;
end;

procedure TScriptEngine.OnRequest(Msg: TJSONObject);
var
  Method, Key, Sid, Policy: string;
  IdV, ParamsV, SidV: TJSONValue;
  ResObj, Upd, Params, Content, ErrObj, Rec: TJSONObject;
  SidVal: TJSONValue;
  Taken: Boolean;
begin
  Taken := False;
  try
    Method := TJSONString(JsonObjGet(Msg, 'method')).Value;
    IdV := JsonObjGet(Msg, 'id');
    Key := JsonIdKey(IdV);

    if (Method = 'initialize') and (DefaultStr('initialize', 'auto') = 'auto') then
    begin
      SendReply(IdV, MakeInitializeResult, nil, False, 'default:initialize');
      Exit;
    end;

    if (Method = 'session/new') and (DefaultStr('session_new', 'auto') = 'auto') then
    begin
      FLock.Enter;
      try
        Inc(FSessionCount);
        if FSessionCount = 1 then
          Sid := FFirstSid
        else
          Sid := 'sess_' + Hex16(FSidGen.Next);
        FVars.AddOrSetValue('sid', TJSONString.Create(Sid));
      finally
        FLock.Leave;
      end;
      ResObj := TJSONObject.Create;
      ResObj.AddPair('sessionId', Sid);
      SendReply(IdV, ResObj, nil, False, 'default:session_new');
      Exit;
    end;

    if (Method = 'session/prompt') and (DefaultStr('session_prompt', 'manual') = 'auto') then
    begin
      Sid := '';
      ParamsV := JsonObjGet(Msg, 'params');
      if ParamsV is TJSONObject then
      begin
        SidV := JsonObjGet(TJSONObject(ParamsV), 'sessionId');
        if IsJsonStringValue(SidV) then
          Sid := TJSONString(SidV).Value;
      end;
      if Sid = '' then
      begin
        SidVal := LookupValue('sid');
        try
          if IsJsonStringValue(SidVal) then
            Sid := TJSONString(SidVal).Value
          else
            Sid := JsonCanonical(SidVal);
        finally
          SidVal.Free;
        end;
      end;
      FWriteLock.Enter;
      try
        Upd := TJSONObject.Create;
        try
          Upd.AddPair('jsonrpc', '2.0');
          Upd.AddPair('method', 'session/update');
          Params := TJSONObject.Create;
          Upd.AddPair('params', Params);
          Params.AddPair('sessionId', Sid);
          ResObj := TJSONObject.Create;
          Params.AddPair('update', ResObj);
          ResObj.AddPair('sessionUpdate', 'agent_message_chunk');
          Content := TJSONObject.Create;
          ResObj.AddPair('content', Content);
          Content.AddPair('type', 'text');
          Content.AddPair('text', 'ok');
          SendMessage(Upd, 'default:session_prompt');
        finally
          Upd.Free;
        end;
        Upd := TJSONObject.Create;
        try
          Upd.AddPair('jsonrpc', '2.0');
          Upd.AddPair('method', 'session/update');
          Params := TJSONObject.Create;
          Upd.AddPair('params', Params);
          Params.AddPair('sessionId', Sid);
          ResObj := TJSONObject.Create;
          Params.AddPair('update', ResObj);
          ResObj.AddPair('sessionUpdate', 'usage_update');
          ResObj.AddPair('used', TJSONNumber.Create(10));
          ResObj.AddPair('size', TJSONNumber.Create(200000));
          SendMessage(Upd, 'default:session_prompt');
        finally
          Upd.Free;
        end;
        ResObj := TJSONObject.Create;
        ResObj.AddPair('stopReason', 'end_turn');
        SendReply(IdV, ResObj, nil, False, 'default:session_prompt');
      finally
        FWriteLock.Leave;
      end;
      Exit;
    end;

    if FScripted.ContainsKey(Method) then
    begin
      FLock.Enter;
      try
        FOpen.AddOrSetValue(Key, Method);
        FInbox.Add(TInboxItem.Create);
        FInbox.Last.Msg := Msg;
        FInbox.Last.Method := Method;
        Taken := True;
        FEvent.SetEvent;
      finally
        FLock.Leave;
      end;
      Exit;
    end;

    Policy := DefaultStr('unknown_request', 'method_not_found');
    Rec := NewRec('info', '');
    Rec.AddPair('event', 'unknown_request');
    Rec.AddPair('method', Method);
    Rec.AddPair('policy', Policy);
    Tr(Rec);
    if Policy = 'method_not_found' then
    begin
      ErrObj := TJSONObject.Create;
      ErrObj.AddPair('code', TJSONNumber.Create(-32601));
      ErrObj.AddPair('message', 'Method not found: ' + Method);
      SendReply(IdV, nil, ErrObj, False, 'default:unknown_request');
    end
    else if Policy = 'hang' then
    begin
      FLock.Enter;
      try
        FOpen.AddOrSetValue(Key, Method);
      finally
        FLock.Leave;
      end;
    end;
  finally
    if not Taken then
      Msg.Free;
  end;
end;

procedure TScriptEngine.OnNotification(Msg: TJSONObject);
var
  Method, Sid: string;
  ParamsV, SidV, ItemSid, IdV: TJSONValue;
  Todo: TList<TJSONValue>;
  I: Integer;
  Item: TInboxItem;
  ResObj: TJSONObject;
  Taken: Boolean;
begin
  Taken := False;
  try
    Method := TJSONString(JsonObjGet(Msg, 'method')).Value;
    if (Method = 'session/cancel') and (DefaultStr('cancel', 'honor') = 'honor') then
    begin
      Sid := '';
      ParamsV := JsonObjGet(Msg, 'params');
      if ParamsV is TJSONObject then
      begin
        SidV := JsonObjGet(TJSONObject(ParamsV), 'sessionId');
        if IsJsonStringValue(SidV) then
          Sid := TJSONString(SidV).Value;
      end;
      Todo := TList<TJSONValue>.Create;
      try
        FLock.Enter;
        try
          for I := 0 to FInbox.Count - 1 do
          begin
            Item := FInbox[I];
            if Item.Method <> 'session/prompt' then
              Continue;
            IdV := JsonObjGet(Item.Msg, 'id');
            if not FOpen.ContainsKey(JsonIdKey(IdV)) then
              Continue;
            if Sid <> '' then
            begin
              ItemSid := JsonPathGet(Item.Msg, '$.params.sessionId');
              if not IsJsonStringValue(ItemSid) or (TJSONString(ItemSid).Value <> Sid) then
                Continue;
            end;
            Todo.Add(IdV);   { borrowed: inbox items live as long as the engine }
          end;
        finally
          FLock.Leave;
        end;
        for I := 0 to Todo.Count - 1 do
        begin
          ResObj := TJSONObject.Create;
          ResObj.AddPair('stopReason', 'cancelled');
          SendReply(Todo[I], ResObj, nil, False, 'default:cancel');
        end;
      finally
        Todo.Free;
      end;
    end;

    if FScripted.ContainsKey(Method) then
    begin
      FLock.Enter;
      try
        FInbox.Add(TInboxItem.Create);
        FInbox.Last.Msg := Msg;
        FInbox.Last.Method := Method;
        Taken := True;
        FEvent.SetEvent;
      finally
        FLock.Leave;
      end;
    end
    else
      TrInfo('', 'notification_ignored', 'method', TJSONString.Create(Method));
  finally
    if not Taken then
      Msg.Free;
  end;
end;

procedure TScriptEngine.OnResponse(Msg: TJSONObject);
var
  Key: string;
  Dup: Boolean;
begin
  Key := JsonIdKey(JsonObjGet(Msg, 'id'));
  FLock.Enter;
  try
    Dup := FResponses.ContainsKey(Key);
    if not Dup then
    begin
      FResponses.Add(Key, Msg);
      FEvent.SetEvent;
    end;
  finally
    FLock.Leave;
  end;
  if Dup then
  begin
    TrInfo('', 'duplicate_response', 'id', CloneOrNull(JsonObjGet(Msg, 'id')));
    Msg.Free;
  end;
end;

procedure TScriptEngine.MarkEof;
begin
  FLock.Enter;
  try
    FEof := True;
    FEvent.SetEvent;
  finally
    FLock.Leave;
  end;
  TrInfo('', 'stdin_eof');
end;

{ ---- steps ---- }

function TScriptEngine.Take(const Method: string; const Subset: TJSONValue;
  TimeoutMs: Int64; out Item: TInboxItem; out Why: string): Boolean;
var
  Deadline, Now64: UInt64;
  I: Integer;
  Cand: TInboxItem;
  Left: Int64;
begin
  Item := nil;
  Why := '';
  Deadline := GetTickCount64 + UInt64(TimeoutMs);
  while True do
  begin
    FLock.Enter;
    try
      for I := 0 to FInbox.Count - 1 do
      begin
        Cand := FInbox[I];
        if Cand.Used or (Cand.Method <> Method) then
          Continue;
        if (Subset <> nil) and not JsonIsSubset(Subset, JsonObjGet(Cand.Msg, 'params')) then
          Continue;
        Cand.Used := True;
        Item := Cand;
        Exit(True);
      end;
      if FEof then
      begin
        Why := 'stdin_eof';
        Exit(False);
      end;
      FEvent.ResetEvent;
    finally
      FLock.Leave;
    end;
    Now64 := GetTickCount64;
    if Now64 >= Deadline then
    begin
      Why := 'timeout';
      Exit(False);
    end;
    Left := Int64(Deadline - Now64);
    if Left > 50 then
      Left := 50;
    FEvent.WaitFor(Cardinal(Left));
  end;
end;

procedure TScriptEngine.Fail(const St: TJSONObject; const StepLabel, Check,
  Reason: string; Expected: TJSONValue);
var
  Rec: TJSONObject;
begin
  Rec := NewRec('verdict', StepLabel);
  Rec.AddPair('check', Check);
  Rec.AddPair('ok', TJSONBool.Create(False));
  Rec.AddPair('reason', Reason);
  if Assigned(Expected) then
    Rec.AddPair('expected', Expected);
  Tr(Rec);
  if StepStr(St, 'on_fail', 'exit') = 'exit' then
  begin
    WriteStdErr('FakeAgentV2: step ' + StepLabel + ' failed: ' + Reason);
    raise EScriptExit.Create(EXIT_SCRIPT_STEP_FAILED);
  end;
end;

procedure TScriptEngine.RunSteps(const Steps: TJSONArray; const Prefix: string);
var
  I: Integer;
  St: TJSONObject;
begin
  for I := 0 to Steps.Count - 1 do
  begin
    St := Steps.Items[I] as TJSONObject;
    RunStep(St, StepStr(St, 'id', '#' + Prefix + IntToStr(I)),
      Prefix + IntToStr(I) + '.');
  end;
end;

procedure TScriptEngine.RunStep(const St: TJSONObject; const StepLabel, ChildPrefix: string);
var
  Op: string;
  Rendered: TJSONValue;
  Ms, Times, K: Int64;
  EndTick: UInt64;
  Data: TBytes;
  Segs: TArray<TBytes>;
  Rec: TJSONObject;
  SubSteps: TJSONArray;
begin
  Op := StepStr(St, 'op', '');
  if Op = 'expect' then
    DoExpect(St, StepLabel)
  else if Op = 'hold' then
    DoHold(St, StepLabel)
  else if Op = 'release' then
    DoRelease(St, StepLabel)
  else if Op = 'reply' then
    DoReply(St, StepLabel)
  else if Op = 'duplicate_reply' then
    DoDuplicateReply(St, StepLabel)
  else if Op = 'request' then
    DoRequest(St, StepLabel)
  else if Op = 'write_plan' then
    DoWritePlan(St, StepLabel)
  else if Op = 'send_fixture' then
    DoSendFixture(St, StepLabel)
  else if Op = 'send' then
  begin
    Rendered := RenderValue(JsonObjGet(St, 'message'),
      function(const Name: string): TJSONValue
      begin
        Result := LookupValue(Name);
      end);
    try
      SendMessage(Rendered, StepLabel);
    finally
      Rendered.Free;
    end;
  end
  else if Op = 'send_raw' then
  begin
    if StepHas(St, 'bytes_b64') then
      Data := B64Decode(StepStr(St, 'bytes_b64', ''))
    else if StepHas(St, 'text') then
      Data := BytesOf(StepStr(St, 'text', ''))
    else
      raise EScriptError.Create('send_raw needs text or bytes_b64');
    if StepBool(St, 'newline', True) then
      Data := WithLf(Data);
    SetLength(Segs, 1);
    Segs[0] := Data;
    WriteSegments(Segs, StepLabel, 0);
  end
  else if Op = 'sleep_ms' then
  begin
    Ms := StepInt(St, 'ms', 0);
    if StepInt(St, 'jitter_ms', 0) > 0 then
      Inc(Ms, Int64(FMiscGen.Below(UInt64(StepInt(St, 'jitter_ms', 0) + 1))));
    if Ms > 0 then
      Sleep(Cardinal(Ms));
  end
  else if Op = 'stderr' then
    DoStdErr(St, StepLabel)
  else if Op = 'mark' then
  begin
    Rec := NewRec('mark', StepLabel);
    Rec.AddPair('label', StepStr(St, 'label', ''));
    Tr(Rec);
  end
  else if Op = 'loop' then
  begin
    SubSteps := JsonObjGet(St, 'steps') as TJSONArray;
    if StepHas(St, 'duration_ms') then
    begin
      EndTick := GetTickCount64 + UInt64(StepInt(St, 'duration_ms', 0));
      while GetTickCount64 < EndTick do
        RunSteps(SubSteps, ChildPrefix);
    end
    else
    begin
      Times := StepInt(St, 'times', 1);
      K := 0;
      while K < Times do
      begin
        RunSteps(SubSteps, ChildPrefix);
        Inc(K);
      end;
    end;
  end
  else if Op = 'close_stdout' then
  begin
    FWriteLock.Enter;
    try
      if not FStdoutClosed then
      begin
        CloseHandle(FOut);
        FOut := INVALID_HANDLE_VALUE;
        FStdoutClosed := True;
      end;
    finally
      FWriteLock.Leave;
    end;
    TrInfo(StepLabel, 'stdout_closed');
    if not StepBool(St, 'keep_running', False) then
      raise EScriptExit.Create(EXIT_SCRIPT_OK);
  end
  else if Op = 'exit' then
    raise EScriptExit.Create(Integer(StepInt(St, 'code', 0)))
  else if Op = 'crash' then
    DoCrash(St, StepLabel)
  else
    raise EScriptError.Create('unknown op ' + Op);
end;

procedure TScriptEngine.DoExpect(const St: TJSONObject; const StepLabel: string);
var
  Subset, Expected: TJSONValue;
  Item: TInboxItem;
  Why, Method: string;
  IdV: TJSONValue;
begin
  Method := StepStr(St, 'method', '');
  Subset := nil;
  if StepHas(St, 'params_subset') then
    Subset := RenderValue(JsonObjGet(St, 'params_subset'),
      function(const Name: string): TJSONValue
      begin
        Result := LookupValue(Name);
      end);
  try
    if not Take(Method, Subset, StepInt(St, 'timeout_ms', 10000), Item, Why) then
    begin
      Expected := TJSONObject.Create.AddPair('method', Method);
      Fail(St, StepLabel, 'expect', 'expect_' + Why, Expected);
      Exit;
    end;
  finally
    Subset.Free;
  end;
  IdV := JsonObjGet(Item.Msg, 'id');
  if IdV <> nil then
    SetVar('req.id', IdV.Clone as TJSONValue);
  CaptureInto(JsonObjGet(St, 'capture'), Item.Msg);
end;

procedure TScriptEngine.DoHold(const St: TJSONObject; const StepLabel: string);
var
  Count, I: Integer;
  Deadline, Now64: UInt64;
  Left: Int64;
  Held: TArray<TJSONObject>;
  Item: TInboxItem;
  Why: string;
  Expected: TJSONObject;
begin
  Count := Integer(StepInt(St, 'count', 1));
  Deadline := GetTickCount64 + UInt64(StepInt(St, 'timeout_ms', 10000));
  SetLength(Held, 0);
  for I := 1 to Count do
  begin
    Now64 := GetTickCount64;
    if Now64 >= Deadline then
      Left := 0
    else
      Left := Int64(Deadline - Now64);
    if not Take(StepStr(St, 'method', ''), nil, Left, Item, Why) then
    begin
      Expected := TJSONObject.Create;
      Expected.AddPair('method', StepStr(St, 'method', ''));
      Expected.AddPair('count', TJSONNumber.Create(Count));
      Fail(St, StepLabel, 'hold', 'hold_' + Why, Expected);
      Exit;
    end;
    SetLength(Held, Length(Held) + 1);
    Held[High(Held)] := Item.Msg;
  end;
  FLock.Enter;
  try
    FHeld.AddOrSetValue(StepStr(St, 'as', ''), Held);
  finally
    FLock.Leave;
  end;
end;

procedure TScriptEngine.DoRelease(const St: TJSONObject; const StepLabel: string);
var
  Held: TArray<TJSONObject>;
  Order: TArray<Integer>;
  OrderV, ArrV: TJSONValue;
  N, I, J, K, Tmp: Integer;
  OrderS: string;
  IdV: TJSONValue;
  Lookup: TLookupFunc;
  Payload: TJSONValue;
begin
  FLock.Enter;
  try
    if not FHeld.TryGetValue(StepStr(St, 'as', ''), Held) then
      raise EScriptError.Create('release: nothing held as "' + StepStr(St, 'as', '') + '"');
  finally
    FLock.Leave;
  end;
  N := Length(Held);
  SetLength(Order, N);
  OrderV := JsonObjGet(St, 'order');
  if OrderV is TJSONArray then
  begin
    SetLength(Order, TJSONArray(OrderV).Count);
    for I := 0 to TJSONArray(OrderV).Count - 1 do
    begin
      Order[I] := TJSONNumber(TJSONArray(OrderV).Items[I]).AsInt;
      if (Order[I] < 0) or (Order[I] >= N) then
        raise EScriptError.CreateFmt('release: index %d out of range', [Order[I]]);
    end;
  end
  else
  begin
    OrderS := StepStr(St, 'order', 'fifo');
    for I := 0 to N - 1 do
      Order[I] := I;
    if OrderS = 'reverse' then
      for I := 0 to N - 1 do
        Order[I] := N - 1 - I
    else if OrderS = 'random' then
    begin
      for I := N - 1 downto 1 do
      begin
        J := Integer(FMiscGen.Below(UInt64(I + 1)));
        Tmp := Order[I];
        Order[I] := Order[J];
        Order[J] := Tmp;
      end;
    end
    else if OrderS <> 'fifo' then
      raise EScriptError.Create('bad release order: ' + OrderS);
  end;

  Lookup :=
    function(const Name: string): TJSONValue
    begin
      Result := LookupValue(Name);
    end;

  for I := 0 to High(Order) do
  begin
    if (I > 0) and (StepInt(St, 'delay_ms', 0) > 0) then
      Sleep(Cardinal(StepInt(St, 'delay_ms', 0)));
    K := Order[I];
    IdV := JsonObjGet(Held[K], 'id');
    SetVar('req.id', CloneOrNull(IdV));
    ArrV := JsonObjGet(St, 'results');
    if ArrV is TJSONArray then
    begin
      if K >= TJSONArray(ArrV).Count then
        raise EScriptError.Create('release: results has too few entries');
      Payload := RenderValue(TJSONArray(ArrV).Items[K], Lookup);
      SendReply(IdV, Payload, nil, False, StepLabel);
      Continue;
    end;
    ArrV := JsonObjGet(St, 'errors');
    if ArrV is TJSONArray then
    begin
      if K >= TJSONArray(ArrV).Count then
        raise EScriptError.Create('release: errors has too few entries');
      Payload := RenderValue(TJSONArray(ArrV).Items[K], Lookup);
      SendReply(IdV, nil, Payload, False, StepLabel);
      Continue;
    end;
    if StepHas(St, 'error') then
    begin
      Payload := RenderValue(JsonObjGet(St, 'error'), Lookup);
      SendReply(IdV, nil, Payload, False, StepLabel);
    end
    else if StepHas(St, 'result') then
    begin
      Payload := RenderValue(JsonObjGet(St, 'result'), Lookup);
      SendReply(IdV, Payload, nil, False, StepLabel);
    end
    else
      SendReply(IdV, TJSONObject.Create, nil, False, StepLabel);
  end;
end;

procedure TScriptEngine.DoReply(const St: TJSONObject; const StepLabel: string);
var
  IdV, Payload: TJSONValue;
  Lookup: TLookupFunc;
begin
  Lookup :=
    function(const Name: string): TJSONValue
    begin
      Result := LookupValue(Name);
    end;
  IdV := RenderValue(JsonObjGet(St, 'to'), Lookup);
  try
    if StepHas(St, 'error') then
    begin
      Payload := RenderValue(JsonObjGet(St, 'error'), Lookup);
      SendReply(IdV, nil, Payload, StepBool(St, 'force', False), StepLabel);
    end
    else if StepHas(St, 'result') then
    begin
      Payload := RenderValue(JsonObjGet(St, 'result'), Lookup);
      SendReply(IdV, Payload, nil, StepBool(St, 'force', False), StepLabel);
    end
    else
      SendReply(IdV, TJSONObject.Create, nil, StepBool(St, 'force', False), StepLabel);
  finally
    IdV.Free;
  end;
end;

procedure TScriptEngine.DoDuplicateReply(const St: TJSONObject; const StepLabel: string);
var
  IdV, Payload: TJSONValue;
  Msg: TJSONObject;
  Data: TBytes;
  Found: Boolean;
  Times, I, Delay: Integer;
  Segs: TArray<TBytes>;
begin
  IdV := RenderValue(JsonObjGet(St, 'to'),
    function(const Name: string): TJSONValue
    begin
      Result := LookupValue(Name);
    end);
  try
    if StepHas(St, 'result') then
    begin
      Payload := RenderValue(JsonObjGet(St, 'result'),
        function(const Name: string): TJSONValue
        begin
          Result := LookupValue(Name);
        end);
      Msg := TJSONObject.Create;
      try
        Msg.AddPair('jsonrpc', '2.0');
        Msg.AddPair('id', IdV.Clone as TJSONValue);
        Msg.AddPair('result', Payload);
        Data := WithLf(JsonCanonicalBytes(Msg));
      finally
        Msg.Free;
      end;
    end
    else
    begin
      FLock.Enter;
      try
        Found := FLastReply.TryGetValue(JsonIdKey(IdV), Data);
      finally
        FLock.Leave;
      end;
      if not Found then
        raise EScriptError.Create('duplicate_reply: no earlier reply to ' + JsonCanonical(IdV));
    end;
  finally
    IdV.Free;
  end;
  Times := Integer(StepInt(St, 'times', 1));
  Delay := Integer(StepInt(St, 'delay_ms', 0));
  SetLength(Segs, 1);
  Segs[0] := Data;
  for I := 1 to Times do
  begin
    if Delay > 0 then
      Sleep(Cardinal(Delay));
    WriteSegments(Segs, StepLabel, 0);
  end;
end;

procedure TScriptEngine.DoRequest(const St: TJSONObject; const StepLabel: string);
var
  IdV: TJSONValue;
  Msg: TJSONObject;
  Aw: TJSONValue;
  Lookup: TLookupFunc;
begin
  Lookup :=
    function(const Name: string): TJSONValue
    begin
      Result := LookupValue(Name);
    end;
  if StepHas(St, 'id') then
    IdV := RenderValue(JsonObjGet(St, 'id'), Lookup)
  else
  begin
    FLock.Enter;
    try
      IdV := TJSONNumber.Create(FNextRequestId);
      Inc(FNextRequestId);
    finally
      FLock.Leave;
    end;
  end;
  try
    Msg := TJSONObject.Create;
    try
      Msg.AddPair('jsonrpc', '2.0');
      Msg.AddPair('id', IdV.Clone as TJSONValue);
      Msg.AddPair('method', StepStr(St, 'method', ''));
      if StepHas(St, 'params') then
        Msg.AddPair('params', RenderValue(JsonObjGet(St, 'params'), Lookup));
      SendMessage(Msg, StepLabel);
    finally
      Msg.Free;
    end;
    Aw := JsonObjGet(St, 'await_response');
    if Aw is TJSONObject then
      AwaitResponse(StepLabel, IdV, TJSONObject(Aw));
  finally
    IdV.Free;
  end;
end;

procedure TScriptEngine.AwaitResponse(const StepLabel: string; const IdV: TJSONValue;
  const Aw: TJSONObject);
const
  Checks: array[0..1] of string = ('expect_outcome', 'expect_error');
  Fields: array[0..1] of string = ('result', 'error');
var
  Key, OnFail: string;
  Deadline, Now64: UInt64;
  Left: Int64;
  Resp: TJSONObject;
  Found, Ok: Boolean;
  Rec: TJSONObject;
  C: Integer;
  Expected, Actual, Outcome: TJSONValue;
begin
  Key := JsonIdKey(IdV);
  Found := False;
  OnFail := StepStr(Aw, 'on_fail', 'continue');
  Deadline := GetTickCount64 + UInt64(StepInt(Aw, 'timeout_ms', 5000));
  Resp := nil;
  while True do
  begin
    FLock.Enter;
    try
      Found := FResponses.TryGetValue(Key, Resp);
      if Found or FEof then
        Break;
      FEvent.ResetEvent;
    finally
      FLock.Leave;
    end;
    Now64 := GetTickCount64;
    if Now64 >= Deadline then
      Break;
    Left := Int64(Deadline - Now64);
    if Left > 50 then
      Left := 50;
    FEvent.WaitFor(Cardinal(Left));
  end;
  { Break inside the try/finally above leaves the lock; Resp, when found, is
    owned by FResponses and stays valid for the engine's lifetime. }
  if not Found then
  begin
    Rec := NewRec('verdict', StepLabel);
    Rec.AddPair('check', 'await_response');
    Rec.AddPair('ok', TJSONBool.Create(False));
    Rec.AddPair('reason', 'timeout');
    Rec.AddPair('id', IdV.Clone as TJSONValue);
    Tr(Rec);
    if OnFail = 'exit' then
      raise EScriptExit.Create(EXIT_SCRIPT_STEP_FAILED);
    Exit;
  end;

  CaptureInto(JsonObjGet(Aw, 'capture'), Resp);

  for C := 0 to 1 do
  begin
    if not StepHas(Aw, Checks[C]) then
      Continue;
    Expected := RenderValue(JsonObjGet(Aw, Checks[C]),
      function(const Name: string): TJSONValue
      begin
        Result := LookupValue(Name);
      end);
    Actual := JsonObjGet(Resp, Fields[C]);
    if (C = 0) and (Actual is TJSONObject) then
    begin
      Outcome := JsonObjGet(TJSONObject(Actual), 'outcome');
      if Outcome is TJSONObject then
        Actual := Outcome;
    end;
    Ok := (Actual <> nil) and JsonIsSubset(Expected, Actual);
    Rec := NewRec('verdict', StepLabel);
    Rec.AddPair('check', Checks[C]);
    Rec.AddPair('ok', TJSONBool.Create(Ok));
    Rec.AddPair('expected', Expected);         { ownership moves to Rec }
    Rec.AddPair('actual', CloneOrNull(Actual));
    Tr(Rec);
    if (not Ok) and (OnFail = 'exit') then
      raise EScriptExit.Create(EXIT_SCRIPT_STEP_FAILED);
  end;
end;

procedure TScriptEngine.DoWritePlan(const St: TJSONObject; const StepLabel: string);
var
  MsgsV: TJSONValue;
  Msgs: TArray<TBytes>;
  I: Integer;
  Rendered: TJSONValue;
  Lookup: TLookupFunc;
begin
  MsgsV := JsonObjGet(St, 'messages');
  if not (MsgsV is TJSONArray) then
    raise EScriptError.Create('write_plan.messages must be an array');
  Lookup :=
    function(const Name: string): TJSONValue
    begin
      Result := LookupValue(Name);
    end;
  SetLength(Msgs, TJSONArray(MsgsV).Count);
  for I := 0 to TJSONArray(MsgsV).Count - 1 do
  begin
    Rendered := RenderValue(TJSONArray(MsgsV).Items[I], Lookup);
    try
      Msgs[I] := JsonCanonicalBytes(Rendered);
    finally
      Rendered.Free;
    end;
  end;
  WriteSegments(ComputePlanSegments(Msgs, St), StepLabel,
    Integer(StepInt(St, 'delay_ms', 0)));
end;

procedure TScriptEngine.DoSendFixture(const St: TJSONObject; const StepLabel: string);
var
  PathV, MsgsV, Rendered: TJSONValue;
  Path: string;
  Fx: TJSONObject;
  I, Delay: Integer;
  Lookup: TLookupFunc;
begin
  Lookup :=
    function(const Name: string): TJSONValue
    begin
      Result := LookupValue(Name);
    end;
  PathV := RenderValue(JsonObjGet(St, 'path'), Lookup);
  try
    if not IsJsonStringValue(PathV) then
      raise EScriptError.Create('send_fixture.path must render to a string');
    Path := TJSONString(PathV).Value;
  finally
    PathV.Free;
  end;
  if TPath.IsRelativePath(Path) then
    Path := TPath.Combine(FScriptDir, Path);
  Fx := LoadScriptFile(Path);
  try
    MsgsV := JsonObjGet(Fx, 'messages');
    if not (MsgsV is TJSONArray) then
      raise EScriptError.Create('fixture has no messages array: ' + Path);
    Delay := Integer(StepInt(St, 'delay_ms', 0));
    for I := 0 to TJSONArray(MsgsV).Count - 1 do
    begin
      if (I > 0) and (Delay > 0) then
        Sleep(Cardinal(Delay));
      Rendered := RenderValue(TJSONArray(MsgsV).Items[I], Lookup);
      try
        SendMessage(Rendered, StepLabel);
      finally
        Rendered.Free;
      end;
    end;
  finally
    Fx.Free;
  end;
end;

procedure TScriptEngine.DoStdErr(const St: TJSONObject; const StepLabel: string);
var
  Text: string;
  Data, Piece: TBytes;
  Total, Written, Count, Repeats, Interval: Int64;
  HasTotal: Boolean;
  Rec: TJSONObject;
begin
  Text := StepStr(St, 'text', '');
  Data := BytesOf(Text);
  if StepBool(St, 'newline', True) then
    Data := WithLf(Data);
  if Length(Data) = 0 then
    Exit;
  HasTotal := StepHas(St, 'total_bytes');
  Total := StepInt(St, 'total_bytes', 0);
  Repeats := StepInt(St, 'repeat', 1);
  Interval := StepInt(St, 'interval_ms', 0);
  Written := 0;
  Count := 0;
  while True do
  begin
    if HasTotal then
    begin
      if Written >= Total then
        Break;
      if Total - Written < Length(Data) then
        Piece := Copy(Data, 0, Integer(Total - Written))
      else
        Piece := Data;
    end
    else
    begin
      if Count >= Repeats then
        Break;
      Piece := Data;
    end;
    if not WriteAll(FErr, Piece) then
      Break;
    Inc(Written, Length(Piece));
    Inc(Count);
    if Interval > 0 then
      Sleep(Cardinal(Interval));
  end;
  Rec := NewRec('stderr', StepLabel);
  Rec.AddPair('text', Text);
  Rec.AddPair('bytes_len', TJSONNumber.Create(Written));
  Rec.AddPair('count', TJSONNumber.Create(Count));
  Tr(Rec);
end;

function AccessViolationThread(Param: Pointer): DWORD; stdcall;
begin
  { Param is nil: this write faults. The thread has no Delphi exception
    frame, so the fault is unhandled and the OS terminates the process. }
  PInteger(Param)^ := 1;
  Result := 0;
end;

procedure TScriptEngine.DoCrash(const St: TJSONObject; const StepLabel: string);
var
  How: string;
  ThreadId: DWORD;
  H: THandle;
begin
  How := StepStr(St, 'how', 'terminate');
  TrInfo(StepLabel, 'crash', 'how', TJSONString.Create(How));
  if How = 'terminate' then
    TerminateProcess(GetCurrentProcess, EXIT_SCRIPT_CRASH_TERMINATE)
  else if How = 'access_violation' then
  begin
    { No Windows Error Reporting dialog: a dialog would keep the process
      alive and hang the test. }
    SetErrorMode(SEM_FAILCRITICALERRORS or SEM_NOGPFAULTERRORBOX or
      SEM_NOOPENFILEERRORBOX);
    H := CreateThread(nil, 0, @AccessViolationThread, nil, 0, ThreadId);
    if H <> 0 then
      WaitForSingleObject(H, 10000);
    { Fallback if the fault was somehow handled. }
    TerminateProcess(GetCurrentProcess, $C0000005);
  end
  else
    raise EScriptNotImplemented.Create('crash how="' + How + '" is not implemented');
end;

function TScriptEngine.Run: Integer;
var
  Done: Boolean;
  Rec: TJSONObject;
begin
  Result := EXIT_SCRIPT_OK;
  FReader := TScriptReaderThread.Create(Self);
  try
    RunSteps(FSteps, '');
    TrInfo('', 'steps_done');
    if StepStr(FScript, 'on_end', 'wait_eof') = 'wait_eof' then
      repeat
        FLock.Enter;
        try
          Done := FEof;
          if not Done then
            FEvent.ResetEvent;
        finally
          FLock.Leave;
        end;
        if not Done then
          FEvent.WaitFor(100);
      until Done;
  except
    on E: EScriptExit do
      Result := E.Code;
    on E: EScriptNotImplemented do
    begin
      WriteStdErr('FakeAgentV2: ' + E.Message);
      Result := EXIT_SCRIPT_NOT_IMPLEMENTED;
    end;
    on E: EScriptError do
    begin
      WriteStdErr('FakeAgentV2: script error: ' + E.Message);
      Result := EXIT_SCRIPT_BAD;
    end;
  end;
  Rec := NewRec('info', '');
  Rec.AddPair('event', 'exit');
  Rec.AddPair('code', TJSONNumber.Create(Result));
  Tr(Rec);
end;

{ ---------------------------------------------------------------------- }
{ FakeAgentV2 entry point                                                 }
{ ---------------------------------------------------------------------- }

procedure StdErrLine(const S: string);
begin
  WriteAll(GetStdHandle(STD_ERROR_HANDLE), BytesOf(S + #10));
end;

function RunFakeAgentV2: Integer;
var
  I, P: Integer;
  Arg, ScriptPath, TranscriptPath, PidFile, Profile, NameValue: string;
  Seed: UInt64;
  SeedGiven: Boolean;
  SeedArg: Int64;
  VarNames, VarValues: TArray<string>;
  Script: TJSONObject;
  Engine: TScriptEngine;
begin
  ScriptPath := '';
  TranscriptPath := '';
  PidFile := '';
  Profile := 'spec-v1';
  SeedGiven := False;
  Seed := 0;
  SetLength(VarNames, 0);
  SetLength(VarValues, 0);
  I := 1;
  while I <= ParamCount do
  begin
    Arg := ParamStr(I);
    NameValue := '';
    if Arg.StartsWith('--script=') then
      ScriptPath := Arg.Substring(9)
    else if Arg.StartsWith('--transcript=') then
      TranscriptPath := Arg.Substring(13)
    else if Arg.StartsWith('--pid-file=') then
      PidFile := Arg.Substring(11)
    else if Arg.StartsWith('--profile=') then
      Profile := Arg.Substring(10)
    else if Arg.StartsWith('--seed=') then
    begin
      if not TryStrToInt64(Arg.Substring(7), SeedArg) or (SeedArg < 0) then
      begin
        StdErrLine('FakeAgentV2: bad --seed value: ' + Arg);
        Exit(EXIT_SCRIPT_BAD);
      end;
      Seed := UInt64(SeedArg);
      SeedGiven := True;
    end
    else if Arg.StartsWith('--var=') then
      NameValue := Arg.Substring(6)
    else if (Arg = '--var') and (I < ParamCount) then
    begin
      Inc(I);
      NameValue := ParamStr(I);
    end
    else if Arg.StartsWith('--mode=') then
    begin
      StdErrLine('FakeAgentV2: --mode is not implemented here; use FakeAgent.exe --mode=...');
      Exit(EXIT_SCRIPT_NOT_IMPLEMENTED);
    end
    else
    begin
      StdErrLine('FakeAgentV2: unknown argument: ' + Arg);
      Exit(EXIT_SCRIPT_BAD);
    end;
    if NameValue <> '' then
    begin
      P := Pos('=', NameValue);
      if P < 2 then
      begin
        StdErrLine('FakeAgentV2: --var needs NAME=VALUE: ' + NameValue);
        Exit(EXIT_SCRIPT_BAD);
      end;
      SetLength(VarNames, Length(VarNames) + 1);
      SetLength(VarValues, Length(VarValues) + 1);
      VarNames[High(VarNames)] := Copy(NameValue, 1, P - 1);
      VarValues[High(VarValues)] := Copy(NameValue, P + 1, MaxInt);
    end;
    Inc(I);
  end;

  if ScriptPath = '' then
  begin
    StdErrLine('FakeAgentV2: --script=<file.json> is required');
    Exit(EXIT_SCRIPT_BAD);
  end;
  if Profile <> 'spec-v1' then
  begin
    StdErrLine('FakeAgentV2: only --profile=spec-v1 is implemented');
    Exit(EXIT_SCRIPT_NOT_IMPLEMENTED);
  end;

  try
    Script := LoadScriptFile(ScriptPath);
  except
    on E: Exception do
    begin
      StdErrLine('FakeAgentV2: cannot load script: ' + E.Message);
      Exit(EXIT_SCRIPT_BAD);
    end;
  end;

  if not SeedGiven then
    Seed := UInt64(StepInt(Script, 'seed', 1));

  if PidFile <> '' then
    TFile.WriteAllText(PidFile, IntToStr(GetCurrentProcessId));

  try
    Engine := TScriptEngine.Create(Script, ExtractFilePath(ExpandFileName(ScriptPath)),
      Seed, TranscriptPath, GetStdHandle(STD_INPUT_HANDLE),
      GetStdHandle(STD_OUTPUT_HANDLE), GetStdHandle(STD_ERROR_HANDLE));
  except
    on E: EScriptNotImplemented do
    begin
      { a failing constructor runs the destructor, which frees Script }
      StdErrLine('FakeAgentV2: ' + E.Message);
      Exit(EXIT_SCRIPT_NOT_IMPLEMENTED);
    end;
    on E: Exception do
    begin
      StdErrLine('FakeAgentV2: ' + E.Message);
      Exit(EXIT_SCRIPT_BAD);
    end;
  end;
  { Engine (and Script) are intentionally not freed: the caller ends the
    process with ExitProcess, and the reader thread may still be blocked in
    ReadFile on stdin. }
  for I := 0 to High(VarNames) do
    Engine.SetStringVar(VarNames[I], VarValues[I]);
  Result := Engine.Run;
end;

end.
