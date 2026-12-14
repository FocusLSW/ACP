@echo off
set BDS=C:\Program Files (x86)\Embarcadero\Studio\23.0
set PATH=%BDS%\bin;%PATH%
set BDSLIB=%BDS%\lib\win64\release

cd /d "%~dp0"

dcc64.exe -U"%BDSLIB%" -I"%BDSLIB%" -E"." AcpPhase4Test.dpr
