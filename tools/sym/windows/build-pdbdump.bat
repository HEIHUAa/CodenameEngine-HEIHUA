@echo off
rem ============================================================
rem  Builds tools/bin/windows/pdb_dump.exe (Windows crash symbol
rem  extractor). Auto-detects the newest MSVC toolset and Windows
rem  SDK, so a fresh clone gets it built by running the "setup"
rem  command. Called by commandline/commands/Setup.hx (setupPdbDump).
rem ============================================================
setlocal

set "OUT=tools\bin\windows\pdb_dump.exe"
if exist "%OUT%" (
    echo [crash.sym] pdb_dump.exe already present.
    exit /b 0
)

rem --- locate any Visual Studio installation (any drive; VS18 nests <ver>\<edition>) ---
set "VSDIR="
for %%d in (C D E F G H) do (
    if exist "%%d:\Microsoft Visual Studio" for /d %%v in ("%%d:\Microsoft Visual Studio\*") do (
        if exist "%%v\VC\Tools\MSVC" set "VSDIR=%%v"
        for /d %%e in ("%%v\*") do (
            if exist "%%e\VC\Tools\MSVC" set "VSDIR=%%e"
        )
    )
)
if "%VSDIR%"=="" (
    echo [crash.sym] Visual Studio C++ build tools not found, cannot build pdb_dump.exe.
    exit /b 1
)

rem --- newest MSVC toolset inside it (lexicographic ~= newest here) ---
set "MSVC="
for /f "delims=" %%v in ('dir /b /ad "%VSDIR%\VC\Tools\MSVC"') do set "MSVC=%VSDIR%\VC\Tools\MSVC\%%v"
if "%MSVC%"=="" (
    echo [crash.sym] MSVC toolset not found under %VSDIR%
    exit /b 1
)

rem --- newest Windows SDK that actually has the x64 um libs ---
rem delayed expansion throughout: the value of ProgramFiles(x86) contains ")"
rem which breaks paren blocks if expanded at parse time. for /d (not for /f) so
rem the pattern expands in THIS cmd instance -- for /f would hand it to a child
rem cmd that does not inherit delayed expansion.
setlocal enabledelayedexpansion
set "SDKROOT=%ProgramFiles(x86)%\Windows Kits\10"
if not exist "!SDKROOT!" set "SDKROOT=C:\Program Files (x86)\Windows Kits\10"
set "SDKVER="
for /d %%s in ("!SDKROOT!\Include\*") do if exist "!SDKROOT!\Lib\%%~nxs\um\x64" set "SDKVER=%%~nxs"
if "!SDKVER!"=="" (
    echo [crash.sym] Windows SDK with x64 um libs not found, cannot build pdb_dump.exe.
    exit /b 1
)
endlocal & set "SDKROOT=%SDKROOT%" & set "SDKVER=%SDKVER%"

set "VC=%MSVC%"
set "SDK=%SDKROOT%"
set "INCLUDE=%VC%\include;%SDK%\Include\%SDKVER%\ucrt;%SDK%\Include\%SDKVER%\um;%SDK%\Include\%SDKVER%\shared;%SDK%\Include\%SDKVER%\winrt"
set "LIB=%VC%\lib\x64;%SDK%\Lib\%SDKVER%\ucrt\x64;%SDK%\Lib\%SDKVER%\um\x64"
set "PATH=%VC%\bin\Hostx64\x64;%PATH%"

echo [crash.sym] building pdb_dump.exe with %MSVC%
cl /nologo /O2 /EHsc /Fe:tools\bin\windows\pdb_dump.exe /Fo:tools\bin\windows\pdb_dump.obj tools\sym\windows\pdb_dump.cpp
if errorlevel 1 (
    echo [crash.sym] pdb_dump build failed.
    exit /b 1
)
del tools\bin\windows\pdb_dump.obj 2>nul
echo [crash.sym] pdb_dump.exe built.
exit /b 0
