@echo off
set BDS=C:\Program Files (x86)\Embarcadero\Studio\23.0
set PATH=%BDS%\bin;%PATH%
set BDSLIB=%BDS%\lib\win64\release
set ACPUNITS=%~dp0ACP

cd /d "%~dp0"

if "%1"=="" (
    echo Compiling all projects...
    dcc64.exe -U"%BDSLIB%;%ACPUNITS%" -I"%BDSLIB%;%ACPUNITS%" -E"." ACPProbe.dpr
    dcc64.exe -U"%BDSLIB%;%ACPUNITS%" -I"%BDSLIB%;%ACPUNITS%" -E"." SimpleACPClient.dpr
    dcc64.exe -U"%BDSLIB%;%ACPUNITS%" -I"%BDSLIB%;%ACPUNITS%" -E"." InteractiveACPClient.dpr
    dcc64.exe -U"%BDSLIB%;%ACPUNITS%" -I"%BDSLIB%;%ACPUNITS%" -E"." BatchACPClient.dpr
    dcc64.exe -U"%BDSLIB%;%ACPUNITS%" -I"%BDSLIB%;%ACPUNITS%" -E"." AcpMonitorDashboard.dpr
    dcc64.exe -U"%BDSLIB%;%ACPUNITS%" -I"%BDSLIB%;%ACPUNITS%" -E"." AcpTaskQueueViz.dpr
    dcc64.exe -U"%BDSLIB%;%ACPUNITS%" -I"%BDSLIB%;%ACPUNITS%" -E"." AcpProtocolSniffer.dpr
    dcc64.exe -U"%BDSLIB%;%ACPUNITS%" -I"%BDSLIB%;%ACPUNITS%" -E"." AcpDashboardGUI.dpr
) else (
    dcc64.exe -U"%BDSLIB%;%ACPUNITS%" -I"%BDSLIB%;%ACPUNITS%" -E"." %1
)
