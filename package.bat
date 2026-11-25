@echo off
rem Nautilus packaging (Windows). Produces dist\nautilus-<version>.zip
rem containing the exe, SDL3.dll and a short README.
rem
rem The exe cannot run alone: it imports SDL3.dll at load time, and Windows
rem refuses to start it with STATUS_DLL_NOT_FOUND (0xC0000135) before any of
rem our code runs. Both files must ship side by side.
setlocal enabledelayedexpansion

set ROOT=%~dp0
set DIST=%ROOT%dist
set STAGE=%DIST%\nautilus

rem Version: the git short hash, or "dev" outside a repo. Override with
rem `package.bat 1.2.0`.
set VERSION=%~1
if "%VERSION%"=="" (
  for /f "delims=" %%h in ('git -C "%ROOT%." rev-parse --short HEAD 2^>nul') do set VERSION=%%h
)
if "%VERSION%"=="" set VERSION=dev

set ZIP=%DIST%\nautilus-%VERSION%.zip

rem --- build ------------------------------------------------------------------
call "%ROOT%build.bat"
if errorlevel 1 (
  echo package: build failed
  exit /b 1
)
if not exist "%ROOT%nautilus-viewer.exe" (
  echo package: nautilus-viewer.exe missing after build
  exit /b 1
)
if not exist "%ROOT%SDL3.dll" (
  echo package: SDL3.dll missing — the exe will not start without it
  exit /b 1
)

rem --- stage ------------------------------------------------------------------
if exist "%STAGE%" rd /s /q "%STAGE%"
mkdir "%STAGE%" 2>nul
if not exist "%STAGE%" (
  echo package: cannot create %STAGE%
  exit /b 1
)

copy /y "%ROOT%nautilus-viewer.exe" "%STAGE%\" >nul
copy /y "%ROOT%SDL3.dll"    "%STAGE%\" >nul

> "%STAGE%\README.txt" (
  echo Nautilus %VERSION%
  echo.
  echo Double-click nautilus-viewer.exe to start.
  echo.
  echo SDL3.dll must stay next to nautilus-viewer.exe. Without it Windows
  echo refuses to start the program with no message at all.
  echo.
  echo Keep the file name: Windows' Game Bar matches game names by file name,
  echo and renaming this to nautilus.exe makes it ask for Xbox Game Bar.
  echo.
  echo Windows 10 or newer, 64-bit.
)

rem --- zip --------------------------------------------------------------------
rem Compress-Archive ships with PowerShell 5 (Windows 10), so there is no
rem dependency on an external zip tool.
if exist "%ZIP%" del /q "%ZIP%"
powershell -NoProfile -Command ^
  "Compress-Archive -Path '%STAGE%\*' -DestinationPath '%ZIP%' -CompressionLevel Optimal -Force"
if errorlevel 1 (
  echo package: Compress-Archive failed
  exit /b 1
)
if not exist "%ZIP%" (
  echo package: %ZIP% was not produced
  exit /b 1
)

for %%z in ("%ZIP%") do echo package: %%z  (%%~zz bytes)

rd /s /q "%STAGE%"
endlocal
