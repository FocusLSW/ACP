unit Acp.TestResources;

{ Process resource probes for tests (test code only).

  ProcessThreadCount counts the threads of the current process with a
  Toolhelp snapshot; ProcessHandleCount asks GetProcessHandleCount. Both
  return -1 when Windows refuses the call, and a test must treat -1 as
  "not measured", never as a pass.

  Windows may start or end threads of its own (loader / thread pool workers)
  at any time, so a test can only rely on "no more threads than before" after
  it has joined and freed every thread it started; an exact equality would be
  noise. Handle counts move for the same reason (lazily created kernel
  objects, the console), so handle checks compare a growth over many rounds
  against a bound that a per-round leak would exceed (see the test that uses
  it for the figures). Neither probe can attribute a resource to an object:
  exact leak detection needs FastMM4 FullDebugMode. }

interface

function ProcessThreadCount: Integer;
function ProcessHandleCount: Integer;

implementation

uses
  Winapi.Windows, Winapi.TlHelp32;

function AcpGetProcessHandleCount(hProcess: THandle; var pdwHandleCount: DWORD): BOOL;
  stdcall; external kernel32 name 'GetProcessHandleCount';

function ProcessThreadCount: Integer;
var
  Snap: THandle;
  Entry: TThreadEntry32;
  Pid: DWORD;
begin
  Result := -1;
  Snap := CreateToolhelp32Snapshot(TH32CS_SNAPTHREAD, 0);
  if Snap = INVALID_HANDLE_VALUE then
    Exit;
  try
    Pid := GetCurrentProcessId;
    FillChar(Entry, SizeOf(Entry), 0);
    Entry.dwSize := SizeOf(Entry);
    if not Thread32First(Snap, Entry) then
      Exit;
    Result := 0;
    repeat
      if Entry.th32OwnerProcessID = Pid then
        Inc(Result);
      Entry.dwSize := SizeOf(Entry);
    until not Thread32Next(Snap, Entry);
  finally
    CloseHandle(Snap);
  end;
end;

function ProcessHandleCount: Integer;
var
  N: DWORD;
begin
  N := 0;
  if AcpGetProcessHandleCount(GetCurrentProcess, N) then
    Result := Integer(N)
  else
    Result := -1;
end;

end.
