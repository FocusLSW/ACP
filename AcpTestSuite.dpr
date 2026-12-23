program AcpTestSuite;

{$APPTYPE CONSOLE}

{ Offline regression suite for the ACP client units.

  Every test unit listed in the uses clause below registers its tests with
  Tests\Acp.TestFramework.pas from its initialization section (the legacy
  tests T01..T30 are in Tests\Acp.Tests.Legacy.pas; the framework adds its
  own RUNNERnn self-tests). "AcpTestSuite --list" prints every registered
  test with its suite; "AcpTestSuite --help" shows the command line. The
  process exit code is 0 (no failure), 1 (failure) or 2 (runner error).

  Build with -DACP_FASTMM_FULLDEBUG (and FastMM4 on the unit path) to run
  under FastMM4 FullDebugMode with leak reporting on shutdown. }

uses
  {$IFDEF ACP_FASTMM_FULLDEBUG}
  FastMM4,
  {$ENDIF}
  System.SysUtils,
  Acp.Types in 'ACP\Acp.Types.pas',
  Acp.Errors in 'ACP\Acp.Errors.pas',
  Acp.JsonUtils in 'ACP\Acp.JsonUtils.pas',
  Acp.Logging in 'ACP\Acp.Logging.pas',
  Acp.Transport in 'ACP\Acp.Transport.pas',
  Acp.StdioTransport in 'ACP\Acp.StdioTransport.pas',
  Acp.NDJsonBuffer in 'ACP\Acp.NDJsonBuffer.pas',
  Acp.Process in 'ACP\Acp.Process.pas',
  Acp.JsonRpc in 'ACP\Acp.JsonRpc.pas',
  Acp.Events in 'ACP\Acp.Events.pas',
  Acp.Protocol in 'ACP\Acp.Protocol.pas',
  Acp.Session in 'ACP\Acp.Session.pas',
  Acp.Permissions in 'ACP\Acp.Permissions.pas',
  Acp.AuditLog in 'ACP\Acp.AuditLog.pas',
  Acp.PathFence in 'ACP\Acp.PathFence.pas',
  Acp.MemoryTransport in 'Tests\Acp.MemoryTransport.pas',
  Acp.TestLogger in 'Tests\Acp.TestLogger.pas',
  Acp.TestFramework in 'Tests\Acp.TestFramework.pas',
  Acp.TestResources in 'Tests\Acp.TestResources.pas',
  Acp.Tests.Legacy in 'Tests\Acp.Tests.Legacy.pas',
  Acp.Test.ScriptEngine in 'Tests\Acp.Test.ScriptEngine.pas',
  Acp.Tests.FakeAgentV2 in 'Tests\Acp.Tests.FakeAgentV2.pas',
  Acp.ByteStreamTransport in 'Tests\Acp.ByteStreamTransport.pas',
  Acp.SessionTestHarness in 'Tests\Acp.SessionTestHarness.pas',
  Acp.Tests.Session in 'Tests\Acp.Tests.Session.pas',
  Acp.Tests.SessionClose in 'Tests\Acp.Tests.SessionClose.pas',
  Acp.Tests.StdErr in 'Tests\Acp.Tests.StdErr.pas',
  Acp.Tests.UpdateLeak in 'Tests\Acp.Tests.UpdateLeak.pas',
  Acp.Tests.JsonRpc in 'Tests\Acp.Tests.JsonRpc.pas',
  Acp.Tests.Logging in 'Tests\Acp.Tests.Logging.pas',
  Acp.Tests.Process in 'Tests\Acp.Tests.Process.pas',
  Acp.Tests.RunSummary in 'Tests\Acp.Tests.RunSummary.pas',
  Acp.Tests.Lifecycle in 'Tests\Acp.Tests.Lifecycle.pas',
  Acp.Tests.SessionLifetime in 'Tests\Acp.Tests.SessionLifetime.pas',
  Acp.Tests.WriterQueue in 'Tests\Acp.Tests.WriterQueue.pas',
  Acp.Tests.PromptStop in 'Tests\Acp.Tests.PromptStop.pas',
  Acp.Tests.StopSafety in 'Tests\Acp.Tests.StopSafety.pas';

begin
  {$IFDEF ACP_FASTMM_FULLDEBUG}
  ReportMemoryLeaksOnShutdown := True;
  {$ENDIF}
  ExitCode := RunRegisteredTests;
end.
