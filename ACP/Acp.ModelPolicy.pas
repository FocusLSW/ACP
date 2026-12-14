unit Acp.ModelPolicy;

(* Schedule-based model availability policy.

  Reads a JSON config file that defines per-model blocking schedules. This is
  an external, optional layer: when no config file exists or a model is not
  listed, the model is always allowed and behaviour is identical to before.

  Config file format (acp_model_policy.json):

  {
    "models": {
      "fos-ai/kimi-k3": {
        "block_weekdays": [1, 2, 3, 4, 5],
        "block_start_hour": 9,
        "block_end_hour": 19,
        "message": "Kimi K3 is unavailable on weekdays 09:00-19:00"
      }
    }
  }

  Weekday numbers are ISO 8601: 1=Monday .. 7=Sunday.
  A model is blocked when the current weekday is in block_weekdays AND
  block_start_hour <= current_hour < block_end_hour.
  A model with no schedule entry (or an empty block_weekdays) is always allowed. *)

interface

uses
  System.SysUtils, System.Classes, System.JSON, System.DateUtils,
  System.IOUtils, System.Generics.Collections, Acp.Protocol;

type
  TAcpModelRestriction = record
    BlockWeekdays: set of 1..7;
    BlockStartHour: Integer;
    BlockEndHour: Integer;
    Message: string;
    HasSchedule: Boolean;
  end;

  TAcpModelPolicy = class
  private
    FRestrictions: TDictionary<string, TAcpModelRestriction>;
    FConfigPath: string;
    FLoaded: Boolean;
  public
    constructor Create;
    destructor Destroy; override;
    { Load policy from a JSON file. If the file does not exist, the policy is
      empty and every model is allowed (no-op). }
    procedure LoadFromFile(const Path: string);
    { True when the model is allowed at the current time. }
    function IsModelAllowed(const ModelId: string): Boolean; overload;
    function IsModelAllowed(const ModelId: string; At: TDateTime): Boolean; overload;
    { Human-readable reason when the model is blocked, empty string otherwise. }
    function GetBlockReason(const ModelId: string): string; overload;
    function GetBlockReason(const ModelId: string; At: TDateTime): string; overload;
    { Remove blocked models from a TAcpConfigOptionValue array. Returns the
      filtered array; if no model config option is found, returns the input
      unchanged. }
    function FilterModelValues(const Values: TArray<TAcpConfigOptionValue>): TArray<TAcpConfigOptionValue>;
    { Find the "model" config option in a session's config options and return
      its available values with blocked models removed. }
    function GetAllowedModelValues(const ConfigOptions: TArray<TAcpSessionConfigOption>): TArray<TAcpConfigOptionValue>;
    { True when a policy file was successfully loaded with at least one entry. }
    property Loaded: Boolean read FLoaded;
    property ConfigPath: string read FConfigPath;
  end;

  { Try to load a model policy from the default search path. Returns a created
    policy object (possibly empty) that the caller owns. Checks:
      1. --model-policy=<path> command line arg (caller must extract)
      2. ACP_MODEL_POLICY env var
      3. acp_model_policy.json in the working directory
    If none found, returns an empty policy (Loaded=False). }
function TryLoadDefaultModelPolicy: TAcpModelPolicy;

implementation

{ TAcpModelPolicy }

constructor TAcpModelPolicy.Create;
begin
  inherited;
  FRestrictions := TDictionary<string, TAcpModelRestriction>.Create;
  FLoaded := False;
end;

destructor TAcpModelPolicy.Destroy;
begin
  FRestrictions.Free;
  inherited;
end;

procedure TAcpModelPolicy.LoadFromFile(const Path: string);
var
  JsonStr: string;
  ModelsObj, Entry: TJSONObject;
  WdArr: TJSONArray;
  Rest: TAcpModelRestriction;
  ModelId: string;
  i: Integer;
  WdVal: Int64;
