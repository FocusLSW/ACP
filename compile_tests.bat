@echo off
rem Builds the test programs.
rem
rem   compile_tests.bat            normal build
rem   compile_tests.bat fulldebug  build with FastMM4 FullDebugMode
rem
rem Environment variables (all optional except where noted):
rem   BDS           Delphi installation folder
rem                 (default: C:\Program Files (x86)\Embarcadero\Studio\23.0)
rem   ACP_PLATFORM  Win64 (default) or Win32
rem   FASTMM4_DIR   folder containing FastMM4.pas and FastMM4Options.inc
rem                 (required for fulldebug)
rem
rem Exit code: 0 when every program was built, 1 otherwise.

setlocal

if not defined BDS set "BDS=C:\Program Files (x86)\Embarcadero\Studio\23.0"
if not defined ACP_PLATFORM set "ACP_PLATFORM=Win64"

if /i "%ACP_PLATFORM%"=="Win64" goto :plat_win64
if /i "%ACP_PLATFORM%"=="Win32" goto :plat_win32
echo Unknown ACP_PLATFORM "%ACP_PLATFORM%" (expected Win64 or Win32)
goto :error

:plat_win64
set "DCC=%BDS%\bin\dcc64.exe"
set "BDSLIB=%BDS%\lib\win64\release"
goto :plat_done

:plat_win32
set "DCC=%BDS%\bin\dcc32.exe"
set "BDSLIB=%BDS%\lib\win32\release"

:plat_done
if not exist "%DCC%" (
  echo Compiler not found: "%DCC%"
  echo Set BDS to your Delphi installation folder.
  goto :error
)
set "PATH=%BDS%\bin;%PATH%"

cd /d "%~dp0"

set "CONFIG=default"
set EXTRAFLAGS=
if "%~1"=="" goto :config_done
if /i "%~1"=="fulldebug" goto :config_fulldebug
echo Unknown argument "%~1" (expected nothing or fulldebug)
goto :error

:config_fulldebug
if not defined FASTMM4_DIR (
  echo fulldebug needs FASTMM4_DIR, the folder containing FastMM4.pas
  goto :error
)
if not exist "%FASTMM4_DIR%\FastMM4.pas" (
  echo FastMM4.pas not found in FASTMM4_DIR "%FASTMM4_DIR%"
  goto :error
)
set "CONFIG=fulldebug"
set EXTRAFLAGS=-DACP_FASTMM_FULLDEBUG;FullDebugMode -U"%FASTMM4_DIR%" -I"%FASTMM4_DIR%" -NS"System;Winapi;System.Win"

:config_done
set "DCUDIR=build\dcu\%ACP_PLATFORM%-%CONFIG%"
if not exist "%DCUDIR%" mkdir "%DCUDIR%"
if errorlevel 1 goto :error

set FLAGS=-B -U"%BDSLIB%" -I"%BDSLIB%" -U"ACP;Tests" -I"ACP;Tests" -NU"%DCUDIR%" %EXTRAFLAGS%

echo Platform: %ACP_PLATFORM%   Configuration: %CONFIG%

call :build FakeAgent Tests Tests\FakeAgent.dpr
if errorlevel 1 goto :error

if not exist Tests\FakeAgentV2.dpr goto :skip_fakeagentv2
call :build FakeAgentV2 Tests Tests\FakeAgentV2.dpr
if errorlevel 1 goto :error
:skip_fakeagentv2

call :build AcpTestSuite . AcpTestSuite.dpr
if errorlevel 1 goto :error

call :build Test12Only . Test12Only.dpr
if errorlevel 1 goto :error

call :build IdleTimeoutTest Tests Tests\IdleTimeoutTest.dpr
if errorlevel 1 goto :error

echo Compilation successful!
endlocal
exit /b 0

rem :build <name> <output dir> <project file>
:build
echo.
echo Compiling %~1...
"%DCC%" %FLAGS% -E"%~2" "%~3"
if errorlevel 1 (
  echo Compiling %~1 failed.
  exit /b 1
)
if not exist "%~2\%~1.exe" (
  echo %~2\%~1.exe was not produced.
  exit /b 1
)
exit /b 0

:error
echo Compilation failed!
endlocal
exit /b 1
