@echo off
set BDS=C:\Program Files (x86)\Embarcadero\Studio\23.0
set PATH=%BDS%\bin;%PATH%
set BDSLIB=%BDS%\lib\win64\release

cd /d "%~dp0"

echo Compiling FakeAgent...
dcc64.exe -U"%BDSLIB%" -I"%BDSLIB%" -U"ACP" -I"ACP" -E"Tests" Tests\FakeAgent.dpr
if errorlevel 1 goto :error

echo Compiling AcpTestSuite...
dcc64.exe -U"%BDSLIB%" -I"%BDSLIB%" -U"ACP" -I"ACP" -E"." AcpTestSuite.dpr
if errorlevel 1 goto :error

echo Compilation successful!
exit /b 0

:error
echo Compilation failed!
exit /b 1
