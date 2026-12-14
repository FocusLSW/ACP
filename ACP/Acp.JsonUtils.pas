unit Acp.JsonUtils;

interface

uses
  System.SysUtils, System.Classes, System.JSON, System.Types;

function TryGetString(const Obj: TJSONObject; const Key: string; out Value: string): Boolean;
function TryGetBool(const Obj: TJSONObject; const Key: string; out Value: Boolean): Boolean;
function TryGetInt(const Obj: TJSONObject; const Key: string; out Value: Int64): Boolean;
function TryGetFloat(const Obj: TJSONObject; const Key: string; out Value: Double): Boolean;
function TryGetObject(const Obj: TJSONObject; const Key: string; out Value: TJSONObject): Boolean;
function TryGetArray(const Obj: TJSONObject; const Key: string; out Value: TJSONArray): Boolean;
function RequireString(const Obj: TJSONObject; const Key: string): string;
function RequireObject(const Obj: TJSONObject; const Key: string): TJSONObject;
function RequireInt(const Obj: TJSONObject; const Key: string): Int64;
function NewJson(const S: string): TJSONObject;
function NewJsonArray(const S: string): TJSONArray;
function JsonToString(const Value: TJSONValue): string;
function ParseJsonLenient(const S: string): TJSONObject;

implementation

function TryGetString(const Obj: TJSONObject; const Key: string; out Value: string): Boolean;
var
  V: TJSONValue;
begin
  Result := False;
  Value := '';
  if not Assigned(Obj) then Exit;
  V := Obj.FindValue(Key);
  if not Assigned(V) then Exit;
  if V is TJSONNull then Exit;
  if V is TJSONString then
  begin
    Value := (V as TJSONString).Value;
    Result := True;
  end
  else
  begin
    Value := V.ToJSON;
    Result := True;
  end;
end;

function TryGetBool(const Obj: TJSONObject; const Key: string; out Value: Boolean): Boolean;
var
  V: TJSONValue;
begin
  Result := False;
  if not Assigned(Obj) then Exit;
  V := Obj.FindValue(Key);
  if not Assigned(V) then Exit;
  if V is TJSONBool then
  begin
    Value := (V as TJSONBool).AsBoolean;
    Result := True;
  end
  else if V is TJSONTrue then
  begin
    Value := True;
    Result := True;
  end
  else if V is TJSONFalse then
  begin
    Value := False;
    Result := True;
  end;
end;

function TryGetInt(const Obj: TJSONObject; const Key: string; out Value: Int64): Boolean;
var
  V: TJSONValue;
begin
  Result := False;
  if not Assigned(Obj) then Exit;
  V := Obj.FindValue(Key);
  if not Assigned(V) then Exit;
  if V is TJSONNumber then
  begin
    Value := (V as TJSONNumber).AsInt64;
    Result := True;
  end;
end;

function TryGetFloat(const Obj: TJSONObject; const Key: string; out Value: Double): Boolean;
var
  V: TJSONValue;
begin
  Result := False;
  if not Assigned(Obj) then Exit;
  V := Obj.FindValue(Key);
  if not Assigned(V) then Exit;
  if V is TJSONNumber then
  begin
    Value := (V as TJSONNumber).AsDouble;
    Result := True;
  end;
end;

function TryGetObject(const Obj: TJSONObject; const Key: string; out Value: TJSONObject): Boolean;
var
  V: TJSONValue;
begin
  Result := False;
  Value := nil;
  if not Assigned(Obj) then Exit;
  V := Obj.FindValue(Key);
  if not Assigned(V) then Exit;
  if V is TJSONObject then
  begin
    Value := V as TJSONObject;
    Result := True;
  end;
end;

function TryGetArray(const Obj: TJSONObject; const Key: string; out Value: TJSONArray): Boolean;
var
  V: TJSONValue;
begin
  Result := False;
  Value := nil;
  if not Assigned(Obj) then Exit;
  V := Obj.FindValue(Key);
  if not Assigned(V) then Exit;
  if V is TJSONArray then
  begin
    Value := V as TJSONArray;
    Result := True;
  end;
end;

function RequireString(const Obj: TJSONObject; const Key: string): string;
begin
  if not TryGetString(Obj, Key, Result) then
    raise Exception.CreateFmt('Required string field missing: %s', [Key]);
end;

function RequireObject(const Obj: TJSONObject; const Key: string): TJSONObject;
begin
  if not TryGetObject(Obj, Key, Result) then
    raise Exception.CreateFmt('Required object field missing: %s', [Key]);
end;

function RequireInt(const Obj: TJSONObject; const Key: string): Int64;
begin
  if not TryGetInt(Obj, Key, Result) then
    raise Exception.CreateFmt('Required integer field missing: %s', [Key]);
end;

function NewJson(const S: string): TJSONObject;
var
  V: TJSONValue;
begin
  V := nil;
  try
    V := TJSONObject.ParseJSONValue(S, True);
  except
    on E: Exception do
      raise Exception.CreateFmt('JSON parse error: %s', [E.Message]);
  end;
  if not Assigned(V) then
    raise Exception.Create('JSON parse error: nil result');
  if not (V is TJSONObject) then
  begin
    V.Free;
    raise Exception.Create('JSON parse error: expected object');
  end;
  Result := V as TJSONObject;
end;

function NewJsonArray(const S: string): TJSONArray;
var
  V: TJSONValue;
begin
  V := nil;
  try
    V := TJSONObject.ParseJSONValue(S, True);
  except
    on E: Exception do
      raise Exception.CreateFmt('JSON parse error: %s', [E.Message]);
  end;
  if not Assigned(V) then
    raise Exception.Create('JSON parse error: nil result');
  if not (V is TJSONArray) then
  begin
    V.Free;
    raise Exception.Create('JSON parse error: expected array');
  end;
  Result := V as TJSONArray;
end;

function JsonToString(const Value: TJSONValue): string;
begin
  if Assigned(Value) then
    Result := Value.ToJSON
  else
    Result := '';
end;

function ParseJsonLenient(const S: string): TJSONObject;
var
  V: TJSONValue;
begin
  Result := nil;
  try
    V := TJSONObject.ParseJSONValue(S, True);
    if Assigned(V) then
    begin
      if V is TJSONObject then
        Result := V as TJSONObject
      else
        V.Free;
    end;
  except
  end;
end;

end.