begin
  FConfigPath := Path;
  FLoaded := False;
  if not FileExists(Path) then Exit;

  try
    JsonStr := TFile.ReadAllText(Path);
    var Parsed := TJSONObject.ParseJSONValue(JsonStr);
    if not Assigned(Parsed) then Exit;
    try
      if not (Parsed is TJSONObject) then Exit;
      var RootJson := Parsed as TJSONObject;
      if not RootJson.TryGetValue('models', ModelsObj) then Exit;
      if not Assigned(ModelsObj) then Exit;

      for var Pair in ModelsObj do
      begin
        ModelId := Pair.JsonString.Value;
        if not (Pair.JsonValue is TJSONObject) then Continue;
        Entry := Pair.JsonValue as TJSONObject;

        Rest := Default(TAcpModelRestriction);
        Rest.BlockStartHour := 0;
        Rest.BlockEndHour := 24;
        Rest.HasSchedule := False;

        if Entry.TryGetValue('block_weekdays', WdArr) then
        begin
          for i := 0 to WdArr.Count - 1 do
          begin
            if WdArr.Items[i].TryGetValue(WdVal) and (WdVal >= 1) and (WdVal <= 7) then
            begin
              Include(Rest.BlockWeekdays, WdVal);
              Rest.HasSchedule := True;
            end;
          end;
        end;

        var Hr: Int64;
        if Entry.TryGetValue('block_start_hour', Hr) then
          Rest.BlockStartHour := Integer(Hr);
        if Entry.TryGetValue('block_end_hour', Hr) then
          Rest.BlockEndHour := Integer(Hr);

        var Msg: string;
        if Entry.TryGetValue('message', Msg) then
          Rest.Message := Msg
        else
          Rest.Message := '';

        FRestrictions.AddOrSetValue(ModelId, Rest);
      end;
      FLoaded := FRestrictions.Count > 0;
    finally
      Parsed.Free;
    end;
  except
    { Swallow parse errors: the policy is treated as empty. }
    FLoaded := False;
  end;
end;

function TAcpModelPolicy.IsModelAllowed(const ModelId: string): Boolean;
begin
  Result := IsModelAllowed(ModelId, Now);
end;

function TAcpModelPolicy.IsModelAllowed(const ModelId: string; At: TDateTime): Boolean;
var
  Rest: TAcpModelRestriction;
  Wd, Hr: Integer;
begin
  Result := True;
  if not FLoaded then Exit;
  if not FRestrictions.TryGetValue(ModelId, Rest) then Exit;
  if not Rest.HasSchedule then Exit;

  Wd := DayOfTheWeek(At);
  Hr := HourOf(At);

  if Wd in Rest.BlockWeekdays then
  begin
    if (Hr >= Rest.BlockStartHour) and (Hr < Rest.BlockEndHour) then
      Result := False;
  end;
end;

function TAcpModelPolicy.GetBlockReason(const ModelId: string): string;
begin
  Result := GetBlockReason(ModelId, Now);
end;

function TAcpModelPolicy.GetBlockReason(const ModelId: string; At: TDateTime): string;
var
  Rest: TAcpModelRestriction;
begin
  Result := '';
  if not FLoaded then Exit;
  if not FRestrictions.TryGetValue(ModelId, Rest) then Exit;
  if not Rest.HasSchedule then Exit;
  if IsModelAllowed(ModelId, At) then Exit;

  if Rest.Message <> '' then
    Result := Rest.Message
  else
    Result := Format('Model "%s" is blocked at this time', [ModelId]);
end;

function TAcpModelPolicy.FilterModelValues(const Values: TArray<TAcpConfigOptionValue>): TArray<TAcpConfigOptionValue>;
var
  i: Integer;
begin
  if not FLoaded then
  begin
    Result := Values;
    Exit;
  end;
  Result := nil;
  for i := 0 to High(Values) do
  begin
    if IsModelAllowed(Values[i].Value) then
    begin
      SetLength(Result, Length(Result) + 1);
      Result[High(Result)] := Values[i];
    end;
  end;
end;

function TAcpModelPolicy.GetAllowedModelValues(const ConfigOptions: TArray<TAcpSessionConfigOption>): TArray<TAcpConfigOptionValue>;
var
  i: Integer;
begin
  Result := nil;
  for i := 0 to High(ConfigOptions) do
  begin
    if SameText(ConfigOptions[i].Id, 'model') then
    begin
      Result := FilterModelValues(ConfigOptions[i].Options);
      Exit;
    end;
  end;
end;

function TryLoadDefaultModelPolicy: TAcpModelPolicy;
var
  Path: string;
  i: Integer;
begin
  Result := TAcpModelPolicy.Create;

  { 1. Check --model-policy=<path> on the command line. }
  for i := 1 to ParamCount do
  begin
    var arg := ParamStr(i);
    if arg.StartsWith('--model-policy=', True) then
    begin
      Result.LoadFromFile(arg.Substring(15));
      Exit;
    end;
  end;

  { 2. Check ACP_MODEL_POLICY environment variable. }
  Path := GetEnvironmentVariable('ACP_MODEL_POLICY');
  if Path <> '' then
  begin
    Result.LoadFromFile(Path);
    Exit;
  end;

  { 3. Check acp_model_policy.json in the working directory. }
  Path := IncludeTrailingPathDelimiter(GetCurrentDir) + 'acp_model_policy.json';
  Result.LoadFromFile(Path);
end;

end.
