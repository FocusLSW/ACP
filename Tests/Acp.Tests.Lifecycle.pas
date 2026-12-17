unit Acp.Tests.Lifecycle;

{ TAcpAgent lifecycle tests (BUG-47): Start after Stop on the same
  instance, and repeated Create / Start / Stop / Free cycles over the
  injected byte-stream transport.

  A TAcpAgent instance serves exactly one run. Start after Stop must fail
  with a clear EAcpError before anything is allocated, so the previous
  run's audit log, initialize result and sessions are neither leaked nor
  pointed at a new connection.

  Leaks themselves are reported by FastMM4 at shutdown in the
  ACP_FASTMM_FULLDEBUG build (see the Windows validation guide); in the
  default build these tests assert the observable behaviour only.

  Every agent uses the recording test logger (Acp.TestLogger); an exception
  swallowed on an agent thread fails the test. }

interface

implementation

uses
  System.SysUtils, System.Classes, System.SyncObjs, System.IOUtils,
  System.Generics.Collections, Acp.TestFramework, Acp.Types, Acp.Errors,
  Acp.Transport, Acp.Protocol, Acp.Session, Acp.ByteStreamTransport,
  Acp.TestLogger, Acp.SessionTestHarness;

procedure Test_Life01_StartAfterStopIsRefused;
var
  Dir: string;
  Config: TAcpAgentConfig;
  Agent: TAcpAgent;
  Scripts: TObjectList<TInProcessAgent>;
  Transports: TList<IAcpByteStreamTransport>;
  FactoryCalls: Integer;
  Session: TAcpSession;
  AuditBefore: TObject;
  InitBefore: TObject;
  RaisedClass, RaisedMsg: string;
  Log: ITestLogRecorder;
begin
  Dir := TestTempDir;
  FactoryCalls := 0;
  Scripts := TObjectList<TInProcessAgent>.Create(True);
  Transports := TList<IAcpByteStreamTransport>.Create;
  try
    Config := NewInjectedAgentConfig(nil, Dir, Dir);
    { Every Start gets a fresh, working transport and scripted agent, so a
      second Start could really succeed if the agent allowed it. }
    Config.TransportFactory :=
      function: IAcpTransport
      var
        T: IAcpByteStreamTransport;
      begin
        TInterlocked.Increment(FactoryCalls);
        T := NewByteStreamTransport;
        Transports.Add(T);
        Scripts.Add(TInProcessAgent.Create(T));
        Result := T;
      end;

    Log := NewTestLogRecorder;
    Agent := TAcpAgent.Create(Config, Log);
    try
      Agent.Start;
      Session := Agent.NewSession(Dir);
      AuditBefore := Agent.AuditLog;
      InitBefore := Agent.InitializeResult;
      Check(Assigned(AuditBefore), 'audit log of the first run');
      Agent.Stop;

      RaisedClass := '';
      RaisedMsg := '';
      try
        Agent.Start;
      except
        on E: Exception do
        begin
          RaisedClass := E.ClassName;
          RaisedMsg := E.Message;
        end;
      end;
      CheckEquals('EAcpError', RaisedClass,
        'Start after Stop must be refused with EAcpError (' + RaisedMsg + ')');
      Check(Pos('restart', LowerCase(RaisedMsg)) > 0,
        'the message must say that the agent cannot be restarted: ' + RaisedMsg);
      CheckEquals(1, TInterlocked.CompareExchange(FactoryCalls, 0, 0),
        'the refused Start must not open a transport');
      CheckEquals(Ord(aasStopped), Ord(Agent.GetState),
        'state after the refused Start');
      Check(Agent.AuditLog = AuditBefore,
        'the refused Start must not replace (and leak) the audit log');
      Check(Agent.InitializeResult = InitBefore,
        'the refused Start must not replace (and leak) the initialize result');
      Check(Agent.GetSession(Session.SessionId) = Session,
        'the first run''s session stays owned by the agent until Free');
      CheckEquals(1, Length(TDirectory.GetFiles(Dir, 'acp_audit_*.jsonl')),
        'one audit file for the one run');
    finally
      Agent.Free;
    end;
    { Agent.Free joined the agent's threads: every log line is in. }
    Log.CheckNoUnexpectedErrors('agent error log');
  finally
    { Scripts reference their transports; free them first. }
    Scripts.Free;
    Transports.Free;
  end;
end;

procedure Test_Life02_RepeatedCycles;
const
  CYCLES = 20;
var
  I: Integer;
  F: TAgentFixture;
  Session: TAcpSession;
  R: TAcpPromptResult;
  RaisedClass: string;
begin
  for I := 1 to CYCLES do
  begin
    F := TAgentFixture.Create(TestTempDir, TestTempDir);
    try
      F.Script.AddPromptUpdate(AgentMessageChunk('x'));
      F.Start;
      Session := F.Agent.NewSession(TestTempDir);
      R := Session.Prompt('hi', 10000);
      R.Free;
      F.Agent.Stop;

      RaisedClass := '';
      try
        F.Agent.Start;
      except
        on E: Exception do
          RaisedClass := E.ClassName;
      end;
      CheckEquals('EAcpError', RaisedClass,
        'cycle ' + IntToStr(I) + ': Start after Stop is refused before touching the transport');
      CheckEquals(Ord(aasStopped), Ord(F.Agent.GetState),
        'cycle ' + IntToStr(I) + ': state after the refused Start');
      F.Finish;
    finally
      F.Free;
    end;
  end;
end;

initialization
  RegisterTest('LIFE-01', 'BUG-47 Start after Stop is refused and allocates nothing',
    SUITE_DEFAULT, Test_Life01_StartAfterStopIsRefused);
  RegisterTest('LIFE-02', 'BUG-47 20 Create/Start/Prompt/Stop/Free cycles, restart refused each time',
    SUITE_DEFAULT, Test_Life02_RepeatedCycles);
end.
